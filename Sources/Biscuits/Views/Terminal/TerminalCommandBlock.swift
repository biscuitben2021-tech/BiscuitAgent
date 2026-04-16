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

    @State private var isExpanded: Bool = true
    @State private var isHovered: Bool = false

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
                let segments = ANSIParser.parse(block.output)
                ANSIParser.renderText(segments, defaultColor: outputColor)
                    .font(.system(size: fontSize, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Helpers

    private var outputColor: Color {
        if let exitCode = block.exitCode, exitCode != 0 {
            return .red.opacity(0.8)
        }
        return .white.opacity(0.85)
    }

    private var outputLineCount: Int {
        block.output.components(separatedBy: "\n").count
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
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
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
