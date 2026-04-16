import SwiftUI

struct ChatSidebarView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var chatVM: ChatViewModel
    @EnvironmentObject var vmState: VMState

    @Binding var showSettings: Bool

    /// Local mirror of `chatVM.searchQuery` so SwiftUI's `.task(id:)` modifier
    /// can debounce typing without firing a search on every keystroke.
    @State private var pendingSearchQuery: String = ""

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Biscuits")
                    .font(.headline)
                    .foregroundColor(Color(hex: "#C89B3C"))
                Spacer()
                Button(action: { showSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                }
                .buttonStyle(.plain)
                .help("Settings")

                // Primary click → normal chat. Click the dropdown chevron to
                // pick ephemeral / incognito. Mirrors `SidebarView` so the two
                // chat surfaces stay in sync.
                Menu {
                    Button {
                        chatVM.newConversation(privacy: .normal)
                    } label: {
                        Label("New Chat", systemImage: ConversationPrivacy.normal.systemImage)
                    }
                    Button {
                        chatVM.newConversation(privacy: .ephemeral)
                    } label: {
                        Label("New Ephemeral Chat", systemImage: ConversationPrivacy.ephemeral.systemImage)
                    }
                    Button {
                        chatVM.newConversation(privacy: .incognito)
                    } label: {
                        Label("New Incognito Chat", systemImage: ConversationPrivacy.incognito.systemImage)
                    }
                } label: {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 14))
                } primaryAction: {
                    chatVM.newConversation()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("New conversation — open menu for ephemeral / incognito")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            // Search field — debounced FTS5 lookup against the conversations.
            searchField

            Divider()

            // Conversation list — replaced by search results when the user is
            // actively searching so the sidebar can serve double duty.
            if !chatVM.searchQuery.trimmedBiscuitsValue.isEmpty {
                searchResultsList
                Divider()
            } else if chatVM.conversations.count > 1 {
                ScrollView {
                    VStack(spacing: 1) {
                        // Filter out forks at the top level — they're rendered
                        // indented under their parent inside `conversationRow`.
                        ForEach(chatVM.conversations.filter { !$0.isFork }) { conv in
                            conversationRow(conv, indentLevel: 0)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 120)

                Divider()
            }

            // Messages
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if let conv = chatVM.activeConversation {
                            ForEach(conv.messages) { msg in
                                MessageBubbleView(
                                    message: msg,
                                    eventStore: coordinator.eventStore,
                                    codeActLiveOutputs: chatVM.codeActLiveOutputs
                                )
                                .id(msg.id)
                            }
                        } else {
                            VStack(spacing: 12) {
                                Spacer().frame(height: 40)
                                Image(systemName: "bubble.left.and.bubble.right")
                                    .font(.system(size: 28))
                                    .foregroundColor(.secondary.opacity(0.3))
                                Text("Start a conversation")
                                    .foregroundColor(.secondary)
                                    .font(.callout)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .onChange(of: chatVM.activeConversation?.messages.count) { _ in
                    if let last = chatVM.activeConversation?.messages.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            // Agent status
            if vmState.session.agentState.status != .idle {
                Divider()
                AgentStatusView(agentState: vmState.session.agentState)
            }

            // Error
            if let err = chatVM.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .font(.caption)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            Divider()

            // Input area
            HStack(spacing: 8) {
                TextField("Message...", text: $chatVM.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit { chatVM.send() }

                if chatVM.isProcessing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: { chatVM.send() }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(chatVM.canSend ? Color(hex: "#C89B3C") : .secondary.opacity(0.3))
                    }
                    .buttonStyle(.plain)
                    .disabled(!chatVM.canSend)
                }
            }
            .padding(12)
        }
        .background(Color(.windowBackgroundColor))
    }

    /// A conversation flattened with its indentation level. Used so the
    /// sidebar can render forks underneath their parent without a recursive
    /// @ViewBuilder (which Swift can't infer the opaque return type of).
    private struct IndentedConversation: Identifiable {
        let conversation: Conversation
        let indentLevel: Int
        var id: UUID { conversation.id }
    }

    /// Depth-first walk of a conversation and all of its descendant forks.
    private func flattenForkTree(rootedAt conv: Conversation, indentLevel: Int = 0) -> [IndentedConversation] {
        var out: [IndentedConversation] = [IndentedConversation(conversation: conv, indentLevel: indentLevel)]
        for fork in chatVM.forks(of: conv.id) {
            out.append(contentsOf: flattenForkTree(rootedAt: fork, indentLevel: indentLevel + 1))
        }
        return out
    }

    @ViewBuilder
    private func conversationRow(_ conv: Conversation, indentLevel: Int) -> some View {
        ForEach(flattenForkTree(rootedAt: conv, indentLevel: indentLevel)) { entry in
            singleConversationRow(entry.conversation, indentLevel: entry.indentLevel)
        }
    }

    private func singleConversationRow(_ conv: Conversation, indentLevel: Int) -> some View {
        Button {
            chatVM.selectConversation(conv)
        } label: {
            HStack(spacing: 6) {
                if indentLevel > 0 {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9))
                        .foregroundColor(Color(hex: "#C89B3C").opacity(0.7))
                        .padding(.leading, CGFloat(indentLevel - 1) * 10)
                }
                if let platform = conv.sourcePlatform {
                    PlatformBadge(platform: platform)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if conv.isFork {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(Color(hex: "#C89B3C"))
                        }
                        Text(conv.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        if let count = divergenceCount(for: conv), count > 0 {
                            Text("+\(count)")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color(hex: "#C89B3C"))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color(hex: "#C89B3C").opacity(0.12), in: Capsule())
                        }
                    }
                    Text(conv.previewText)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                chatVM.activeConversation?.id == conv.id
                    ? Color.accentColor.opacity(0.1)
                    : Color.clear
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Menu {
                Button("Markdown") { chatVM.exportConversation(conv, format: .markdown) }
                Button("JSON") { chatVM.exportConversation(conv, format: .json) }
                Button("PDF") { chatVM.exportConversation(conv, format: .pdf) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            if conv.isFork {
                Divider()
                Button {
                    chatVM.selectConversation(conv)
                    chatVM.requestCloseFork()
                } label: {
                    Label("Close fork…", systemImage: "arrow.triangle.merge")
                }
            }
        }
    }

    /// Number of messages in the fork that came after the branch anchor —
    /// shows up as a "+N" badge so you can spot which forks have actually
    /// progressed past the branch point.
    private func divergenceCount(for conv: Conversation) -> Int? {
        guard conv.isFork,
              let anchorID = conv.forkedFromMessageID,
              let idx = conv.messages.firstIndex(where: { $0.id == anchorID }) else {
            return nil
        }
        return max(0, conv.messages.count - (idx + 1))
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            TextField("Search conversations", text: $chatVM.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if chatVM.isSearching {
                ProgressView()
                    .controlSize(.mini)
            } else if !chatVM.searchQuery.isEmpty {
                Button(action: {
                    chatVM.searchQuery = ""
                    chatVM.runSearch()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // 150 ms debounce — feels instant on a fast machine, and well within
        // the 100 ms-after-stable-typing acceptance bar.
        .task(id: chatVM.searchQuery) {
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return
            }
            chatVM.runSearch()
        }
    }

    @ViewBuilder
    private var searchResultsList: some View {
        let groups = chatVM.searchResultsByConversation
        if groups.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary.opacity(0.4))
                Text(chatVM.isSearching ? "Searching…" : "No matches")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(groups, id: \.conversation.id) { group in
                        searchResultGroup(conversation: group.conversation, hits: group.hits)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 220)
        }
    }

    private func searchResultGroup(conversation: Conversation, hits: [SearchHit]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let platform = conversation.sourcePlatform {
                    PlatformBadge(platform: platform)
                }
                Text(conversation.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(hits.count)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)

            ForEach(hits.prefix(3)) { hit in
                Button {
                    chatVM.openSearchHit(hit)
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: hit.role == .user ? "person.fill" : "sparkles")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .padding(.top, 2)
                        Text(Self.stripHighlightMarks(hit.snippet))
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 4)
    }

    /// FTS5 wraps matched terms in `<mark>…</mark>`. The sidebar can't render
    /// HTML so we just strip the markers — they're still useful as anchor
    /// positions if a future iteration wants to bold the matches.
    private static func stripHighlightMarks(_ snippet: String) -> String {
        snippet
            .replacingOccurrences(of: "<mark>", with: "")
            .replacingOccurrences(of: "</mark>", with: "")
    }
}

// MARK: - Platform Badge

private struct PlatformBadge: View {
    let platform: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 16, height: 16)
            .background(Circle().fill(color))
            .help(displayName)
    }

    private var systemImage: String {
        switch platform {
        case "telegram": return "paperplane.fill"
        case "slack":    return "number"
        case "discord":  return "gamecontroller.fill"
        case "whatsapp": return "phone.fill"
        default:         return "bubble.left.fill"
        }
    }

    private var color: Color {
        switch platform {
        case "telegram": return Color(red: 0.15, green: 0.55, blue: 0.85)
        case "slack":    return Color(red: 0.45, green: 0.20, blue: 0.55)
        case "discord":  return Color(red: 0.34, green: 0.40, blue: 0.85)
        case "whatsapp": return Color(red: 0.15, green: 0.70, blue: 0.30)
        default:         return Color.gray
        }
    }

    private var displayName: String {
        switch platform {
        case "telegram": return "From Telegram"
        case "slack":    return "From Slack"
        case "discord":  return "From Discord"
        case "whatsapp": return "From WhatsApp"
        default:         return "From \(platform.capitalized)"
        }
    }
}
