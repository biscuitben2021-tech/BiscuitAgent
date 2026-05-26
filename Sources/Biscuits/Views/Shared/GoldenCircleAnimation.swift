import SwiftUI

// MARK: - Agent Animation State

enum AgentAnimationState: String, CaseIterable, Identifiable {
    case idle, thinking, writing, searching, found, reading, working, done, error, waitingApproval
    case recording, transcribing  // visual-only — used by RecordingHUDView, no VMAgentStatus mapping

    var id: String { rawValue }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .thinking: return "Thinking"
        case .writing: return "Writing"
        case .searching: return "Searching"
        case .found: return "Found"
        case .reading: return "Reading"
        case .working: return "Working"
        case .done: return "Done"
        case .error: return "Error"
        case .waitingApproval: return "Waiting"
        case .recording: return "Recording"
        case .transcribing: return "Transcribing"
        }
    }

    static func from(_ status: VMAgentStatus) -> AgentAnimationState {
        switch status {
        case .idle: return .idle
        case .thinking: return .thinking
        case .writing: return .writing
        case .searching: return .searching
        case .reading: return .reading
        case .working: return .working
        case .done: return .done
        case .error: return .error
        case .waitingApproval: return .waitingApproval
        }
    }
}

// MARK: - Golden Circle View

struct GoldenCircleView: View {
    let state: AgentAnimationState
    var size: CGFloat = 32
    /// BUG FIX: when true (or Reduce Motion is on), render a single static frame
    /// instead of mounting a 60Hz TimelineView+Canvas. Anti-pattern #3: per-row
    /// 60FPS draw loops saturate the main thread when many instances mount at once.
    var paused: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // BUG FIX: gate the TimelineView behind isActive (paused + Reduce Motion).
        // When inactive, render a single static Canvas frame at t=0 — no animation
        // pipeline mounted, no per-frame redraw.
        if paused || reduceMotion {
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let radius = min(canvasSize.width, canvasSize.height) / 2 * 0.85
                drawState(context: &context, center: center, radius: radius, time: 0, size: canvasSize)
            }
            .frame(width: size, height: size)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                Canvas { context, canvasSize in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                    let radius = min(canvasSize.width, canvasSize.height) / 2 * 0.85

                    drawState(context: &context, center: center, radius: radius, time: t, size: canvasSize)
                }
            }
            .frame(width: size, height: size)
        }
    }

    // MARK: - State Dispatcher

    private func drawState(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double, size: CGSize) {
        switch state {
        case .idle:
            drawIdle(context: &context, center: center, radius: radius, time: time)
        case .thinking:
            drawThinking(context: &context, center: center, radius: radius, time: time)
        case .writing:
            drawWriting(context: &context, center: center, radius: radius, time: time)
        case .searching:
            drawSearching(context: &context, center: center, radius: radius, time: time)
        case .found:
            drawFound(context: &context, center: center, radius: radius, time: time)
        case .reading:
            drawReading(context: &context, center: center, radius: radius, time: time)
        case .working:
            drawWorking(context: &context, center: center, radius: radius, time: time)
        case .done:
            drawDone(context: &context, center: center, radius: radius, time: time)
        case .error:
            drawError(context: &context, center: center, radius: radius, time: time)
        case .waitingApproval:
            drawWaitingApproval(context: &context, center: center, radius: radius, time: time)
        case .recording:
            drawRecording(context: &context, center: center, radius: radius, time: time)
        case .transcribing:
            drawTranscribing(context: &context, center: center, radius: radius, time: time)
        }
    }

    // MARK: - Idle (Breathing)

    private func drawIdle(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let breathe = 1.0 + 0.06 * sin(time * 2.0)
        let r = radius * breathe
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        let path = Path(ellipseIn: rect)
        context.fill(path, with: .color(goldenColor))

        let glowOpacity = 0.15 + 0.1 * sin(time * 2.0)
        let glowRect = rect.insetBy(dx: -radius * 0.2, dy: -radius * 0.2)
        let glowPath = Path(ellipseIn: glowRect)
        context.fill(glowPath, with: .color(goldenColor.opacity(glowOpacity)))
    }

    // MARK: - Thinking (Squish / Wobble)

    private func drawThinking(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let squishX = 1.0 + 0.12 * sin(time * 4.0)
        let squishY = 1.0 - 0.12 * sin(time * 4.0)
        let wobble = radius * 0.04 * sin(time * 6.0)

        let rx = radius * squishX
        let ry = radius * squishY
        let cx = center.x + wobble
        let rect = CGRect(x: cx - rx, y: center.y - ry, width: rx * 2, height: ry * 2)
        let path = Path(ellipseIn: rect)
        context.fill(path, with: .color(goldenColor))

        // Three small orbiting dots
        for i in 0..<3 {
            let angle = time * 3.0 + Double(i) * (2.0 * .pi / 3.0)
            let orbitR = radius * 1.3
            let dotX = center.x + cos(angle) * orbitR
            let dotY = center.y + sin(angle) * orbitR
            let dotSize = radius * 0.15
            let dotRect = CGRect(x: dotX - dotSize / 2, y: dotY - dotSize / 2, width: dotSize, height: dotSize)
            context.fill(Path(ellipseIn: dotRect), with: .color(goldenColor.opacity(0.5)))
        }
    }

    // MARK: - Writing (Notepad with scribbling lines)

    private func drawWriting(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        // Notepad shape (rounded rect)
        let padW = radius * 1.5
        let padH = radius * 1.8
        let padRect = CGRect(x: center.x - padW / 2, y: center.y - padH / 2, width: padW, height: padH)
        let padPath = Path(roundedRect: padRect, cornerRadius: radius * 0.2)
        context.fill(padPath, with: .color(goldenColor))

        // Scribbling lines
        let lineCount = 4
        let lineStartY = padRect.minY + padH * 0.2
        let lineSpacing = padH * 0.15
        let lineInset = padW * 0.15

        for i in 0..<lineCount {
            let y = lineStartY + Double(i) * lineSpacing
            let progress = fmod(time * 2.0 + Double(i) * 0.3, 2.0)
            let lineWidth = min(progress, 1.0) * (padW - lineInset * 2)

            if lineWidth > 0 {
                var linePath = Path()
                let startX = padRect.minX + lineInset
                linePath.move(to: CGPoint(x: startX, y: y))
                // Slight wave
                let segments = 8
                for s in 0...segments {
                    let frac = Double(s) / Double(segments)
                    let lx = startX + frac * lineWidth
                    let ly = y + sin(frac * .pi * 3 + time * 5) * radius * 0.04
                    linePath.addLine(to: CGPoint(x: lx, y: ly))
                }
                context.stroke(linePath, with: .color(darkGoldenColor), lineWidth: max(1, radius * 0.06))
            }
        }

        // Pencil nib indicator
        let nibPhase = fmod(time * 2.0, 2.0)
        let currentLine = Int(nibPhase * Double(lineCount)) % lineCount
        let nibY = lineStartY + Double(currentLine) * lineSpacing
        let nibProgress = fmod(nibPhase * Double(lineCount), 1.0)
        let nibX = padRect.minX + lineInset + nibProgress * (padW - lineInset * 2)
        let nibSize = radius * 0.12
        let nibRect = CGRect(x: nibX - nibSize / 2, y: nibY - nibSize / 2, width: nibSize, height: nibSize)
        context.fill(Path(ellipseIn: nibRect), with: .color(darkGoldenColor))
    }

    // MARK: - Searching (Question mark darting around)

    private func drawSearching(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        // Base circle
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect), with: .color(goldenColor))

        // Question mark darting around
        let dartX = center.x + cos(time * 5.0) * radius * 0.2
        let dartY = center.y + sin(time * 3.5) * radius * 0.2

        let fontSize = radius * 0.9
        var textContext = context
        textContext.translateBy(x: dartX, y: dartY)
        let text = Text("?").font(.system(size: fontSize, weight: .bold, design: .rounded)).foregroundColor(darkGoldenColor)
        textContext.draw(text, at: .zero)

        // Scanning arc
        let arcStart = Angle(radians: time * 3.0)
        let arcEnd = Angle(radians: time * 3.0 + .pi * 0.6)
        var arcPath = Path()
        arcPath.addArc(center: center, radius: radius * 1.15, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
        context.stroke(arcPath, with: .color(goldenColor.opacity(0.5)), lineWidth: max(1, radius * 0.08))
    }

    // MARK: - Found (Exclamation with sparkle burst)

    private func drawFound(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let pulse = 1.0 + 0.1 * sin(time * 6.0)
        let r = radius * pulse
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(goldenColor))

        // Exclamation mark
        let fontSize = radius * 1.0
        let text = Text("!").font(.system(size: fontSize, weight: .heavy, design: .rounded)).foregroundColor(darkGoldenColor)
        context.draw(text, at: center)

        // Sparkle burst
        let sparkleCount = 6
        for i in 0..<sparkleCount {
            let angle = Double(i) * (2.0 * .pi / Double(sparkleCount)) + time * 2.0
            let burstPhase = fmod(time * 2.0, 1.5)
            let dist = radius * (1.2 + burstPhase * 0.5)
            let opacity = max(0, 1.0 - burstPhase / 1.5)
            let sx = center.x + cos(angle) * dist
            let sy = center.y + sin(angle) * dist
            let sparkSize = radius * 0.12 * opacity
            let sparkRect = CGRect(x: sx - sparkSize / 2, y: sy - sparkSize / 2, width: sparkSize, height: sparkSize)
            context.fill(Path(ellipseIn: sparkRect), with: .color(goldenColor.opacity(opacity * 0.8)))
        }
    }

    // MARK: - Reading (Eye shape with scanning pupil)

    private func drawReading(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        // Eye shape (two arcs)
        let eyeW = radius * 1.8
        let eyeH = radius * 1.0
        var eyePath = Path()
        eyePath.move(to: CGPoint(x: center.x - eyeW / 2, y: center.y))
        eyePath.addQuadCurve(
            to: CGPoint(x: center.x + eyeW / 2, y: center.y),
            control: CGPoint(x: center.x, y: center.y - eyeH)
        )
        eyePath.addQuadCurve(
            to: CGPoint(x: center.x - eyeW / 2, y: center.y),
            control: CGPoint(x: center.x, y: center.y + eyeH)
        )
        context.fill(eyePath, with: .color(goldenColor))

        // Pupil scanning left-right
        let pupilX = center.x + sin(time * 3.0) * radius * 0.35
        let pupilSize = radius * 0.4
        let pupilRect = CGRect(x: pupilX - pupilSize / 2, y: center.y - pupilSize / 2, width: pupilSize, height: pupilSize)
        context.fill(Path(ellipseIn: pupilRect), with: .color(darkGoldenColor))

        // Inner highlight
        let hlSize = pupilSize * 0.3
        let hlRect = CGRect(x: pupilX - pupilSize * 0.15, y: center.y - pupilSize * 0.25, width: hlSize, height: hlSize)
        context.fill(Path(ellipseIn: hlRect), with: .color(.white.opacity(0.6)))
    }

    // MARK: - Working (Chaotic bouncing)

    private func drawWorking(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        // Multiple bouncing sub-circles
        let count = 5
        for i in 0..<count {
            let phase = Double(i) * 1.3
            let bx = center.x + cos(time * 4.0 + phase) * radius * 0.5
            let by = center.y + sin(time * 5.0 + phase * 1.2) * radius * 0.5
            let subR = radius * (0.3 + 0.15 * sin(time * 3 + phase))
            let opacity = 0.5 + 0.3 * sin(time * 2 + phase)
            let subRect = CGRect(x: bx - subR, y: by - subR, width: subR * 2, height: subR * 2)
            context.fill(Path(ellipseIn: subRect), with: .color(goldenColor.opacity(opacity)))
        }

        // Central core
        let coreR = radius * 0.35
        let coreRect = CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
        context.fill(Path(ellipseIn: coreRect), with: .color(goldenColor))
    }

    // MARK: - Done (Checkmark with spin and sparkles)

    private func drawDone(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let spinAngle = min(time.truncatingRemainder(dividingBy: 3.0) * 4.0, 2.0 * .pi)
        let scale = 1.0 + 0.08 * sin(time * 3.0)
        let r = radius * scale

        // Circle with spin entrance
        var circContext = context
        circContext.translateBy(x: center.x, y: center.y)
        circContext.rotate(by: .radians(spinAngle))
        circContext.translateBy(x: -center.x, y: -center.y)
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        circContext.fill(Path(ellipseIn: rect), with: .color(goldenColor))

        // Checkmark
        let checkSize = radius * 0.55
        var checkPath = Path()
        checkPath.move(to: CGPoint(x: center.x - checkSize * 0.5, y: center.y))
        checkPath.addLine(to: CGPoint(x: center.x - checkSize * 0.1, y: center.y + checkSize * 0.4))
        checkPath.addLine(to: CGPoint(x: center.x + checkSize * 0.5, y: center.y - checkSize * 0.35))
        context.stroke(checkPath, with: .color(darkGoldenColor), style: StrokeStyle(lineWidth: max(1.5, radius * 0.12), lineCap: .round, lineJoin: .round))

        // Sparkles
        let sparkleCount = 8
        for i in 0..<sparkleCount {
            let angle = Double(i) * (2.0 * .pi / Double(sparkleCount))
            let dist = radius * (1.3 + 0.2 * sin(time * 4.0 + Double(i)))
            let opacity = 0.3 + 0.4 * sin(time * 3.0 + Double(i) * 0.8)
            let sx = center.x + cos(angle) * dist
            let sy = center.y + sin(angle) * dist
            let sSize = radius * 0.08
            let sRect = CGRect(x: sx - sSize / 2, y: sy - sSize / 2, width: sSize, height: sSize)
            context.fill(Path(ellipseIn: sRect), with: .color(goldenColor.opacity(max(0, opacity))))
        }
    }

    // MARK: - Error (Shake)

    private func drawError(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let shake = sin(time * 20.0) * radius * 0.15 * max(0, 1.0 - fmod(time, 2.0))
        let cx = center.x + shake

        let rect = CGRect(x: cx - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect), with: .color(Color(hex: "#CC4444")))

        // X mark
        let xSize = radius * 0.4
        var xPath = Path()
        xPath.move(to: CGPoint(x: cx - xSize, y: center.y - xSize))
        xPath.addLine(to: CGPoint(x: cx + xSize, y: center.y + xSize))
        xPath.move(to: CGPoint(x: cx + xSize, y: center.y - xSize))
        xPath.addLine(to: CGPoint(x: cx - xSize, y: center.y + xSize))
        context.stroke(xPath, with: .color(.white), style: StrokeStyle(lineWidth: max(1.5, radius * 0.1), lineCap: .round))
    }

    // MARK: - Waiting Approval (Pulsing)

    private func drawWaitingApproval(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let pulse = 0.7 + 0.3 * sin(time * 2.5)
        let r = radius * pulse

        // Outer ring
        let outerRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        var ringPath = Path()
        ringPath.addEllipse(in: outerRect)
        context.stroke(ringPath, with: .color(goldenColor.opacity(0.4)), lineWidth: max(1, radius * 0.06))

        // Inner pulsing circle
        let innerRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: innerRect), with: .color(goldenColor.opacity(0.8)))

        // Pause bars
        let barW = radius * 0.12
        let barH = radius * 0.5
        let gap = radius * 0.15
        let leftBar = CGRect(x: center.x - gap - barW, y: center.y - barH / 2, width: barW, height: barH)
        let rightBar = CGRect(x: center.x + gap, y: center.y - barH / 2, width: barW, height: barH)
        context.fill(Path(roundedRect: leftBar, cornerRadius: barW / 2), with: .color(darkGoldenColor))
        context.fill(Path(roundedRect: rightBar, cornerRadius: barW / 2), with: .color(darkGoldenColor))
    }

    // MARK: - Recording (Pulsing red dot with concentric ripples)

    private func drawRecording(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        let red = Color(hex: "#E04848")
        let darkRed = Color(hex: "#8B1A1A")

        // Concentric ripples expanding outward
        let rippleCount = 3
        for i in 0..<rippleCount {
            let phase = fmod(time * 1.4 + Double(i) * 0.45, 1.35)
            let progress = phase / 1.35
            let rippleR = radius * (0.6 + progress * 1.1)
            let opacity = max(0, 1.0 - progress) * 0.55
            let rippleRect = CGRect(x: center.x - rippleR, y: center.y - rippleR, width: rippleR * 2, height: rippleR * 2)
            var ringPath = Path()
            ringPath.addEllipse(in: rippleRect)
            context.stroke(ringPath, with: .color(red.opacity(opacity)), lineWidth: max(1, radius * 0.08))
        }

        // Central pulsing red dot
        let pulse = 0.85 + 0.15 * sin(time * 5.0)
        let r = radius * 0.55 * pulse
        let dotRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: dotRect), with: .color(red))

        // Inner highlight
        let hlR = r * 0.55
        let hlRect = CGRect(x: center.x - hlR * 0.3, y: center.y - hlR * 0.6, width: hlR, height: hlR)
        context.fill(Path(ellipseIn: hlRect), with: .color(darkRed.opacity(0.5)))
    }

    // MARK: - Transcribing (Golden swirling dots)

    private func drawTranscribing(context: inout GraphicsContext, center: CGPoint, radius: CGFloat, time: Double) {
        // Base soft circle
        let baseRect = CGRect(x: center.x - radius * 0.85, y: center.y - radius * 0.85, width: radius * 1.7, height: radius * 1.7)
        context.fill(Path(ellipseIn: baseRect), with: .color(goldenColor.opacity(0.18)))

        // Three orbiting dots forming a swirl
        let dotCount = 3
        for i in 0..<dotCount {
            let angle = time * 4.5 + Double(i) * (2.0 * .pi / Double(dotCount))
            let orbitR = radius * (0.55 + 0.1 * sin(time * 2.0 + Double(i)))
            let dx = center.x + cos(angle) * orbitR
            let dy = center.y + sin(angle) * orbitR
            let dotR = radius * 0.18
            let dotRect = CGRect(x: dx - dotR, y: dy - dotR, width: dotR * 2, height: dotR * 2)
            context.fill(Path(ellipseIn: dotRect), with: .color(goldenColor))
        }

        // Trailing arc
        let arcStart = Angle(radians: time * 4.5)
        let arcEnd = Angle(radians: time * 4.5 + .pi * 1.2)
        var arcPath = Path()
        arcPath.addArc(center: center, radius: radius * 0.85, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
        context.stroke(arcPath, with: .color(darkGoldenColor.opacity(0.5)), lineWidth: max(1, radius * 0.06))
    }

    // MARK: - Colors

    private var goldenColor: Color { DesignSystem.accent }
    private var darkGoldenColor: Color { DesignSystem.accentHover }
}

