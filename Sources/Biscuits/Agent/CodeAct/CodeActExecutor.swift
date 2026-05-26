import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - CodeAct Executor

/// Owns per-conversation Python state and runs `python_act` blocks inside the
/// existing Linux VM. One executor per app — sessions are keyed by conversation
/// ID. See `Agent/CodeAct/CodeActSession.swift` for the design rationale.
@MainActor
final class CodeActExecutor {
    private let linuxBridge: LinuxBridge
    private let toolRouter: AssistantToolRouter
    private let eventStore: AgentEventStore?

    /// Per-conversation session bookkeeping. The actual Python `globals()` dict
    /// is pickled inside the VM at `<linuxDir>/state.pkl` between calls.
    private var sessions: [UUID: CodeActSession] = [:]

    /// Tracks which conversations currently have an active `run()` call in flight.
    /// `resetSession` checks this flag and defers cleanup until execution completes
    /// to prevent confusing ENOENT errors when the host dir is deleted mid-execution.
    private var executingConversations: Set<UUID> = []
    /// Conversations whose reset was deferred because execution was in flight.
    /// Checked and cleared at the end of each `run()` call.
    private var pendingResets: Set<UUID> = []

    /// Hash of the last generated tool stub content, keyed by conversation.
    /// Used to skip redundant file writes when the tool catalog hasn't changed
    /// between calls within the SAME conversation. Each conversation gets its
    /// own hash so a second conversation always writes its own `biscuits_tools.py`.
    private var lastToolStubHashByConversation: [UUID: Int] = [:]

    /// Live stdout/stderr stream — ChatViewModel subscribes and forwards to the
    /// expandable code/output card in the active assistant message.
    let outputStream = PassthroughSubject<CodeActOutputChunk, Never>()

    /// Wall-clock cap on a single python_act call. The wrapper script enforces
    /// the same cap on the Python side via signal.alarm so a runaway loop is
    /// killed even if the runCommand timeout is hit first.
    static let perCallTimeoutSeconds: Int = 120

    init(linuxBridge: LinuxBridge, toolRouter: AssistantToolRouter, eventStore: AgentEventStore?) {
        self.linuxBridge = linuxBridge
        self.toolRouter = toolRouter
        self.eventStore = eventStore
    }

    // MARK: - Session lifecycle

    /// Get the existing session for a conversation, or create a new one. The
    /// first call for a conversation drops the auto-generated `biscuits_tools.py`
    /// + the wrapper script into the session dir; subsequent calls reuse them.
    private func session(for conversationID: UUID) async -> CodeActSession {
        if let existing = sessions[conversationID] {
            return existing
        }
        let convStr = conversationID.uuidString
        let linuxDir = "/mnt/shared/codeact/\(convStr)"
        let hostDir = linuxBridge.sharedDirectory
            .appendingPathComponent("codeact", isDirectory: true)
            .appendingPathComponent(convStr, isDirectory: true)
        let session = CodeActSession(
            conversationID: conversationID,
            linuxDir: linuxDir,
            hostDir: hostDir,
            seq: 0
        )
        sessions[conversationID] = session
        await prepareSessionDir(session)
        return session
    }

    /// Wipe a session. Called when the user deletes a conversation so we don't
    /// leak per-conversation pickle state on disk.
    ///
    /// If a `run()` call is currently in flight for this conversation, the
    /// cleanup is deferred until the run completes. This prevents confusing
    /// ENOENT errors or partial reads from `result.json` when the host
    /// directory is deleted out from under an active execution.
    func resetSession(conversationID: UUID) {
        if executingConversations.contains(conversationID) {
            // Defer cleanup — the end of `run()` will pick this up.
            pendingResets.insert(conversationID)
            BiscuitsLog.assistant.info("CodeAct resetSession deferred for \(conversationID) — execution in flight")
            return
        }
        performReset(conversationID: conversationID)
    }

