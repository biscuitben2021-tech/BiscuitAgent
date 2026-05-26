import SwiftUI

/// Prominent floating voice-control panel that sits on the desktop so
/// users can clearly see and interact with STT features. Designed
/// to be impossible to miss — large buttons, clear labels, and animated
/// state indicators that match the golden UI language.
///
/// Layout (horizontal capsule, bottom-right of desktop):
///   [ Mic button | status label | lang badge ]
struct VoiceControlHUDView: View {
    @ObservedObject var chatVM: ChatViewModel
    @State private var pulse: CGFloat = 1.0
    @State private var now: Date = Date()

    // BUG FIX (MEDIUM): the previous implementation mounted a permanent
    // 1 Hz Timer.publish at the type level. That ticked continuously even
    // when the user wasn't recording (the `if isRecording` guard inside
    // `.onReceive` only suppressed the `now =` write, not the subscription
    // firing). The HUD is one of three concurrent timers on the desktop
    // (alongside AgentActivityPanel + AmbientGoldenWallpaperView), so the
    // idle-state cost adds up. Use `.task(id: isRecording)` below to
    // create the ticker only when actually recording.

    private var speechState: SpeechState { chatVM.speechState }

    private var isActive: Bool {
        speechState != .idle && speechState != .ready
    }

    var body: some View {
        Group {
            if isActive {
                HStack(spacing: 0) {
            // ── Mic / STT button ──────────────────────────────────
            micButton

            Divider()
                .frame(height: 28)
                .opacity(0.3)
                .padding(.horizontal, 4)

            // ── Status label ──────────────────────────────────────
            statusLabel
                .frame(minWidth: 100, alignment: .leading)

            // ── Language badge ────────────────────────────────────
            languageBadge
                .padding(.leading, 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(hudBackground)
        .overlay(hudBorder)
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        .scaleEffect(pulse)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulse = isRecording ? 1.02 : 1.0
            }
        }
        .onChange(of: isRecording) { recording in
            if recording { recordingStart = Date() }
            withAnimation(.easeInOut(duration: recording ? 1.2 : 0.3).repeatForever(autoreverses: true)) {
                pulse = recording ? 1.02 : 1.0
            }
        }
        // BUG FIX (MEDIUM): only run the per-second time ticker while the
        // user is actively recording. `.task(id:)` automatically tears the
        // sleep loop down when `isRecording` flips back to false or the
        // HUD is dismissed.
        .task(id: isRecording) {
            guard isRecording else { return }
            while !Task.isCancelled && isRecording {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                now = Date()
            }
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: - Mic Button

    @ViewBuilder
    private var micButton: some View {
        Button(action: { chatVM.toggleVoiceInput() }) {
            ZStack {
                // Background circle — changes color with state.
                Circle()
                    .fill(micBackgroundColor)
                    .frame(width: 44, height: 44)

                // Pulsing ring when recording.
                if isRecording {
                    Circle()
                        .stroke(Color.red.opacity(0.5), lineWidth: 2.5)
                        .frame(width: 52, height: 52)
                        .scaleEffect(pulse)
                }

                // Icon.
                Image(systemName: micIconName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.white)
            }
        }
        .buttonStyle(.plain)
        .disabled(speechState == .transcribing)
        .help(micHelpText)
    }

    // MARK: - Status Label

    @ViewBuilder
    private var statusLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(statusTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)

            Text(statusSubtitle)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .monospacedDigit()
        }
    }

    // MARK: - Language Badge

    @ViewBuilder
    private var languageBadge: some View {
        let lang = chatVM.speechService.language ?? "auto"
        let display = lang == "zh" ? "中文" : lang == "en" ? "EN" : "AUTO"

        Text(display)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundColor(DesignSystem.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(DesignSystem.accent.opacity(0.15))
            )
            .overlay(
                Capsule()
                    .stroke(DesignSystem.accent.opacity(0.3), lineWidth: 1)
            )
    }

    // MARK: - Background

    private var hudBackground: some View {
        Capsule()
            .fill(.ultraThinMaterial)
    }

    private var hudBorder: some View {
        Capsule()
            .stroke(borderColor, lineWidth: 1.5)
    }

    private var borderColor: Color {
        if isRecording {
            return Color.red.opacity(0.5)
        }
        if speechState == .transcribing {
            return DesignSystem.accent.opacity(0.5)
        }
        return DesignSystem.accent.opacity(0.2)
    }

    // MARK: - State Helpers

    private var isRecording: Bool { speechState == .recording }

    private var micIconName: String {
        switch speechState {
        case .recording:   return "stop.fill"
        case .transcribing: return "waveform"
        case .loading:     return "arrow.down.circle"
        case .error:       return "exclamationmark.triangle.fill"
        default:           return "mic.fill"
        }
    }

    private var micBackgroundColor: Color {
        switch speechState {
        case .recording:   return .red
        case .transcribing: return DesignSystem.accent
        case .loading:     return .secondary.opacity(0.6)
        case .error:       return .red.opacity(0.7)
        default:           return DesignSystem.accent.opacity(0.8)
        }
    }

    private var micHelpText: String {
        switch speechState {
        case .recording:   return "Stop recording & transcribe"
        case .transcribing: return "Transcribing your speech..."
        case .loading:     return "Loading speech model..."
        case .error:       return "Speech error — tap to retry"
        default:           return "Start voice input (English or 中文)"
        }
    }

    private var statusTitle: String {
        switch speechState {
        case .recording:
            let seconds = Int(now.timeIntervalSince(recordingStart))
            let m = seconds / 60
            let s = seconds % 60
            return String(format: "Recording  %d:%02d", m, s)
        case .transcribing: return "Transcribing..."
        case .loading(let p):
            if let p { return "Loading model \(Int(p * 100))%" }
            return "Preparing model..."
        case .error: return "Speech error"
        case .idle: return "Voice Input"
        case .ready: return "Voice Input"
        }
    }

    private var statusSubtitle: String {
        switch speechState {
        case .recording:   return "Tap mic to stop & transcribe"
        case .transcribing: return "WhisperKit processing..."
        case .loading:     return "First run only"
        case .error(let msg): return msg
        case .idle, .ready: return "Tap mic to speak  •  EN / 中文"
        }
    }

    /// Approximate recording start. Reset each time we enter `.recording`.
    @State private var recordingStart: Date = Date()
}
