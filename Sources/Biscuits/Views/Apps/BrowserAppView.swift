import SwiftUI

struct BrowserAppView: View {
    @EnvironmentObject var browserApp: VMBrowserApp

    @State private var addressText: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Address bar
            HStack(spacing: 6) {
                Button(action: {
                    Task {
                        let call = ToolCall(name: "browser_back", arguments: [:])
                        _ = await browserApp.execute(call)
                    }
                }) {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .disabled(browserApp.history.isEmpty)

                HStack(spacing: 4) {
                    Image(systemName: browserApp.isLoading ? "arrow.2.circlepath" : "globe")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("Enter URL or search...", text: $addressText, onCommit: {
                        navigate()
                    })
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                Button(action: navigate) {
                    Image(systemName: "arrow.right")
                }
                .buttonStyle(.plain)
            }
            .padding(8)
            .background(Color(.windowBackgroundColor))

            Divider()

            // Page content
            if browserApp.isLoading {
                VStack {
                    Spacer()
                    ProgressView("Loading...")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if browserApp.currentContent.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "globe")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary.opacity(0.3))
                    Text("Enter a URL or search term")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !browserApp.currentTitle.isEmpty && browserApp.currentTitle != "New Tab" {
                            Text(browserApp.currentTitle)
                                .font(.headline)
                                .padding(.bottom, 4)
                        }
                        // BUG FIX (the project guardrails UI anti-pattern #5): rendered web
                        // pages can run to hundreds of KB or more of text;
                        // a single unbounded `Text(currentContent)` forces
                        // TextKit to measure the whole string and can stall
                        // the layout pipeline (the same failure mode the
                        // pattern documents for tool-result panes). Cap the
                        // rendered preview at 128 KB; `textSelection` still
                        // copies whatever fits, and the model has full
                        // access to the original content for follow-ups.
                        let pageTextCap = 131_072
                        let renderedPage: String = browserApp.currentContent.count <= pageTextCap
                            ? browserApp.currentContent
                            : String(browserApp.currentContent.prefix(pageTextCap)) + "\n\n[Preview truncated — \(browserApp.currentContent.count) chars total. Ask the agent to browser_read_page section by section for full content.]"
                        Text(renderedPage)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
            }
        }
        .onChange(of: browserApp.currentURL) { url in
            addressText = url
        }
    }

    private func navigate() {
        let text = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task {
            if text.hasPrefix("http://") || text.hasPrefix("https://") {
                let call = ToolCall(name: "browser_navigate", arguments: ["url": .string(text)])
                _ = await browserApp.execute(call)
            } else {
                let call = ToolCall(name: "browser_search", arguments: ["query": .string(text)])
                _ = await browserApp.execute(call)
            }
        }
    }
}