    /// Actually perform the session cleanup (called directly or deferred).
    private func performReset(conversationID: UUID) {
        lastToolStubHashByConversation.removeValue(forKey: conversationID)
        guard let session = sessions.removeValue(forKey: conversationID) else { return }
        try? FileManager.default.removeItem(at: session.hostDir)
        // Best-effort cleanup inside the VM as well — fire-and-forget.
        // Defense-in-depth: route the dir through `shellQuote` even though
        // session.linuxDir is currently UUID-derived. Same shell-injection
        // class as fixes #26 / #58 / #87 / #88 / #100 / #109. Pre-quote
        // before the Task hop so we don't have to capture self.
        let quotedDir = "'" + session.linuxDir.replacingOccurrences(of: "'", with: "'\\''") + "'"
        Task { [linuxBridge] in
            _ = await linuxBridge.exec("rm -rf \(quotedDir)", timeout: 5)
        }
    }

    // MARK: - Run

    /// Execute one `python_act` block. Spawns a fresh `python3` process inside
    /// the VM, with the persistent globals loaded from the previous call's
    /// pickle file. Streams stdout/stderr live via `outputStream` and returns
    /// the final result on completion.
    func run(conversationID: UUID, toolCallID: String, parentMessageID: String?, code: String) async -> CodeActResult {
        // (Plan Mode rebrand — execution always runs for real now.)

        let start = Date()
        executingConversations.insert(conversationID)
        // Bump seq atomically (no intervening await) so concurrent runs on the
        // same conversation each see a distinct sequence number. The session is
        // stored BEFORE the await in `session(for:)`, so the second concurrent
        // caller finds the existing entry instead of racing to create a second.
        var session = await session(for: conversationID)
        session.seq += 1
        sessions[conversationID] = session
        let seq = session.seq

        // Per-call paths under the session dir.
        // Sanitize toolCallID to prevent path traversal — the model controls
        // this string, and values containing "/" or ".." could create files
        // outside the expected call directory.
        let rawCallID = toolCallID.isEmpty ? UUID().uuidString : toolCallID
        // Strip any character that could be used for path traversal.
        let callID = rawCallID
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "__")
            .replacingOccurrences(of: "\0", with: "")
        let callRelDir = "calls/\(callID)"
        let hostCallDir = session.hostDir.appendingPathComponent(callRelDir, isDirectory: true)
        let hostInbox = hostCallDir.appendingPathComponent("inbox", isDirectory: true)
        let hostOutbox = hostCallDir.appendingPathComponent("outbox", isDirectory: true)
        let hostStreamLog = hostCallDir.appendingPathComponent("stream.log")
        let hostUserCode = hostCallDir.appendingPathComponent("user_code.py")
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: hostInbox, withIntermediateDirectories: true)
            try fm.createDirectory(at: hostOutbox, withIntermediateDirectories: true)
            // TOCTOU guard (drift from fix #91 pattern): user_code.py holds the
            // Python the agent is about to execute — it routinely contains
            // credentials pulled from tool outputs, OAuth tokens extracted
            // from env, and user prompt content the model paraphrased into
            // code. stream.log captures the wrapper's stdout/stderr, which
            // accumulates whatever those Python bodies print — same
            // sensitivity surface (credentials, OAuth tokens, paraphrased
            // user content). The default atomic-write path would birth
            // these files 0644 (process umask 0022), briefly exposing
            // them to any local reader during the rename→open window.
            // Narrow umask so the temp file is born 0600. Subsequent
            // Python `open(..., 'a')` appends inherit the seed-write
            // mode, so narrowing the create call locks the file 0600
            // for the session's lifetime. Sibling-fix drift from fixes
            // #119 (user_code.py), #129 (RPC outbox), #153 / #154
            // (run_session.py + biscuits_tools.py in the same session
            // dir) — fix #161 closes the last unprotected write site
            // in the CodeAct session dir.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            // Truncate stream.log so the tailer starts at offset 0.
            try Data().write(to: hostStreamLog)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostStreamLog.path)
            try Data(code.utf8).write(to: hostUserCode)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostUserCode.path)
        } catch {
            return CodeActResult(
                stdout: "",
                stderr: "Failed to set up CodeAct session dir: \(error.localizedDescription)",
                exitCode: -1,
                timedOut: false,
                droppedGlobals: [],
                durationMs: Date().timeIntervalSince(start) * 1000
            )
        }

        // Refresh the auto-generated tool stubs every call — the model may have
        // requested a new MCP connection in the previous turn, and we want it
        // available from Python on the next turn without restarting anything.
        await regenerateToolStubs(session: session)

        let linuxCallDir = "\(session.linuxDir)/\(callRelDir)"
        let watcher = CodeActRPCWatcher(
            conversationID: conversationID,
            parentToolCallID: callID,
            parentMessageID: parentMessageID,
            inboxDir: hostInbox,
            outboxDir: hostOutbox,
            router: toolRouter,
            eventStore: eventStore
        )
        let tailer = CodeActOutputTailer(
            conversationID: conversationID,
            toolCallID: callID,
            logURL: hostStreamLog,
            subject: outputStream
        )
        watcher.start()
        tailer.start()

        // Build and run the python command. The wrapper script:
        //   - loads previous globals from <session_dir>/state.pkl if present
        //   - imports biscuits_tools (drops a temp file path on sys.path)
        //   - exec()s the user code with those globals
        //   - pickles the resulting globals back, dropping unpicklables
        //   - tees its stdout/stderr to <call_dir>/stream.log
        let timeout = Self.perCallTimeoutSeconds
        let cmd = [
            "cd \(shellQuote(session.linuxDir))",
            "&&",
            "python3 \(shellQuote("\(session.linuxDir)/run_session.py")) \(shellQuote(linuxCallDir))"
        ].joined(separator: " ")
        let bashResult = await linuxBridge.exec(cmd, timeout: timeout + 5)

        await tailer.stop()
        await watcher.stop()

        // The wrapper script writes the structured result envelope to
        // <call_dir>/result.json so we can read stdout/stderr/exit cleanly
        // even if runCommand truncated the serial output.
        let hostResult = hostCallDir.appendingPathComponent("result.json")
        var stdout = ""
        var stderr = ""
        var exitCode = bashResult.exitCode
        var droppedGlobals: [String] = []
        var timedOut = false
        if let data = try? Data(contentsOf: hostResult),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            stdout = obj["stdout"] as? String ?? ""
            stderr = obj["stderr"] as? String ?? ""
            if let code = obj["exit"] as? Int { exitCode = code }
            droppedGlobals = obj["dropped"] as? [String] ?? []
            timedOut = obj["timed_out"] as? Bool ?? false
        } else {
            // Fall back to the raw bash output. Useful when the wrapper itself
            // crashed before it could emit result.json (e.g. python3 missing).
            stdout = bashResult.stdout
            if bashResult.exitCode != 0 {
                stderr = bashResult.stdout
                stdout = ""
            }
        }

        let duration = Date().timeIntervalSince(start) * 1000
        BiscuitsLog.assistant.info(
            "python_act #\(seq) conv=\(conversationID.uuidString.prefix(8)) exit=\(exitCode) dur=\(Int(duration))ms"
        )

        // Mark execution as complete and process any deferred reset.
        executingConversations.remove(conversationID)
        if pendingResets.remove(conversationID) != nil {
            BiscuitsLog.assistant.info("CodeAct processing deferred resetSession for \(conversationID)")
            performReset(conversationID: conversationID)
        }

        return CodeActResult(
            stdout: stdout,
            stderr: stderr,
            exitCode: exitCode,
            timedOut: timedOut,
            droppedGlobals: droppedGlobals,
            durationMs: duration
        )
    }

    // MARK: - Session dir setup

    /// Create the session dir on first use, drop the wrapper script. The tool
    /// stub file is regenerated on every call (in `regenerateToolStubs`) so it
    /// always reflects the current router state.
    private func prepareSessionDir(_ session: CodeActSession) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: session.hostDir, withIntermediateDirectories: true)
        try? fm.createDirectory(
            at: session.hostDir.appendingPathComponent("calls", isDirectory: true),
            withIntermediateDirectories: true
        )
        // Drop the wrapper script. Hostside write so we don't pay a serial
        // round-trip for the (large) script body.
        // TOCTOU guard (drift from fix #91 pattern): the wrapper script is
        // a static compile-time string today, but the file lives in the
        // session dir alongside user_code.py (fix #119) and the RPC outbox
        // (fix #129) — both of which we already narrow. Keep posture
        // consistent across the session dir so a future edit that moves
        // dynamic content into the wrapper inherits the right mode.
        let wrapperURL = session.hostDir.appendingPathComponent("run_session.py")
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try? Data(Self.wrapperScript.utf8).write(to: wrapperURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wrapperURL.path)
    }

    /// Generate `biscuits_tools.py` from the router's current tool catalog.
    /// Idempotent and cheap — called at the top of every `run` so the model
    /// always sees the freshest tool list, including MCP tools that were added
    /// mid-conversation via `request_mcp_connection`.
    private func regenerateToolStubs(session: CodeActSession) async {
        let defs = toolRouter.allToolDefinitions(format: .anthropic)
        var lines: [String] = []
        lines.append("# Auto-generated by CodeActExecutor.regenerateToolStubs.")
        lines.append("# DO NOT EDIT — this file is rewritten before every python_act call.")
        lines.append("import json, os, time, uuid")
        lines.append("")
        lines.append("# Set by run_session.py before exec()ing the user block.")
        lines.append("_BISCUITS_INBOX = os.environ.get('BISCUITS_INBOX', '')")
        lines.append("_BISCUITS_OUTBOX = os.environ.get('BISCUITS_OUTBOX', '')")
        lines.append("")
        lines.append("class CodeActToolError(RuntimeError):")
        lines.append("    \"\"\"Raised when the host returns isError=True for a tool dispatch.\"\"\"")
        lines.append("    def __init__(self, tool, message):")
        lines.append("        super().__init__(f'{tool}: {message}')")
        lines.append("        self.tool = tool")
        lines.append("        self.message = message")
        lines.append("")
        lines.append("def _biscuits_call(tool_name, **kwargs):")
        lines.append("    \"\"\"Send a JSON-RPC request to the host and block until the response file appears.\"\"\"")
        lines.append("    rid = uuid.uuid4().hex")
        lines.append("    req_path = os.path.join(_BISCUITS_INBOX, f'{rid}.req.json')")
        lines.append("    resp_path = os.path.join(_BISCUITS_OUTBOX, f'{rid}.resp.json')")
        lines.append("    payload = {'tool': tool_name, 'args': kwargs}")
        lines.append("    tmp = req_path + '.tmp'")
        lines.append("    with open(tmp, 'w') as f:")
        lines.append("        json.dump(payload, f)")
        lines.append("    os.rename(tmp, req_path)  # atomic publish so the host never sees a half-written file")
        lines.append("    # Busy-wait for the response. The host watcher polls at 30ms; we poll at 10ms")
        lines.append("    # so we never miss a response by more than one host tick.")
        lines.append("    deadline = time.monotonic() + 110  # leave headroom under the 120s host cap")
        lines.append("    while time.monotonic() < deadline:")
        lines.append("        if os.path.exists(resp_path):")
        lines.append("            with open(resp_path) as f:")
        lines.append("                resp = json.load(f)")
        lines.append("            try:")
        lines.append("                os.remove(resp_path)")
        lines.append("            except OSError:")
        lines.append("                pass")
        lines.append("            content = resp.get('content', '')")
        lines.append("            if resp.get('isError'):")
        lines.append("                raise CodeActToolError(tool_name, content)")
        lines.append("            # Try to JSON-decode the content; fall back to raw string.")
        lines.append("            try:")
        lines.append("                return json.loads(content)")
        lines.append("            except (ValueError, TypeError):")
        lines.append("                return content")
        lines.append("        time.sleep(0.01)")
        lines.append("    raise TimeoutError(f'Tool {tool_name} timed out waiting for host response')")
        lines.append("")

        // Per-tool wrappers. We generate one Python function per tool the
        // router currently exposes. Param names come from the JSON Schema; we
        // pass them as **kwargs through `_biscuits_call`.
        for def in defs {
            guard let name = Self.toolName(of: def) else { continue }
            // Skip the python_act tool itself — recursion would deadlock the
            // single VM serial queue.
            if name == "python_act" { continue }
            let description = Self.toolDescription(of: def)
            let params = Self.toolParameters(of: def)
            let pythonName = Self.sanitizePythonIdentifier(name)
            let signature: String
            if params.isEmpty {
                signature = "def \(pythonName)():"
            } else {
                let formals = params.map { p in
                    p.required ? p.name : "\(p.name)=None"
                }.joined(separator: ", ")
                signature = "def \(pythonName)(\(formals)):"
            }
            lines.append(signature)
            lines.append("    \"\"\"\(escapeDocstring(description))\"\"\"")
            if params.isEmpty {
                lines.append("    return _biscuits_call(\(pythonLiteral(name)))")
            } else {
                lines.append("    _kw = {}")
                for p in params {
                    lines.append("    if \(p.name) is not None: _kw[\(pythonLiteral(p.originalName))] = \(p.name)")
                }
                lines.append("    return _biscuits_call(\(pythonLiteral(name)), **_kw)")
            }
            lines.append("")
            // If the original tool name was renamed for Python (e.g. mcp__foo__bar
            // → mcp_foo_bar) ALSO expose it under the original name as a string
            // in a `TOOLS_BY_NAME` dict so the model can call it dynamically.
            if pythonName != name {
                // Nothing to do — TOOLS_BY_NAME is built below from the same source.
            }
        }

        // Lookup table mapping the original tool name → callable, useful when
        // the model wants to dispatch dynamically (`TOOLS_BY_NAME["mcp__github__create_pr"](...)`).
        lines.append("TOOLS_BY_NAME = {")
        for def in defs {
            guard let name = Self.toolName(of: def) else { continue }
            if name == "python_act" { continue }
            let pythonName = Self.sanitizePythonIdentifier(name)
            lines.append("    \(pythonLiteral(name)): \(pythonName),")
        }
        lines.append("}")
        lines.append("")

        let body = lines.joined(separator: "\n")
        // Skip the file write if the content hasn't changed since last time
        // for THIS conversation. Keyed per-conversation so a new conversation
        // always gets its own biscuits_tools.py written to its session dir.
        let hash = body.hashValue
        guard hash != lastToolStubHashByConversation[session.conversationID] else { return }
        lastToolStubHashByConversation[session.conversationID] = hash

        let hostURL = session.hostDir.appendingPathComponent("biscuits_tools.py")
        // TOCTOU guard (drift from fix #91 pattern): biscuits_tools.py is
        // regenerated on every python_act call from the live tool catalog.
        // Tool definitions can carry MCP server descriptions, custom HTTP
        // tool manifests, and parameter docstrings paraphrased from upstream
        // schemas — none of which should sit at 0644 even momentarily. Match
        // the posture of user_code.py (fix #119) and the RPC outbox (fix
        // #129) which live in the same session dir.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try? Data(body.utf8).write(to: hostURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostURL.path)
    }

    // MARK: - Helpers

    /// Single-quote-escape a string for safe interpolation into a bash command.
    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func toolName(of def: [String: Any]) -> String? {
        if let name = def["name"] as? String { return name } // Anthropic
        if let fn = def["function"] as? [String: Any], let name = fn["name"] as? String { return name } // OpenAI
        return nil
    }

    private static func toolDescription(of def: [String: Any]) -> String {
        if let desc = def["description"] as? String { return desc }
        if let fn = def["function"] as? [String: Any], let desc = fn["description"] as? String { return desc }
        return ""
    }

    /// One parameter extracted from a tool's JSON Schema.
    private struct PyParam {
        /// Sanitized Python-safe identifier.
        let name: String
        /// Original schema name (used as the dict key when sending the RPC).
        let originalName: String
        let required: Bool
    }

    private static func toolParameters(of def: [String: Any]) -> [PyParam] {
        let schema: [String: Any]
        if let s = def["input_schema"] as? [String: Any] {
            schema = s
        } else if let fn = def["function"] as? [String: Any], let s = fn["parameters"] as? [String: Any] {
            schema = s
        } else {
            return []
        }
        let props = schema["properties"] as? [String: Any] ?? [:]
        let requiredList = (schema["required"] as? [String]) ?? []
        let requiredSet = Set(requiredList)
        // Stable order: required first, then alphabetical. Python doesn't
        // allow non-default args after default args, so we have to group.
        let names = props.keys.sorted()
        var required: [PyParam] = []
        var optional: [PyParam] = []
        for n in names {
            let py = sanitizePythonIdentifier(n)
            let p = PyParam(name: py, originalName: n, required: requiredSet.contains(n))
            if p.required { required.append(p) } else { optional.append(p) }
        }
        return required + optional
    }

    private static func sanitizePythonIdentifier(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ch.isLetter || ch.isNumber || ch == "_" {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        if let first = out.first, first.isNumber {
            out = "_" + out
        }
        if out.isEmpty { out = "_arg" }
        // Reserve the leading underscore prefix for our internals.
        if Self.pythonReservedWords.contains(out) { out = "\(out)_" }
        return out
    }

    private static let pythonReservedWords: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break",
        "class", "continue", "def", "del", "elif", "else", "except", "finally",
        "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal",
        "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"
    ]

    // MARK: - Wrapper script (run_session.py)

    /// Static Python wrapper that gets dropped into each session dir on first
    /// use. Argv: `<call_dir>` — the per-call directory containing
    /// `user_code.py`, `inbox/`, `outbox/`, `stream.log`. Reads/writes the
    /// per-session pickle at `<session_dir>/state.pkl`.
    ///
    /// The wrapper:
    ///   - Sets BISCUITS_INBOX/OUTBOX env vars before importing biscuits_tools
    ///     so the generated stubs can find the RPC dirs.
    ///   - Tees stdout + stderr to stream.log with `O ` / `E ` line prefixes
    ///     so the host tailer can route them into the right column.
    ///   - Loads `state.pkl` into the exec()'d globals, runs the user code,
    ///     pickles back what survives, and writes a structured `result.json`
    ///     so the host doesn't have to parse stdout.
    ///   - Honors a hard 110-second SIGALRM as belt-and-braces against an
    ///     infinite loop that the host's runCommand timeout might miss.
    private static let wrapperScript: String = ##"""
