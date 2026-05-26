// AgentOSWelcomeCard.swift — First-run welcome card shown in an empty chat.
// Location: Sources/Biscuits/v2/
//
// Biscuits is very powerful but discovery is near-zero. Users land on a
// blank chat and have no idea what the agent can do. This card surfaces
// four representative starter prompts, grouped by capability, so the
// user can click one and see the agent in action.
//
// Rendered only when:
//   - the current conversation has zero messages, AND
//   - the user hasn't dismissed the card in this session
// (persistence of dismissal across launches is intentionally skipped so
// new users reliably see it on first open.)

import SwiftUI

@MainActor
struct AgentOSWelcomeCard: View {
    let onPromptSelected: (String) -> Void
    @State private var isDismissed: Bool = false

    private struct StarterPrompt: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let icon: String
        let prompt: String
    }

    private let prompts: [StarterPrompt] = [
        .init(
            title: "Summarize a file",
            subtitle: "Read any file in your workspace and summarize it",
            icon: "doc.text.magnifyingglass",
            prompt: "Summarize the file at /home/notes.md. If it doesn't exist yet, create it with three bullet points about AI agents and then summarize it."
        ),
        .init(
            title: "Run a shell command",
            subtitle: "Execute commands safely inside the AgentOS sandbox",
            icon: "terminal",
            prompt: "List the files in my AgentOS home directory and tell me what's there."
        ),
        .init(
            title: "Write code",
            subtitle: "Create, edit, and test files in the IDE",
            icon: "chevron.left.forwardslash.chevron.right",
            prompt: "Create a Python file at /code/hello.py that prints \"Hello from AgentOS\", then run it and show me the output."
        ),
        .init(
            title: "Plan a multi-step task",
            subtitle: "Let the agent break down a big task automatically",
            icon: "list.bullet.rectangle",
            prompt: "I want to organize my AgentOS workspace. Start by surveying what's under /home and /documents, then propose a folder structure."
        )
    ]

    var body: some View {
        if !isDismissed {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(.tint)
                    Text("Welcome to Biscuits")
                        .font(.headline)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isDismissed = true }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                Text("Your agent runs inside AgentOS — a Swift-native sandbox on your Mac. Try one of these:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(prompts) { p in
                        Button {
                            onPromptSelected(p.prompt)
                            withAnimation(.easeInOut(duration: 0.2)) { isDismissed = true }
                        } label: {
                            promptCard(p)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(.textBackgroundColor).opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }

    private func promptCard(_ p: StarterPrompt) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: p.icon)
                .font(.system(size: 16))
                .foregroundStyle(.tint)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(p.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(.textBackgroundColor).opacity(0.8))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        )
        .contentShape(Rectangle())
    }
}
