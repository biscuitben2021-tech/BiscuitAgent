// AgentOSCoachTour.swift — Dismissible first-run coachmarks overlaid on
// the empty chat state so a new user learns the surface without a manual.
// Location: Sources/Biscuits/v2/
//
// Presentation:
//   - Runs ONCE per install (UserDefaults key).
//   - Fires only when the chat is empty AND no conversations exist yet
//     (so returning users who have old data never see it).
//   - Six coachmarks, one at a time, each pointing at a real UI element:
//       1. Golden circle (agent identity / status indicator)
//       2. Status pill (AgentOS / shadow / branches at a glance)
//       3. Starter prompts (concrete things to try right now)
//       4. Input bar + "/ for commands" hint
//       5. Menu bar icon (brings app forward / reveals folder)
//       6. "You're in AgentOS — every file lives inside the folder you picked"
//   - Each coachmark has Skip (ends tour) and Next (advances). Dismissing
//     any way sets the flag so the user never sees it again.

import SwiftUI

struct AgentOSCoachStep: Identifiable, Equatable {
    let id: Int
    let icon: String
    let title: String
    let body: String
    /// Relative anchor (0–1 in window space). Coachmarks float near the
    /// described element but aren't literally tethered to the widget's
    /// frame — a soft visual pointer is enough and keeps layout simple.
    let anchor: UnitPoint
}

enum AgentOSCoachCatalog {
    static let steps: [AgentOSCoachStep] = [
        .init(
            id: 1,
            icon: "circle.circle.fill",
            title: "Meet your agent",
            body: "The golden circle is your agent. It pulses when it's thinking and glows when it's running a tool.",
            anchor: UnitPoint(x: 0.5, y: 0.35)
        ),
        .init(
            id: 2,
            icon: "cpu",
            title: "AgentOS status, always visible",
            body: "The pill at the top shows whether AgentOS is ready, if shadow-mode is on, and how many pending file branches you have. Click it for shortcuts.",
            anchor: UnitPoint(x: 0.5, y: 0.05)
        ),
        .init(
            id: 3,
            icon: "square.grid.2x2",
            title: "Try one of these",
            body: "These starter cards run real tasks that touch the sandbox — a note, a shell command, a Python file. Click any to see the agent work.",
            anchor: UnitPoint(x: 0.5, y: 0.55)
        ),
        .init(
            id: 4,
            icon: "command",
            title: "Type / for commands",
            body: "The input bar knows slash commands. Type `/` to see every pre-built action — install Claude Code, plan a task, clean up, review branches.",
            anchor: UnitPoint(x: 0.5, y: 0.92)
        ),
        .init(
            id: 5,
            icon: "menubar.arrow.up.rectangle",
            title: "We're in your menu bar too",
            body: "The cpu chip icon at the top-right gives you Reveal AgentOS folder and Quit without leaving whatever you're doing.",
            anchor: UnitPoint(x: 0.95, y: 0.02)
        ),
        .init(
            id: 6,
            icon: "folder.fill.badge.gearshape",
            title: "One folder, everything",
            body: "Every file the agent touches lives in the AgentOS folder you picked. Delete that folder to wipe the slate clean — no leftovers anywhere else.",
            anchor: UnitPoint(x: 0.5, y: 0.5)
        )
    ]
}

@MainActor
final class AgentOSCoachTourController: ObservableObject {
    static let completedDefaultsKey = "AgentOSCoachTourCompleted"

    @Published var isActive: Bool = false
    @Published var stepIndex: Int = 0

    var isCompleted: Bool {
        UserDefaults.standard.bool(forKey: Self.completedDefaultsKey)
    }

    /// Trigger the tour if conditions are right. Call from the empty
    /// chat state's onAppear. Idempotent — becomes a no-op after the
    /// tour has been shown once on this install.
    func triggerIfEligible(conversationCount: Int) {
        guard !isCompleted, conversationCount == 0, AgentOSPaths.isConfigured else { return }
        // Small delay so the empty state has finished animating in before
        // we overlay on top of it. Prevents a jarring pop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard !self.isCompleted else { return }
            self.stepIndex = 0
            self.isActive = true
        }
    }

    func advance() {
        if stepIndex + 1 < AgentOSCoachCatalog.steps.count {
            stepIndex += 1
        } else {
            complete()
        }
    }

    func skip() { complete() }

    private func complete() {
        UserDefaults.standard.set(true, forKey: Self.completedDefaultsKey)
        isActive = false
    }

    /// Developer escape hatch — reset so the next launch replays the tour.
    /// Wired to the health view's "Replay first-run tour" row.
    func reset() {
        UserDefaults.standard.removeObject(forKey: Self.completedDefaultsKey)
        isActive = false
        stepIndex = 0
    }
}

@MainActor
struct AgentOSCoachOverlay: View {
    @ObservedObject var controller: AgentOSCoachTourController

    var body: some View {
        if controller.isActive,
           let step = AgentOSCoachCatalog.steps[safe: controller.stepIndex] {
            ZStack {
                // Dim the background so the coachmark stands out. A spring
                // is intentionally subtle — we don't want the user to feel
                // like the app has frozen.
                Color.black.opacity(0.38)
                    .ignoresSafeArea()
                    .onTapGesture { /* swallow — prevents stray clicks */ }

                GeometryReader { geo in
                    let anchor = step.anchor
                    card(for: step)
                        .position(
                            x: max(200, min(geo.size.width - 200, geo.size.width * anchor.x)),
                            y: max(120, min(geo.size.height - 120, geo.size.height * anchor.y))
                        )
                }
            }
            .transition(.opacity)
            .zIndex(3000)
        }
    }

    private func card(for step: AgentOSCoachStep) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: step.icon)
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                Text("Step \(step.id) of \(AgentOSCoachCatalog.steps.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(step.title)
                .font(.title3.bold())
            Text(step.body)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Skip tour") {
                    withAnimation(.easeInOut(duration: 0.2)) { controller.skip() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button(step.id == AgentOSCoachCatalog.steps.count ? "Done" : "Next") {
                    withAnimation(.easeInOut(duration: 0.2)) { controller.advance() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 20, y: 8)
    }
}