import os, sys, json, pickle, traceback, signal, io, time

if len(sys.argv) < 2:
    sys.stderr.write("run_session.py: missing call dir argv\n")
    sys.exit(2)

CALL_DIR = sys.argv[1]
SESSION_DIR = os.path.dirname(os.path.dirname(CALL_DIR))  # .../calls/<id> -> .../
STATE_PATH = os.path.join(SESSION_DIR, "state.pkl")
USER_CODE_PATH = os.path.join(CALL_DIR, "user_code.py")
INBOX = os.path.join(CALL_DIR, "inbox")
OUTBOX = os.path.join(CALL_DIR, "outbox")
STREAM_LOG = os.path.join(CALL_DIR, "stream.log")
RESULT_PATH = os.path.join(CALL_DIR, "result.json")

os.environ["BISCUITS_INBOX"] = INBOX
os.environ["BISCUITS_OUTBOX"] = OUTBOX

# Make biscuits_tools.py importable.
sys.path.insert(0, SESSION_DIR)

# ---- Tee stdout/stderr to stream.log with O/E prefixes ----------------------
class _TeeWriter:
    def __init__(self, stream, log_fp, tag):
        self.stream = stream
        self.log_fp = log_fp
        self.tag = tag
        self.buf = ""
    def write(self, s):
        try:
            self.stream.write(s)
        except Exception:
            pass
        self.buf += s
        # Flush whole lines as we get them so the tailer sees output live.
        while "\n" in self.buf:
            line, self.buf = self.buf.split("\n", 1)
            try:
                self.log_fp.write(self.tag + " " + line + "\n")
                self.log_fp.flush()
            except Exception:
                pass
    def flush(self):
        try:
            self.stream.flush()
        except Exception:
            pass
        if self.buf:
            try:
                self.log_fp.write(self.tag + " " + self.buf + "\n")
                self.log_fp.flush()
            except Exception:
                pass
            self.buf = ""

