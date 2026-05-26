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
                Text("BISCUITS")
                    .font(DesignSystem.specKicker())
                    .foregroundColor(DesignSystem.primaryText)
                Spacer()
                Button(action: { showSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundColor(DesignSystem.secondaryText)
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
            .padding(.vertical, 16)

            Divider()

            // Search field
            searchField
                .padding(.bottom, 8)

            // Conversation list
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
                                    .foregroundColor(DesignSystem.secondaryText.opacity(0.5))
                                Text("Start a conversation")
                                    .foregroundColor(DesignSystem.primaryText)
                                    .font(DesignSystem.body(size: 13))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                        }
                    }
                    .padding(.vertical, 8)
                }
                // BUG FIX (the project guardrails anti-pattern #2/#4): the original
                // handler wrapped every scroll in `withAnimation(.easeOut(
                // 0.2))`. During an autonomous turn the conversation can
                // grow by several tool/tool-result messages in quick
                // succession; the animated scrolls then stacked and the
                // layout pipeline starved (same root cause as the
                // white-page-during-streaming fix applied to the main
                // ChatView). Jump-cut to the latest message instead, and
                // throttle by the streaming chunk counter when the parent
                // is mid-stream (matches `ChatView.scrollToBottom`'s
                // `outputChunksSoFar / 8` cadence — see ChatView:422).
                .onChange(of: chatVM.activeConversation?.messages.count) { _ in
                    if let last = chatVM.activeConversation?.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
                .onChange(of: (chatVM.streamingMetrics?.outputChunksSoFar ?? 0) / 8) { _ in
                    if let last = chatVM.activeConversation?.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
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

            // Input area
            Divider()
            HStack(spacing: 8) {
                TextField("Message...", text: $chatVM.inputText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(DesignSystem.body(size: 13))
                    .foregroundColor(DesignSystem.primaryText)
                    .lineLimit(1...4)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .onSubmit { chatVM.send() }

                if chatVM.isProcessing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: { chatVM.send() }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(chatVM.canSend ? DesignSystem.accentTerracotta : DesignSystem.secondaryText.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .disabled(!chatVM.canSend)
                }
            }
            .padding(12)
        }
        // Solid sidebar background. Transparent sidebars on macOS 14+/Tahoe
        // let the underlying window material leak through, which breaks
        // contrast for accent-coloured themes and can bleed desktop
        // wallpaper through `hiddenTitleBar` windows. Anchor to the design
        // system canvas so contrast tokens stay valid.
        .background(DesignSystem.baseLightCanvas)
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
                        .foregroundColor(DesignSystem.accent.opacity(0.7))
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
                                .foregroundColor(DesignSystem.accentTerracotta)
                        }
                        Text(conv.title)
                            .font(DesignSystem.body(size: 12))
                            .foregroundColor(DesignSystem.primaryText)
                            .lineLimit(1)
                        if let count = divergenceCount(for: conv), count > 0 {
                            Text("+\(count)")
                                .font(DesignSystem.specKicker())
                                .foregroundColor(DesignSystem.accentTerracotta)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(DesignSystem.accentTerracotta.opacity(0.10), in: Capsule())
                        }
                    }
                    Text(conv.previewText)
                        .font(DesignSystem.body(size: 10))
                        .foregroundColor(DesignSystem.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                chatVM.activeConversation?.id == conv.id
                    ? DesignSystem.accentTerracotta.opacity(0.10)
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
                .foregroundColor(DesignSystem.secondaryText)
            TextField("Search conversations", text: $chatVM.searchQuery)
                .textFieldStyle(.plain)
                .font(DesignSystem.body(size: 12))
                .foregroundColor(DesignSystem.primaryText)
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
                        .foregroundColor(DesignSystem.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(DesignSystem.separator.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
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
                    .foregroundColor(DesignSystem.muted.opacity(0.45))
                Text(chatVM.isSearching ? "Searching…" : "No matches")
                    .font(DesignSystem.sans(12))
                    .foregroundColor(DesignSystem.muted)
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
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.ink)
                    .lineLimit(1)
                Spacer()
                Text("\(hits.count)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(DesignSystem.muted)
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
                            .foregroundColor(DesignSystem.muted)
                            .padding(.top, 2)
                        Text(Self.stripHighlightMarks(hit.snippet))
                            .font(.system(size: 10))
                            .foregroundColor(DesignSystem.muted)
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
