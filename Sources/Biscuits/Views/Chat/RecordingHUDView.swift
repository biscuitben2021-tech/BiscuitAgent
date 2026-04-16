import SwiftUI

/// Floating HUD that pops onto the chat view whenever speech-to-text is doing
/// anything the user should know about — preparing the model, recording, or
/// transcribing. Designed to be very visible so the user never wonders whether
/// speech-to-text is active.
struct RecordingHUDView: View {
    @ObservedObject var speech: SpeechToTextService
    let onStop: () -> Void

    @State private var pulse: CGFloat = 1.0
    @State private var startedAt: Date = Date()
    @State private var now: Date = Date()
    @State private var lastKind: HUDKind? = nil

    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if let kind = activeKind {
                hud(kind: kind)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else {
                EmptyView()
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: activeKind)
        .onChange(of: activeKind) { newKind in
            // Reset the elapsed timer whenever the HUD transitions to a new
            // active state (e.g. loading → recording).
            if newKind != lastKind {
                startedAt = Date()
                lastKind = newKind
            }
        }
    }

    // MARK: - HUD body

    @ViewBuilder
    private func hud(kind: HUDKind) -> some View {
        HStack(spacing: 12) {
            indicator(for: kind)
                .frame(width: 36, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text(kind.subtitle(elapsed: elapsed, state: speech.state))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onStop) {
                ZStack {
                    Circle()
                        .fill(kind.stopButtonColor)
                        .frame(width: 26, height: 26)
                    Image(systemName: kind == .error ? "xmark" : "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(.plain)
            .disabled(!kind.stopButtonEnabled)
            .help(kind.stopHelp)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(kind.strokeColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .scaleEffect(pulse)
        .onAppear {
            startedAt = Date()
            lastKind = kind
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulse = 1.025
            }
        }
        .onReceive(timer) { date in
            now = date
        }
    }

    @ViewBuilder
    private func indicator(for kind: HUDKind) -> some View {
        switch kind {
        case .loading:
            LoadingDots()
        case .recording:
            WaveformBars(active: true)
        case .transcribing:
            GoldenCircleView(state: .transcribing, size: 22)
                .frame(width: 22, height: 22)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.red)
        }
    }

    // MARK: - State helpers

    private var elapsed: TimeInterval {
        max(0, now.timeIntervalSince(startedAt))
    }

    private var activeKind: HUDKind? {
        switch speech.state {
        case .loading: return .loading
        case .recording: return .recording
        case .transcribing: return .transcribing
        case .error: return .error
        default: return nil
        }
    }

    private enum HUDKind: Equatable {
        case loading
        case recording
        case transcribing
        case error

        var title: String {
            switch self {
            case .loading: return "Preparing speech model…"
            case .recording: return "Recording…"
            case .transcribing: return "Transcribing…"
            case .error: return "Speech unavailable"
            }
        }

        func subtitle(elapsed: TimeInterval, state: SpeechState) -> String {
            switch self {
            case .loading:
                if case .loading(let progress) = state, let progress {
                    let pct = Int((progress * 100).rounded())
                    return "Downloading Whisper model — \(pct)%"
                }
                return "First run only. Tap × to cancel."
            case .recording:
                let seconds = Int(elapsed)
                let m = seconds / 60
                let s = seconds % 60
                return String(format: "%d:%02d  •  Speaks 普通话 or English — tap stop to transcribe", m, s)
            case .transcribing:
                return "WhisperKit is converting your speech"
            case .error:
                if case .error(let msg) = state {
                    return msg
                }
                return "Unknown error"
            }
        }

        var stopButtonColor: Color {
            switch self {
            case .recording: return .red
            case .error: return .red.opacity(0.85)
            default: return .secondary.opacity(0.45)
            }
        }

        var strokeColor: Color {
            switch self {
            case .recording: return Color.red.opacity(0.35)
            case .error: return Color.red.opacity(0.45)
            default: return Color(hex: "#C89B3C").opacity(0.35)
            }
        }

        var stopButtonEnabled: Bool {
            switch self {
            case .recording, .loading, .error: return true
            case .transcribing: return false
            }
        }

        var stopHelp: String {
            switch self {
            case .recording: return "Stop recording"
            case .loading: return "Cancel model download"
            case .transcribing: return "Transcribing…"
            case .error: return "Dismiss"
            }
        }
    }
}

// MARK: - Waveform bars

private struct WaveformBars: View {
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let barCount = 5
                let barWidth = size.width / CGFloat(barCount * 2 - 1)
                let centerY = size.height / 2
                for i in 0..<barCount {
                    let phase = Double(i) * 0.6
                    let amplitude: CGFloat
                    if active {
                        amplitude = CGFloat((sin(t * 6.0 + phase) + 1.0) / 2.0) * 0.85 + 0.15
                    } else {
                        amplitude = 0.2
                    }
                    let h = size.height * amplitude
                    let x = CGFloat(i) * barWidth * 2
                    let rect = CGRect(x: x, y: centerY - h / 2, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                    context.fill(path, with: .color(Color.red.opacity(0.85)))
                }
            }
        }
    }
}

// MARK: - Loading dots

private struct LoadingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let dotCount = 3
                let dotRadius = min(size.width, size.height) * 0.14
                let spacing = (size.width - dotRadius * 2) / CGFloat(dotCount - 1)
                let centerY = size.height / 2
                let gold = Color(hex: "#C89B3C")
                for i in 0..<dotCount {
                    let phase = Double(i) * 0.45
                    let scale = 0.55 + 0.45 * CGFloat((sin(t * 4.0 + phase) + 1.0) / 2.0)
                    let r = dotRadius * scale
                    let cx = dotRadius + CGFloat(i) * spacing
                    let rect = CGRect(x: cx - r, y: centerY - r, width: r * 2, height: r * 2)
                    let path = Path(ellipseIn: rect)
                    context.fill(path, with: .color(gold.opacity(0.45 + 0.55 * Double(scale))))
                }
            }
        }
    }
}

// MARK: - Preview

#if DEBUG
struct RecordingHUDView_Previews: PreviewProvider {
    static var previews: some View {
        let svc = SpeechToTextService()
        return VStack(spacing: 24) {
            RecordingHUDView(speech: svc) {}
            Button("Toggle state") {
                // for visual debugging only
            }
        }
        .padding(40)
        .frame(width: 420, height: 200)
        .background(Color.gray.opacity(0.1))
    }
}
#endif