stream_fp = open(STREAM_LOG, "a", buffering=1)
real_stdout = sys.stdout
real_stderr = sys.stderr
captured_stdout = io.StringIO()
captured_stderr = io.StringIO()
sys.stdout = _TeeWriter(captured_stdout, stream_fp, "O")
sys.stderr = _TeeWriter(captured_stderr, stream_fp, "E")

# ---- Hard timeout (belt + braces with the host runCommand cap) --------------
TIMED_OUT = False
def _on_timeout(signum, frame):
    global TIMED_OUT
    TIMED_OUT = True
    raise TimeoutError("python_act block exceeded 110s timeout")
try:
    signal.signal(signal.SIGALRM, _on_timeout)
    signal.alarm(110)
except Exception:
    pass  # signal may not be available on every platform

# ---- Load persisted globals -------------------------------------------------
user_globals = {"__name__": "__main__"}
restore_warning = ""
if os.path.exists(STATE_PATH):
    try:
        with open(STATE_PATH, "rb") as f:
            restored = pickle.load(f)
        user_globals.update(restored)
    except Exception as e:
        restore_warning = "[CodeAct] could not restore previous globals: %s" % e
        sys.stdout.write(restore_warning + "\n")

# ---- Make biscuits_tools available as named imports -------------------------
try:
    import biscuits_tools  # noqa: F401
    # Inject every public name from biscuits_tools into the user globals so
    # `files_list(...)` works without an explicit import.
    for k in dir(biscuits_tools):
        if k.startswith("_"):
            continue
        user_globals.setdefault(k, getattr(biscuits_tools, k))
