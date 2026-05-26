// UtilityTools.swift — Tier 3 utility bundle (tooladd4-22-4:16plan.md §Tier 3).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// One provider, eight tools, all low-risk pure computation or local I/O:
//   regex_test         — pattern + text → matches + capture groups
//   hash_compute       — string or workspace file → digest (md5/sha1/sha256/sha512/base64)
//   uuid_generate      — count + version (v4/v7) → UUID strings
//   password_generate  — length + charset flags → crypto-random password(s)
//   qr_encode          — text → PNG at workspace path
//   qr_decode          — workspace PNG/JPG → embedded payload
//   unit_convert       — value + from + to → converted scalar
//   timer_set          — seconds + message → schedules a local UNCalendarNotification
//
// Security:
//   - qr_encode / qr_decode paths flow through `WorkspaceHandle.resolveSubpath`
//     before any real file op — symlink-safe + containment-checked.
//   - hash_compute streams files >10 MB to avoid peak allocations.
//   - password_generate uses `SystemRandomNumberGenerator` (OS CSPRNG).
//   - timer_set routes through `NotificationTool`'s existing scheduler so we
//     don't duplicate the TCC-aware authorization dance here.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit
import UserNotifications
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class UtilityTools: AgentToolProvider {
    let appID = "agent_utility"
    let providedToolNames = [
        "regex_test",
        "hash_compute",
        "uuid_generate",
        "password_generate",
        "qr_encode",
        "qr_decode",
        "unit_convert",
        "timer_set"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?
    weak var notificationTool: NotificationTool?

    /// Input caps per plan §Tier 3.
    static let maxRegexInputBytes = 1 * 1024 * 1024
    static let streamingHashThreshold = 10 * 1024 * 1024
    static let maxPasswordCount = 32
    static let maxUUIDCount = 100
    static let maxTimerSeconds: TimeInterval = 86_400
    static let minTimerSeconds: TimeInterval = 1

    init(workspace: WorkspaceHandle? = nil, notificationTool: NotificationTool? = nil) {
        self.workspace = workspace
        self.notificationTool = notificationTool
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "regex_test",
                   description: "Test a regular expression against a string. Returns the list of matches with capture groups. Input text capped at 1 MB. Supported flags: 'i' case-insensitive, 'm' multiline, 's' dotAll, 'x' allow comments.",
                   schema: h.schema(properties: [
                       "pattern": h.stringProp("Regex pattern (NSRegularExpression grammar)."),
                       "text": h.stringProp("Text to search (max 1 MB)."),
                       "flags": h.stringProp("Optional flag string, subset of 'imsx'.")
                   ], required: ["pattern", "text"]), format: format),
            h.tool(name: "hash_compute",
                   description: "Compute a cryptographic digest of a string or workspace file. Algorithms: md5, sha1, sha256, sha512, base64 (encode-only).",
                   schema: h.schema(properties: [
                       "input": h.stringProp("Literal input string. Mutually exclusive with 'path'."),
                       "path": h.stringProp("Workspace-relative file path. Mutually exclusive with 'input'."),
                       "algo": h.stringProp("md5 | sha1 | sha256 | sha512 | base64")
                   ], required: ["algo"]), format: format),
            h.tool(name: "uuid_generate",
                   description: "Generate one or more UUIDs. Default v4 (random). Set version='v7' for RFC 9562 timestamp-ordered UUIDs.",
                   schema: h.schema(properties: [
                       "count": h.intProp("How many UUIDs to generate (1-100, default 1)."),
                       "version": h.stringProp("'v4' (default) or 'v7'.")
                   ], required: []), format: format),
            h.tool(name: "password_generate",
                   description: "Generate cryptographically-random passwords. Charset flags control allowed character classes; exclude_ambiguous drops 0/O/1/l/I.",
                   schema: h.schema(properties: [
                       "length": h.intProp("Password length (8-128)."),
                       "upper": h.boolProp("Include uppercase A-Z (default true)."),
                       "lower": h.boolProp("Include lowercase a-z (default true)."),
                       "digit": h.boolProp("Include digits 0-9 (default true)."),
                       "symbol": h.boolProp("Include symbols !@#$%^&*... (default false)."),
                       "exclude_ambiguous": h.boolProp("Drop 0, O, 1, l, I (default false)."),
                       "count": h.intProp("How many passwords to generate (1-32, default 1).")
                   ], required: ["length"]), format: format),
            h.tool(name: "qr_encode",
                   description: "Generate a QR code PNG from text and write it to a workspace path. 'ecl' is the error-correction level: L (7%), M (15%, default), Q (25%), H (30%).",
                   schema: h.schema(properties: [
                       "text": h.stringProp("Payload to encode."),
                       "output_path": h.stringProp("Workspace-relative path to write the PNG to (e.g. 'Downloads/qr.png')."),
                       "ecl": h.stringProp("Error correction level: L/M/Q/H (default M).")
                   ], required: ["text", "output_path"]), format: format),
            h.tool(name: "qr_decode",
                   description: "Decode a QR code from an image file in the workspace. Returns the first payload found.",
                   schema: h.schema(properties: [
                       "image_path": h.stringProp("Workspace-relative path to a PNG/JPEG containing a QR code.")
                   ], required: ["image_path"]), format: format),
            h.tool(name: "unit_convert",
                   description: "Convert a scalar between compatible units. Supported dimensions: length, mass, temperature, time, data (KB/MB/GB/TB/...), volume, speed. Cross-dimension conversions are rejected.",
                   schema: h.schema(properties: [
                       "value": h.stringProp("Numeric value to convert (string, e.g. '3.14')."),
                       "from": h.stringProp("Source unit (e.g. 'km', 'kg', 'celsius', 'hour')."),
                       "to": h.stringProp("Destination unit (must be in the same dimension).")
                   ], required: ["value", "from", "to"]), format: format),
            h.tool(name: "timer_set",
                   description: "Schedule a local notification to fire after `seconds` seconds. Returns the notification ID (usable with notify_cancel).",
                   schema: h.schema(properties: [
                       "seconds": h.intProp("Delay in seconds (1 - 86400)."),
                       "message": h.stringProp("Body text (and optional title after '|' — e.g. 'Tea|Timer').")
                   ], required: ["seconds", "message"]), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        switch toolName {
        case "regex_test", "uuid_generate", "password_generate",
             "qr_decode", "unit_convert", "hash_compute":
            return true
        case "qr_encode", "timer_set":
            return false
        default:
            return true
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "regex_test":
            return "Regex test: \(String((call.arguments["pattern"]?.stringValue ?? "").prefix(40)))"
        case "hash_compute":
            return "Hash (\(call.arguments["algo"]?.stringValue ?? "?"))"
        case "uuid_generate":
            return "Generate UUIDs"
        case "password_generate":
            return "Generate password"
        case "qr_encode":
            return "QR encode → \(call.arguments["output_path"]?.stringValue ?? "?")"
        case "qr_decode":
            return "QR decode: \(call.arguments["image_path"]?.stringValue ?? "?")"
        case "unit_convert":
            return "Convert \(call.arguments["value"]?.stringValue ?? "?") \(call.arguments["from"]?.stringValue ?? "?") → \(call.arguments["to"]?.stringValue ?? "?")"
        case "timer_set":
            return "Timer: \(call.arguments["seconds"]?.intValue ?? 0)s"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "regex_test":        return await executeRegexTest(input, metadata: metadata)
        case "hash_compute":      return executeHashCompute(input, metadata: metadata)
        case "uuid_generate":     return executeUUIDGenerate(input, metadata: metadata)
        case "password_generate": return executePasswordGenerate(input, metadata: metadata)
        case "qr_encode":         return executeQREncode(input, metadata: metadata)
        case "qr_decode":         return executeQRDecode(input, metadata: metadata)
        case "unit_convert":      return executeUnitConvert(input, metadata: metadata)
        case "timer_set":         return await executeTimerSet(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown utility tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - regex_test

    /// Wall-clock cap for the ICU regex engine. Pathological patterns
    /// (`^(a+)+$` against `aaa...b`) trigger catastrophic backtracking and
    /// can pin a core indefinitely; the input cap doesn't help because the
    /// CPU burn is per-pattern, not per-input-size. 2 seconds is generous
    /// for legitimate use and tight enough that a hostile prompt can't
    /// freeze the UI through `@MainActor` re-entry.
    static let regexEvaluationTimeoutNanoseconds: UInt64 = 2_000_000_000

    private func executeRegexTest(_ input: AgentToolInput,
                                  metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let pattern = input.parameters["pattern"]?.stringValue,
              let text = input.parameters["text"]?.stringValue else {
            return .failure(.permanent("Missing 'pattern' or 'text'"), metadata: metadata())
        }
        if text.utf8.count > Self.maxRegexInputBytes {
            return .failure(.permanent("Input exceeds 1 MB cap."), metadata: metadata())
        }
        let flags = input.parameters["flags"]?.stringValue ?? ""
        var options: NSRegularExpression.Options = []
        for ch in flags {
            switch ch {
            case "i": options.insert(.caseInsensitive)
            case "m": options.insert(.anchorsMatchLines)
            case "s": options.insert(.dotMatchesLineSeparators)
            case "x": options.insert(.allowCommentsAndWhitespace)
            default:
                return .failure(.permanent("Unsupported flag '\(ch)' — use subset of 'imsx'"), metadata: metadata())
            }
        }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            return .failure(.permanent("Invalid pattern: \(error.localizedDescription)"), metadata: metadata())
        }
        // BUG FIX (HIGH #6 — ReDoS): race the ICU evaluation against a
        // wall-clock timeout. The match work runs on a detached Task so the
        // MainActor never gets stuck inside the backtracker. We can't
        // *interrupt* the ICU engine mid-evaluation, but the timeout-loser
        // branch returns a transient failure to the agent and the orphan
        // Task is left to finish on its own and discard its result —
        // bounded by `maxRegexInputBytes`. To keep `NSTextCheckingResult`
        // (which is not Sendable) from crossing the actor boundary, the
        // detached Task does the full formatting and returns a single
        // String.
        let timeoutNanos = Self.regexEvaluationTimeoutNanoseconds
        let matchTask: Task<String, Never> = Task.detached(priority: .userInitiated) {
            let ns = text as NSString
            let results = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if results.isEmpty { return "No matches." }
            var lines: [String] = ["Matches (\(results.count)):"]
            for (i, res) in results.enumerated() where i < 200 {
                var entry = "#\(i+1): "
                for g in 0..<res.numberOfRanges {
                    let r = res.range(at: g)
                    if r.location == NSNotFound {
                        entry += g == 0 ? "(no match)" : " g\(g)=(nil)"
                    } else {
                        let sub = ns.substring(with: r)
                        if g == 0 { entry += "\"\(sub)\"" }
                        else      { entry += " g\(g)=\"\(sub)\"" }
                    }
                }
                lines.append(entry)
            }
            if results.count > 200 {
                lines.append("(truncated — \(results.count - 200) more matches)")
            }
            return lines.joined(separator: "\n")
        }
        let timeoutTask: Task<Bool, Never> = Task.detached {
            try? await Task.sleep(nanoseconds: timeoutNanos)
            return true
        }
        let raced = await withTaskGroup(of: RegexTestOutcome.self, returning: RegexTestOutcome.self) { group in
            group.addTask { .formatted(await matchTask.value) }
            group.addTask {
                _ = await timeoutTask.value
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        switch raced {
        case .formatted(let text):
            timeoutTask.cancel()
            return .success(.text(text), metadata: metadata())
        case .timedOut:
            matchTask.cancel()
            return .failure(.transient("regex evaluation timed out after \(timeoutNanos / 1_000_000_000)s — pattern may exhibit catastrophic backtracking."),
                            metadata: metadata())
        }
    }

    /// Local sum type for `executeRegexTest`'s match-vs-timeout race.
    private enum RegexTestOutcome: Sendable {
        case formatted(String)
        case timedOut
    }

    // MARK: - hash_compute

    private func executeHashCompute(_ input: AgentToolInput,
                                    metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let algo = input.parameters["algo"]?.stringValue?.lowercased() else {
            return .failure(.permanent("Missing 'algo'"), metadata: metadata())
        }
        let rawInput = input.parameters["input"]?.stringValue
        let path = input.parameters["path"]?.stringValue
        if (rawInput == nil) == (path == nil) {
            return .failure(.permanent("Provide exactly one of 'input' or 'path'"), metadata: metadata())
        }
        // Load bytes (streamed for files > 10 MB).
        let digest: String
        do {
            if let literal = rawInput {
                digest = try Self.hashBytes(Data(literal.utf8), algo: algo)
            } else {
                guard let workspace else {
                    return .failure(.permanent("Workspace not adopted — cannot resolve path."), metadata: metadata())
                }
                let url = try workspace.resolveSubpath(path!)
                // BUG FIX: reject symlinks to close the TOCTOU window between
                // resolveSubpath and the actual open. Without this, a concurrent
                // writer could swap the path to point outside the workspace.
                let resVals = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
                if resVals.isSymbolicLink == true {
                    throw NSError(domain: "UtilityTools", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Path is a symbolic link — not allowed for hash_compute."])
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if size > Self.streamingHashThreshold {
                    digest = try Self.hashFileStreamed(url: url, algo: algo)
                } else {
                    let data = try Data(contentsOf: url)
                    digest = try Self.hashBytes(data, algo: algo)
                }
            }
        } catch {
            return .failure(.permanent("Hash failed: \(error.localizedDescription)"), metadata: metadata())
        }
        return .success(.text(digest), metadata: metadata())
    }

    private static func hashBytes(_ data: Data, algo: String) throws -> String {
        switch algo {
        case "md5":
            return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha1":
            return Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha256":
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha512":
            return SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "base64":
            return data.base64EncodedString()
        default:
            throw NSError(domain: "UtilityTools", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported algo '\(algo)'"])
        }
    }

    private static func hashFileStreamed(url: URL, algo: String) throws -> String {
        // CryptoKit hashers use incremental `update(data:)`.
        switch algo {
        case "md5":
            var h = Insecure.MD5()
            try streamBytes(url: url) { h.update(data: $0) }
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        case "sha1":
            var h = Insecure.SHA1()
            try streamBytes(url: url) { h.update(data: $0) }
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        case "sha256":
            var h = SHA256()
            try streamBytes(url: url) { h.update(data: $0) }
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        case "sha512":
            var h = SHA512()
            try streamBytes(url: url) { h.update(data: $0) }
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        case "base64":
            // Base64 of a large file would balloon memory — keep it non-streaming
            // but enforce a 50 MB hard cap.
            let cap = 50 * 1024 * 1024
            let data = try Data(contentsOf: url)
            if data.count > cap {
                throw NSError(domain: "UtilityTools", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "base64: file exceeds 50 MB"])
            }
            return data.base64EncodedString()
        default:
            throw NSError(domain: "UtilityTools", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported algo '\(algo)'"])
        }
    }

    private static func streamBytes(url: URL, chunk: Int = 64 * 1024,
                                    apply: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let data = handle.readData(ofLength: chunk)
            if data.isEmpty { break }
            apply(data)
        }
    }

    // MARK: - uuid_generate

    private func executeUUIDGenerate(_ input: AgentToolInput,
                                     metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let count = max(1, min(Self.maxUUIDCount,
                               input.parameters["count"]?.intValue ?? 1))
        let version = input.parameters["version"]?.stringValue?.lowercased() ?? "v4"
        var out: [String] = []
        switch version {
        case "v4":
            for _ in 0..<count { out.append(UUID().uuidString) }
        case "v7":
            for _ in 0..<count { out.append(Self.uuidV7()) }
        default:
            return .failure(.permanent("Unsupported version — use 'v4' or 'v7'"), metadata: metadata())
        }
        return .success(.text(out.joined(separator: "\n")), metadata: metadata())
    }

    /// Minimal RFC 9562 UUIDv7: 48-bit unix_ts_ms + 4-bit ver + 12-bit rand_a
    /// + 2-bit var + 62-bit rand_b.
    private static func uuidV7() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let ts = UInt64(Date().timeIntervalSince1970 * 1000)
        bytes[0] = UInt8((ts >> 40) & 0xFF)
        bytes[1] = UInt8((ts >> 32) & 0xFF)
        bytes[2] = UInt8((ts >> 24) & 0xFF)
        bytes[3] = UInt8((ts >> 16) & 0xFF)
        bytes[4] = UInt8((ts >> 8) & 0xFF)
        bytes[5] = UInt8(ts & 0xFF)
        var rng = SystemRandomNumberGenerator()
        for i in 6..<16 { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
        bytes[6] = (bytes[6] & 0x0F) | 0x70            // version 7
        bytes[8] = (bytes[8] & 0x3F) | 0x80            // RFC 4122 variant
        func hex(_ r: ClosedRange<Int>) -> String {
            r.map { String(format: "%02x", bytes[$0]) }.joined()
        }
        return "\(hex(0...3))-\(hex(4...5))-\(hex(6...7))-\(hex(8...9))-\(hex(10...15))"
    }

    // MARK: - password_generate

    private func executePasswordGenerate(_ input: AgentToolInput,
                                         metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let length = input.parameters["length"]?.intValue else {
            return .failure(.permanent("Missing 'length'"), metadata: metadata())
        }
        guard (8...128).contains(length) else {
            return .failure(.permanent("length must be 8..128"), metadata: metadata())
        }
        let count = max(1, min(Self.maxPasswordCount, input.parameters["count"]?.intValue ?? 1))
        let upper = input.parameters["upper"]?.boolValue ?? true
        let lower = input.parameters["lower"]?.boolValue ?? true
        let digit = input.parameters["digit"]?.boolValue ?? true
        let symbol = input.parameters["symbol"]?.boolValue ?? false
        let excludeAmbiguous = input.parameters["exclude_ambiguous"]?.boolValue ?? false

        var charset = ""
        if upper { charset += "ABCDEFGHIJKLMNOPQRSTUVWXYZ" }
        if lower { charset += "abcdefghijklmnopqrstuvwxyz" }
        if digit { charset += "0123456789" }
        if symbol { charset += "!@#$%^&*()-_=+[]{};:,.<>/?" }
        if excludeAmbiguous {
            for c in "0O1lI" {
                charset = charset.replacingOccurrences(of: String(c), with: "")
            }
        }
        if charset.isEmpty {
            return .failure(.permanent("At least one of upper/lower/digit/symbol must be true."),
                            metadata: metadata())
        }
        var rng = SystemRandomNumberGenerator()
        let chars = Array(charset.unicodeScalars)
        var pws: [String] = []
        for _ in 0..<count {
            var s = ""
            s.reserveCapacity(length)
            for _ in 0..<length {
                let idx = Int.random(in: 0..<chars.count, using: &rng)
                s.unicodeScalars.append(chars[idx])
            }
            pws.append(s)
        }
        return .success(.text(pws.joined(separator: "\n")), metadata: metadata())
    }

    // MARK: - qr_encode

    private func executeQREncode(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let text = input.parameters["text"]?.stringValue, !text.isEmpty else {
            return .failure(.permanent("Missing 'text'"), metadata: metadata())
        }
        guard let outputPath = input.parameters["output_path"]?.stringValue else {
            return .failure(.permanent("Missing 'output_path'"), metadata: metadata())
        }
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted — cannot resolve output_path."),
                            metadata: metadata())
        }
        let eclRaw = input.parameters["ecl"]?.stringValue?.uppercased() ?? "M"
        guard ["L", "M", "Q", "H"].contains(eclRaw) else {
            return .failure(.permanent("Invalid 'ecl' — use L/M/Q/H."), metadata: metadata())
        }
        let url: URL
        do {
            url = try workspace.resolveSubpath(outputPath)
        } catch {
            return .failure(.permanent("Path rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = eclRaw
        guard let ciOut = filter.outputImage else {
            return .failure(.permanent("CIFilter produced no output image."), metadata: metadata())
        }
        // Scale up so the rendered module pixels are comfortable to scan.
        let scaled = ciOut.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        guard let tiff = nsImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return .failure(.permanent("Failed to encode PNG."), metadata: metadata())
        }
        do {
            try WorkspaceSafeWriter.write(png, to: url, workspaceRoot: workspace.rootURL, permissions: 0o600)
        } catch {
            return .failure(.permanent("Write failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("QR code written to \(url.path) (\(png.count) bytes, ECL=\(eclRaw))."),
                        metadata: metadata())
    }

    // MARK: - qr_decode

    private func executeQRDecode(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let path = input.parameters["image_path"]?.stringValue else {
            return .failure(.permanent("Missing 'image_path'"), metadata: metadata())
        }
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted — cannot resolve image_path."),
                            metadata: metadata())
        }
        let url: URL
        do {
            url = try workspace.resolveSubpath(path)
        } catch {
            return .failure(.permanent("Path rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        // BUG FIX: reject symlinks to close the TOCTOU window between
        // resolveSubpath and the actual open (same class as hash_compute).
        if let resVals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
           resVals.isSymbolicLink == true {
            return .failure(.permanent("Path is a symbolic link — not allowed for qr_decode."),
                            metadata: metadata())
        }
        guard let ci = CIImage(contentsOf: url) else {
            return .failure(.permanent("Unable to read image at \(url.lastPathComponent)."),
                            metadata: metadata())
        }
        let ctx = CIContext()
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode,
                                        context: ctx,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else {
            return .failure(.permanent("QR detector unavailable."), metadata: metadata())
        }
        let features = detector.features(in: ci).compactMap { $0 as? CIQRCodeFeature }
        guard let first = features.first, let payload = first.messageString else {
            return .success(.text("(no QR code found)"), metadata: metadata())
        }
        return .success(.text(payload), metadata: metadata())
    }

    // MARK: - unit_convert

    private func executeUnitConvert(_ input: AgentToolInput,
                                    metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let valueStr = input.parameters["value"]?.stringValue,
              let fromRaw = input.parameters["from"]?.stringValue,
              let toRaw = input.parameters["to"]?.stringValue else {
            return .failure(.permanent("Missing value/from/to"), metadata: metadata())
        }
        guard let v = Double(valueStr.trimmingCharacters(in: .whitespaces)) else {
            return .failure(.permanent("'value' must be numeric (got '\(valueStr)')"),
                            metadata: metadata())
        }
        let from = fromRaw.lowercased().trimmingCharacters(in: .whitespaces)
        let to = toRaw.lowercased().trimmingCharacters(in: .whitespaces)
        guard let spec = UnitRegistry.lookup(from),
              let dst = UnitRegistry.lookup(to) else {
            return .failure(.permanent("Unknown unit '\(from)' or '\(to)'."),
                            metadata: metadata())
        }
        guard spec.dimension == dst.dimension else {
            return .failure(.permanent("Cannot convert \(spec.dimension) → \(dst.dimension) across dimensions."),
                            metadata: metadata())
        }
        let converted: Double
        if spec.dimension == "temperature" {
            converted = UnitRegistry.convertTemperature(v, from: spec.unitName, to: dst.unitName)
        } else {
            // Unit scalar system: convert to base, then scale.
            let base = v * spec.toBase
            converted = base / dst.toBase
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 6
        let rendered = formatter.string(from: NSNumber(value: converted)) ?? String(converted)
        return .success(.text("\(rendered) \(dst.unitName)"), metadata: metadata())
    }

    // MARK: - timer_set

    private func executeTimerSet(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let seconds = input.parameters["seconds"]?.intValue else {
            return .failure(.permanent("Missing 'seconds'"), metadata: metadata())
        }
        guard let message = input.parameters["message"]?.stringValue, !message.isEmpty else {
            return .failure(.permanent("Missing 'message'"), metadata: metadata())
        }
        let delay = max(Self.minTimerSeconds, min(Self.maxTimerSeconds, TimeInterval(seconds)))
        // Allow `title|body` form; default title to "Timer".
        var title = "Timer"
        var body = message
        if let pipe = message.firstIndex(of: "|") {
            let a = String(message[..<pipe]).trimmingCharacters(in: .whitespaces)
            let b = String(message[message.index(after: pipe)...]).trimmingCharacters(in: .whitespaces)
            if !a.isEmpty { title = a }
            if !b.isEmpty { body = b }
        }
        // Ensure authorization via the notification center. We don't depend on
        // the sibling `NotificationTool` here because it caches its grant
        // decision per-instance; routing directly keeps the tool usable even
        // if NotificationTool isn't wired yet.
        let center = UNUserNotificationCenter.current()
        do {
            // BUG FIX: capture the granted bool — requestAuthorization returns
            // false (not throws) when the user denies permission.
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard granted else {
                return .failure(.permanent("Notification permission denied. Grant it in System Settings > Notifications > Biscuits."),
                                metadata: metadata())
            }
        } catch {
            return .failure(.permanent("Notifications permission denied: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(256))
        content.body = String(body.prefix(2048))
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let id = UUID().uuidString
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            return .failure(.transient("Failed to schedule notification: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("Timer \(id) fires in \(Int(delay))s."), metadata: metadata())
    }
}

// MARK: - Unit registry

/// Tiny table of unit aliases + their conversion factor to a per-dimension
/// base. Temperature is handled separately because it has non-zero offsets.
///
/// Scope: covers the pragmatic subset the agent is most likely to encounter
/// — length, mass, temperature, time, data, volume, speed. Astronomical
/// units, imperial volume oddities, and angular units are deliberately out.
enum UnitRegistry {
    struct Spec {
        let unitName: String      // Canonical name (for rendering).
        let dimension: String     // "length", "mass", "temperature", etc.
        let toBase: Double        // Multiplier to convert value → base units.
    }

    /// Base units: meter (length), kilogram (mass), second (time),
    /// byte (data), liter (volume), meters-per-second (speed),
    /// celsius (temperature, handled specially).
    private static let table: [String: Spec] = [
        // Length (base: meter)
        "m": Spec(unitName: "m", dimension: "length", toBase: 1),
        "meter": Spec(unitName: "m", dimension: "length", toBase: 1),
        "meters": Spec(unitName: "m", dimension: "length", toBase: 1),
        "cm": Spec(unitName: "cm", dimension: "length", toBase: 0.01),
        "mm": Spec(unitName: "mm", dimension: "length", toBase: 0.001),
        "km": Spec(unitName: "km", dimension: "length", toBase: 1000),
        "in": Spec(unitName: "in", dimension: "length", toBase: 0.0254),
        "inch": Spec(unitName: "in", dimension: "length", toBase: 0.0254),
        "inches": Spec(unitName: "in", dimension: "length", toBase: 0.0254),
        "ft": Spec(unitName: "ft", dimension: "length", toBase: 0.3048),
        "foot": Spec(unitName: "ft", dimension: "length", toBase: 0.3048),
        "feet": Spec(unitName: "ft", dimension: "length", toBase: 0.3048),
        "yd": Spec(unitName: "yd", dimension: "length", toBase: 0.9144),
        "yard": Spec(unitName: "yd", dimension: "length", toBase: 0.9144),
        "mi": Spec(unitName: "mi", dimension: "length", toBase: 1609.344),
        "mile": Spec(unitName: "mi", dimension: "length", toBase: 1609.344),
        "miles": Spec(unitName: "mi", dimension: "length", toBase: 1609.344),
        "nmi": Spec(unitName: "nmi", dimension: "length", toBase: 1852),

        // Mass (base: kilogram)
        "kg": Spec(unitName: "kg", dimension: "mass", toBase: 1),
        "g": Spec(unitName: "g", dimension: "mass", toBase: 0.001),
        "gram": Spec(unitName: "g", dimension: "mass", toBase: 0.001),
        "grams": Spec(unitName: "g", dimension: "mass", toBase: 0.001),
        "mg": Spec(unitName: "mg", dimension: "mass", toBase: 1e-6),
        "lb": Spec(unitName: "lb", dimension: "mass", toBase: 0.45359237),
        "pound": Spec(unitName: "lb", dimension: "mass", toBase: 0.45359237),
        "pounds": Spec(unitName: "lb", dimension: "mass", toBase: 0.45359237),
        "oz": Spec(unitName: "oz", dimension: "mass", toBase: 0.028349523125),
        "ton": Spec(unitName: "ton", dimension: "mass", toBase: 907.18474),
        "tonne": Spec(unitName: "tonne", dimension: "mass", toBase: 1000),

        // Temperature (base: celsius — offsets handled by convertTemperature)
        "c": Spec(unitName: "°C", dimension: "temperature", toBase: 1),
        "celsius": Spec(unitName: "°C", dimension: "temperature", toBase: 1),
        "f": Spec(unitName: "°F", dimension: "temperature", toBase: 1),
        "fahrenheit": Spec(unitName: "°F", dimension: "temperature", toBase: 1),
        "k": Spec(unitName: "K", dimension: "temperature", toBase: 1),
        "kelvin": Spec(unitName: "K", dimension: "temperature", toBase: 1),

        // Time (base: second)
        "s": Spec(unitName: "s", dimension: "time", toBase: 1),
        "sec": Spec(unitName: "s", dimension: "time", toBase: 1),
        "second": Spec(unitName: "s", dimension: "time", toBase: 1),
        "seconds": Spec(unitName: "s", dimension: "time", toBase: 1),
        "ms": Spec(unitName: "ms", dimension: "time", toBase: 0.001),
        "min": Spec(unitName: "min", dimension: "time", toBase: 60),
        "minute": Spec(unitName: "min", dimension: "time", toBase: 60),
        "minutes": Spec(unitName: "min", dimension: "time", toBase: 60),
        "h": Spec(unitName: "h", dimension: "time", toBase: 3600),
        "hour": Spec(unitName: "h", dimension: "time", toBase: 3600),
        "hours": Spec(unitName: "h", dimension: "time", toBase: 3600),
        "day": Spec(unitName: "day", dimension: "time", toBase: 86400),
        "days": Spec(unitName: "day", dimension: "time", toBase: 86400),
        "week": Spec(unitName: "week", dimension: "time", toBase: 604800),

        // Data (base: byte)
        "b": Spec(unitName: "B", dimension: "data", toBase: 1),
        "byte": Spec(unitName: "B", dimension: "data", toBase: 1),
        "bytes": Spec(unitName: "B", dimension: "data", toBase: 1),
        "kb": Spec(unitName: "KB", dimension: "data", toBase: 1000),
        "kib": Spec(unitName: "KiB", dimension: "data", toBase: 1024),
        "mb": Spec(unitName: "MB", dimension: "data", toBase: 1_000_000),
        "mib": Spec(unitName: "MiB", dimension: "data", toBase: 1_048_576),
        "gb": Spec(unitName: "GB", dimension: "data", toBase: 1_000_000_000),
        "gib": Spec(unitName: "GiB", dimension: "data", toBase: 1_073_741_824),
        "tb": Spec(unitName: "TB", dimension: "data", toBase: 1e12),
        "tib": Spec(unitName: "TiB", dimension: "data", toBase: pow(1024, 4)),

        // Volume (base: liter)
        "l": Spec(unitName: "L", dimension: "volume", toBase: 1),
        "liter": Spec(unitName: "L", dimension: "volume", toBase: 1),
        "liters": Spec(unitName: "L", dimension: "volume", toBase: 1),
        "ml": Spec(unitName: "mL", dimension: "volume", toBase: 0.001),
        "gal": Spec(unitName: "gal", dimension: "volume", toBase: 3.785411784),
        "gallon": Spec(unitName: "gal", dimension: "volume", toBase: 3.785411784),
        "cup": Spec(unitName: "cup", dimension: "volume", toBase: 0.2365882365),
        "floz": Spec(unitName: "floz", dimension: "volume", toBase: 0.0295735296875),

        // Speed (base: m/s)
        "mps": Spec(unitName: "m/s", dimension: "speed", toBase: 1),
        "m/s": Spec(unitName: "m/s", dimension: "speed", toBase: 1),
        "kph": Spec(unitName: "km/h", dimension: "speed", toBase: 1000.0/3600),
        "km/h": Spec(unitName: "km/h", dimension: "speed", toBase: 1000.0/3600),
        "mph": Spec(unitName: "mph", dimension: "speed", toBase: 1609.344/3600),
        "knot": Spec(unitName: "knot", dimension: "speed", toBase: 1852.0/3600),
        "knots": Spec(unitName: "knot", dimension: "speed", toBase: 1852.0/3600),
    ]

    static func lookup(_ s: String) -> Spec? {
        table[s] ?? table[s.replacingOccurrences(of: " ", with: "")]
    }

    static func convertTemperature(_ v: Double, from: String, to: String) -> Double {
        let celsius: Double
        switch from {
        case "°C": celsius = v
        case "°F": celsius = (v - 32) * 5.0 / 9.0
        case "K":  celsius = v - 273.15
        default:   celsius = v
        }
        switch to {
        case "°C": return celsius
        case "°F": return celsius * 9.0 / 5.0 + 32
        case "K":  return celsius + 273.15
        default:   return celsius
        }
    }
}
