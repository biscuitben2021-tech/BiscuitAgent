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
                        Text(browserApp.currentContent)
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
