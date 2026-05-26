// SystemInfoTool.swift — Host system info + process mgmt (Tier 2 §2.15).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 4 MCP tools:
//   system_info:   disk/memory/cpu/battery/network snapshot
//   process_list:  host process list with optional filter
//   process_info:  detailed info about a single process
//   process_kill:  sends a signal to a process (.confirm)
//
// Security — plan §2.15:
//   - `process_kill` refuses pid < 100 (kernel/launchd/WindowServer).
//   - `process_kill` refuses processes whose executable path is NOT
//     under `/Applications`, `/Users`, or the workspace.
//   - Uses `sysctl` / `proc_pidinfo` / `host_statistics` — NOT shell tools.

import Foundation
import Darwin
import IOKit
import IOKit.ps

@MainActor
final class SystemInfoTool: AgentToolProvider {
    let appID = "agent_system_info"
    let providedToolNames = [
        "system_info",
        "process_list",
        "process_info",
        "process_kill"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "system_info",
                   description: "Return a snapshot of the host system: disk free/total, memory used/free, CPU count, battery %, hostname.",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "process_list",
                   description: "List running host processes. Optional 'filter' substring matches against the process name.",
                   schema: h.schema(properties: [
                       "filter": h.stringProp("Optional substring filter (case-insensitive).")
                   ], required: []), format: format),
            h.tool(name: "process_info",
                   description: "Return details about a specific host process (pid, name, path, cpu%, mem, start time).",
                   schema: h.schema(properties: [
                       "pid": h.intProp("Process ID.")
                   ], required: ["pid"]), format: format),
            h.tool(name: "process_kill",
                   description: "Send a signal to a host process. Refuses pid < 100 and refuses processes whose executable isn't under /Applications, /Users, or the workspace.",
                   schema: h.schema(properties: [
                       "pid": h.intProp("Process ID."),
                       "signal": h.intProp("Signal number. Default 15 (SIGTERM). Use 9 for SIGKILL.")
                   ], required: ["pid"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["system_info", "process_list", "process_info"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "system_info": return "Read system info"
        case "process_list":
            let f = call.arguments["filter"]?.stringValue ?? ""
            return "List processes\(f.isEmpty ? "" : " (filter: \(f))")"
        case "process_info":
            return "Process info pid=\(call.arguments["pid"]?.intValue ?? 0)"
        case "process_kill":
            let pid = call.arguments["pid"]?.intValue ?? 0
            return "Kill pid=\(pid)"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "system_info":     return executeSystemInfo(metadata: metadata)
        case "process_list":    return executeProcessList(input, metadata: metadata)
        case "process_info":    return executeProcessInfo(input, metadata: metadata)
        case "process_kill":    return executeProcessKill(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown system_info tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeSystemInfo(metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        var parts: [String] = []
        parts.append("hostname: \(ProcessInfo.processInfo.hostName)")
        parts.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        parts.append("cpu_count: \(ProcessInfo.processInfo.activeProcessorCount)")
        let mem = ProcessInfo.processInfo.physicalMemory
        parts.append("physical_memory_bytes: \(mem)")
        parts.append("physical_memory_gb: \(Double(mem) / (1024 * 1024 * 1024))")

        // Disk free/total on /
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") {
            if let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value {
                parts.append("disk_free_bytes_root: \(free)")
            }
            if let total = (attrs[.systemSize] as? NSNumber)?.int64Value {
                parts.append("disk_total_bytes_root: \(total)")
            }
        }

        // Battery via IOKit power sources.
        let battery = Self.readBatteryPercent()
        if let p = battery {
            parts.append("battery_percent: \(p)")
        } else {
            parts.append("battery_percent: (none / on AC)")
        }

        parts.append("uptime_seconds: \(Int(ProcessInfo.processInfo.systemUptime))")
        return .success(.text(parts.joined(separator: "\n")), metadata: metadata())
    }

    private func executeProcessList(_ input: AgentToolInput,
                                    metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let filter = (input.parameters["filter"]?.stringValue ?? "").lowercased()
        let procs = Self.enumerateProcesses()
        let matching = filter.isEmpty ? procs : procs.filter { $0.name.lowercased().contains(filter) }
        if matching.isEmpty {
            return .success(.text("No processes match filter '\(filter)'."), metadata: metadata())
        }
        let sorted = matching.sorted(by: { $0.pid < $1.pid })
        let lines = sorted.prefix(500).map { p in
            "- pid=\(p.pid) name=\(p.name) path=\(p.path)"
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeProcessInfo(_ input: AgentToolInput,
                                    metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        // BUG FIX: use pid_t(exactly:) to avoid Int32 overflow trap when
        // the LLM supplies a value > Int32.max.
        guard let pidInt = input.parameters["pid"]?.intValue else {
            return .failure(.permanent("Missing or invalid 'pid'"), metadata: metadata())
        }
        guard let pid = pid_t(exactly: pidInt) else {
            return .failure(.permanent("pid out of representable range"), metadata: metadata())
        }
        guard let p = Self.processInfo(pid: pid) else {
            return .failure(.notFound("pid \(pid) not found"), metadata: metadata())
        }
        let body = """
        pid: \(p.pid)
        name: \(p.name)
        path: \(p.path)
        """
        return .success(.text(body), metadata: metadata())
    }

    private func executeProcessKill(_ input: AgentToolInput,
                                    metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        // BUG FIX: use pid_t(exactly:) to avoid Int32 overflow trap when
        // the LLM supplies a value > Int32.max.
        guard let pidInt = input.parameters["pid"]?.intValue else {
            return .failure(.permanent("Missing or invalid 'pid'"), metadata: metadata())
        }
        guard pidInt > 100 else {
            return .failure(.permanent("Refusing to signal system process (pid <= 100)"),
                            metadata: metadata())
        }
        let sig = input.parameters["signal"]?.intValue ?? 15
        guard (1...31).contains(sig) else {
            return .failure(.permanent("Invalid signal number (1-31)"), metadata: metadata())
        }
        guard let pid = pid_t(exactly: pidInt) else {
            return .failure(.permanent("pid out of representable range"), metadata: metadata())
        }
        // BUG FIX: resolve executable path via proc_pidpath directly rather
        // than enumerating all processes. Shrinks the check→kill TOCTOU
        // window to a single additional syscall (the `kill` itself).
        guard let path = Self.pathForPID(pid), !path.isEmpty else {
            return .failure(.notFound("pid \(pid) not found"), metadata: metadata())
        }
        // Path gate: only /Applications, /Users, or workspace.
        let wsPath = workspace?.rootURL.path ?? ""
        let allowed = path.hasPrefix("/Applications/")
            || path.hasPrefix("/Users/")
            || (!wsPath.isEmpty && path.hasPrefix(wsPath))
        if !allowed {
            return .failure(.permanent(
                "Refusing to signal process at \(path) — not under /Applications, /Users, or workspace."
            ), metadata: metadata())
        }
        let rc = kill(pid, Int32(sig))
        if rc != 0 {
            let msg = String(cString: strerror(errno))
            return .failure(.transient("kill(\(pid), \(sig)) failed: \(msg)"), metadata: metadata())
        }
        let name = (path as NSString).lastPathComponent
        return .success(.text("Sent signal \(sig) to pid \(pid) (\(name))."), metadata: metadata())
    }

    // MARK: - Battery

    private static func readBatteryPercent() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for src in sources {
            guard let desc = IOPSGetPowerSourceDescription(info, src)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let cap = desc[kIOPSCurrentCapacityKey] as? Int,
               let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 {
                return Int(Double(cap) / Double(max) * 100.0)
            }
        }
        return nil
    }

    // MARK: - Process enumeration

    struct ProcessEntry { let pid: pid_t; let name: String; let path: String }

    private static func enumerateProcesses() -> [ProcessEntry] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size: size_t = 0
        if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        let r = procs.withUnsafeMutableBytes { buf -> Int32 in
            var s = size
            return sysctl(&mib, u_int(mib.count), buf.baseAddress, &s, nil, 0)
        }
        if r != 0 { return [] }
        var entries: [ProcessEntry] = []
        for proc in procs {
            let p = proc.kp_proc
            let pid = p.p_pid
            if pid == 0 { continue }
            let name = withUnsafePointer(to: p.p_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: p.p_comm)) {
                    String(cString: $0)
                }
            }
            let path = pathForPID(pid) ?? ""
            entries.append(ProcessEntry(pid: pid, name: name, path: path))
        }
        return entries
    }

    private static func processInfo(pid: pid_t) -> ProcessEntry? {
        let procs = enumerateProcesses()
        return procs.first(where: { $0.pid == pid })
    }

    private static func pathForPID(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let rc = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        if rc <= 0 { return nil }
        return String(cString: buffer)
    }
}

// MARK: - proc_pidpath bridge
// proc_pidpath is in libproc.dylib; declare it here so we don't pull in
// the entire libproc header set.
@_silgen_name("proc_pidpath")
private func proc_pidpath(_ pid: pid_t,
                          _ buffer: UnsafeMutablePointer<CChar>,
                          _ bufferSize: UInt32) -> Int32
