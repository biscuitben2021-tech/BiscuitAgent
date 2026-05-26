import SwiftUI

/// A Warp-style command block that groups a command with its output.
/// Header shows the command text, timestamp, duration, and exit code badge.
/// The output body is collapsible when it exceeds a threshold.
struct TerminalCommandBlock: View {
    let block: CommandBlockData
    let fontSize: CGFloat
    let onRerun: ((String) -> Void)?
    let onCopy: ((String) -> Void)?

    /// Lines above which the output body auto-collapses.
    private let collapseThreshold = 20
    // BUG FIX: cap rendered output size to avoid TextKit stall on huge
    // command outputs (anti-pattern #5). The full output is preserved
    // in `block.output` so Copy still yields the complete text.
    private let renderedOutputCap = 32_768

    @State private var isExpanded: Bool = true
    @State private var isHovered: Bool = false

    // BUG FIX: cached DateFormatter — `Text(timeString(...))` reruns
    // on every parent diff; allocating a formatter each time is wasteful.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(block: CommandBlockData,
         fontSize: CGFloat = 12,
         onRerun: ((String) -> Void)? = nil,
         onCopy: ((String) -> Void)? = nil) {
        self.block = block
        self.fontSize = fontSize
        self.onRerun = onRerun
        self.onCopy = onCopy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            commandHeader
            if isExpanded {
                outputBody
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.white.opacity(0.04) : Color.clear)
        )
        .onHover { isHovered = $0 }
        .onAppear {
            // Auto-collapse long outputs
            if outputLineCount > collapseThreshold {
                isExpanded = false
            }
        }
    }

    // MARK: - Command Header

    private var commandHeader: some View {
        HStack(spacing: 8) {
            // Exit code badge
            exitCodeBadge

            // Command text
            Text(block.command)
                .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                .foregroundColor(.green)
                .lineLimit(1)

            Spacer()

            // Duration
            if let duration = block.duration {
                Text(formatDuration(duration))
                    .font(.system(size: fontSize - 2, design: .monospaced))
                    .foregroundColor(.gray.opacity(0.6))
            }

            // Timestamp
            Text(timeString(block.timestamp))
                .font(.system(size: fontSize - 2, design: .monospaced))
                .foregroundColor(.gray.opacity(0.5))

            // Action buttons (visible on hover)
            if isHovered {
                actionButtons
            }

            // Collapse toggle for long output
            if outputLineCount > collapseThreshold {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - Exit Code Badge

    private var exitCodeBadge: some View {
        Group {
            if let exitCode = block.exitCode {
                if exitCode == 0 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: fontSize - 1))
                        .foregroundColor(.green.opacity(0.8))
                } else {
                    HStack(spacing: 2) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: fontSize - 1))
                        Text("\(exitCode)")
                            .font(.system(size: fontSize - 2, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(.red.opacity(0.8))
                }
            } else {
                // Still running
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 14, height: 14)
            }
        }
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        HStack(spacing: 4) {
            Button {
                let text = block.output.isEmpty ? block.command : block.output
                onCopy?(text)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 9))
                    .foregroundColor(.gray)
            }
            .buttonStyle(.plain)
            .help("Copy output")

            if let rerun = onRerun {
                Button {
                    rerun(block.command)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9))
                        .foregroundColor(.gray)
                }
                .buttonStyle(.plain)
                .help("Re-run command")
            }
        }
    }

    // MARK: - Output Body

    private var outputBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !block.output.isEmpty {
                // BUG FIX: parse the capped string, not the raw output.
                // Otherwise a 1 MB output would still be ANSI-parsed and
                // attributed before being shown — that's the stall.
                let rendered = renderedOutput
                let segments = ANSIParser.parse(rendered.text)
                ANSIParser.renderText(segments, defaultColor: outputColor)
                    .font(.system(size: fontSize, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                if rendered.truncated {
                    Text("[Truncated — use Copy for full output]")
                        .font(.system(size: fontSize - 2, design: .monospaced))
                        .foregroundColor(.gray.opacity(0.6))
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)
                }
            }
        }
    }

    /// BUG FIX: returns the visible substring plus a truncation flag, so the
    /// caller can render a "[Truncated]" footer when we've clipped output.
    private var renderedOutput: (text: String, truncated: Bool) {
        let s = block.output
        if s.count <= renderedOutputCap { return (s, false) }
        return (String(s.prefix(renderedOutputCap)), true)
    }

    // MARK: - Helpers

    private var outputColor: Color {
        if let exitCode = block.exitCode, exitCode != 0 {
            return .red.opacity(0.8)
        }
        return .white.opacity(0.85)
    }

    private var outputLineCount: Int {
        // BUG FIX (the project guardrails anti-pattern #5 family): `components(separatedBy:)`
        // allocates a full array of substrings just to read the count.
        // On megabyte-sized outputs the parent view's body invokes this
        // multiple times per redraw (the `if outputLineCount > ...` chevron
        // gate plus the onAppear branch), each walking the entire string.
        // Use `reduce` with a single newline-counting pass that does not
        // materialise the substrings.
        var count = 1
        for ch in block.output.unicodeScalars where ch == "\n" {
            count &+= 1
        }
        return count
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        if duration < 1 {
            return String(format: "%.0fms", duration * 1000)
        } else if duration < 60 {
            return String(format: "%.1fs", duration)
        } else {
            let mins = Int(duration) / 60
            let secs = Int(duration) % 60
            return "\(mins)m \(secs)s"
        }
    }

    private func timeString(_ date: Date) -> String {
        // BUG FIX: shared formatter — see comment on `Self.timeFormatter`.
        return Self.timeFormatter.string(from: date)
    }
}

// MARK: - Command Block Data Model

/// Data for a single command block — the command, its output, exit code, etc.
struct CommandBlockData: Identifiable, Equatable {
    let id: UUID
    let command: String
    let output: String
    let exitCode: Int?
    let timestamp: Date
    let duration: TimeInterval?
    let source: CommandSource

    /// Who initiated this command.
    enum CommandSource: Equatable {
        case user
        case agent
        case system
    }

    init(id: UUID = UUID(),
         command: String,
         output: String = "",
         exitCode: Int? = nil,
         timestamp: Date = Date(),
         duration: TimeInterval? = nil,
         source: CommandSource = .user) {
        self.id = id
        self.command = command
        self.output = output
        self.exitCode = exitCode
        self.timestamp = timestamp
        self.duration = duration
        self.source = source
    }
}