except Exception as e:
    sys.stderr.write("[CodeAct] failed to import biscuits_tools: %s\n" % e)

# ---- Exec the user code -----------------------------------------------------
exit_code = 0
try:
    with open(USER_CODE_PATH, "r") as f:
        source = f.read()
    code_obj = compile(source, "<python_act>", "exec")
    exec(code_obj, user_globals)
except SystemExit as e:
    exit_code = int(e.code) if isinstance(e.code, int) else 1
except TimeoutError:
    exit_code = 124
    traceback.print_exc()
except Exception:
    exit_code = 1
    traceback.print_exc()
finally:
    try:
        signal.alarm(0)
    except Exception:
        pass
    sys.stdout.flush()
    sys.stderr.flush()

# ---- Pickle surviving globals ----------------------------------------------
dropped = []
to_persist = {}
for k, v in user_globals.items():
    if k.startswith("_"):
        continue
    if k in ("biscuits_tools", "CodeActToolError", "TOOLS_BY_NAME"):
        continue
    # Skip module objects and callables that came from biscuits_tools.
    if callable(v) and getattr(v, "__module__", "") == "biscuits_tools":
        continue
    if type(v).__name__ == "module":
        continue
    try:
        pickle.dumps(v)
    except Exception:
        dropped.append(k)
        continue
    to_persist[k] = v

try:
    with open(STATE_PATH, "wb") as f:
        pickle.dump(to_persist, f)
except Exception as e:
    sys.stderr.write("[CodeAct] failed to persist globals: %s\n" % e)

# ---- Emit result envelope --------------------------------------------------
result = {
    "stdout": captured_stdout.getvalue(),
    "stderr": captured_stderr.getvalue(),
    "exit": exit_code,
    "dropped": dropped,
    "timed_out": TIMED_OUT,
}
sys.stdout = real_stdout
sys.stderr = real_stderr
try:
    stream_fp.flush()
    stream_fp.close()
except Exception:
    pass
with open(RESULT_PATH, "w") as f:
    json.dump(result, f)
sys.exit(exit_code)
"""##
}

// MARK: - Free helpers

/// Build a Python string literal that survives any embedded quotes/backslashes.
private func pythonLiteral(_ s: String) -> String {
    let escaped = s
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
    return "\"\(escaped)\""
}

/// Escape a docstring body so it can sit inside a triple-quoted Python literal.
/// Backslashes must be escaped first (before quote escaping) so a trailing `\`
/// does not break the closing `"""` fence.
private func escapeDocstring(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
     .replacingOccurrences(of: "\"\"\"", with: "\\\"\\\"\\\"")
}