// MARK: - Preview

struct GoldenCirclePreview: View {
    @State private var selectedState: AgentAnimationState = .idle

    var body: some View {
        VStack(spacing: 24) {
            Text("Golden Circle Animation States")
                .font(.headline)

            GoldenCircleView(state: selectedState, size: 120)
                .frame(width: 160, height: 160)
                .background(Color.black.opacity(0.05))
                .cornerRadius(12)

            Text(selectedState.label)
                .font(.title3.bold())

            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                ForEach(AgentAnimationState.allCases) { animState in
                    VStack(spacing: 6) {
                        // BUG FIX: only the currently selected (focused) thumbnail
                        // animates. Others render a static frame to avoid mounting
                        // 12 simultaneous 60Hz TimelineView+Canvas instances
                        // (anti-pattern #3).
                        GoldenCircleView(state: animState, size: 40, paused: selectedState != animState)
                            .frame(width: 50, height: 50)

                        Text(animState.label)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                    .background(selectedState == animState ? Color.accentColor.opacity(0.1) : Color.clear)
                    .cornerRadius(8)
                    .onTapGesture { selectedState = animState }
                }
            }
            .padding(.horizontal)
        }
        .padding()
        .frame(width: 500, height: 440)
    }
}

#if DEBUG
struct GoldenCirclePreview_Previews: PreviewProvider {
    static var previews: some View {
        GoldenCirclePreview()
    }
}
#endif
