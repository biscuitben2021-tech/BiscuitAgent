import SwiftUI
import AppKit
@preconcurrency import WebKit

/// Workspace-app shell for `VMBrowserUseApp`. Displays the live WKWebView
/// owned by the active `BrowserUseSession` tab so the user sees exactly what
/// the agent's `browseruse_*` tools are operating on.
///
/// Unlike `BrowserAppView` (which renders sanitised HTTP text from
/// `VMBrowserApp`), this view mounts a real WKWebView. The session continues
/// to own the WebView's lifetime — the view only borrows it for display, so
/// closing/reopening the workspace window does NOT destroy session state.
struct BrowserUseAppView: View {
    @EnvironmentObject var browserUseApp: VMBrowserUseApp

    @State private var addressText: String = ""
    @State private var statusMessage: String?
    @State private var inFlight = false

    var body: some View {
        VStack(spacing: 0) {
            chromeBar
            Divider()
            tabStrip
            Divider()
            content
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: bootstrapInitialTabIfNeeded)
        .onReceive(browserUseApp.session.$activeTabId) { _ in
            syncAddressFromActiveTab()
        }
    }

    // MARK: - Chrome bar

    private var chromeBar: some View {
        HStack(spacing: 8) {
            navButton(systemName: "chevron.left", help: "Back") {
                runEvent(.goBack)
            }
            navButton(systemName: "chevron.right", help: "Forward") {
                runEvent(.goForward)
            }
            navButton(systemName: "arrow.clockwise", help: "Reload") {
                runEvent(.refresh)
            }

            addressField
                .frame(maxWidth: .infinity)

            navButton(systemName: "plus", help: "New tab") {
                Task { @MainActor in
                    inFlight = true
                    defer { inFlight = false }
                    do {
                        _ = try await browserUseApp.session.createTab(url: nil)
                    } catch {
                        statusMessage = "New tab failed: \(error.localizedDescription)"
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var addressField: some View {
        HStack(spacing: 6) {
            Image(systemName: inFlight ? "arrow.2.circlepath" : "globe")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("Type a URL and press Return", text: $addressText, onCommit: navigate)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
        )
    }

    private func navButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.secondary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .disabled(inFlight)
    }

    // MARK: - Tab strip

    private var tabStrip: some View {
        let order = browserUseApp.session.tabOrder
        let activeID = browserUseApp.session.activeTabId
        return Group {
            if order.isEmpty {
                EmptyView()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(order, id: \.self) { tabID in
                            tabChip(tabID: tabID, isActive: tabID == activeID)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .background(Color.secondary.opacity(0.04))
                .frame(height: 30)
            }
        }
    }

    private func tabChip(tabID: String, isActive: Bool) -> some View {
        let tab = browserUseApp.session.tabOrNil(for: tabID)
        let title = tab?.currentTitle.isEmpty == false ? tab!.currentTitle : (tab?.currentURL ?? "Untitled")
        let displayTitle = String(title.prefix(28))
        return HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.system(size: 9))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
            Text(displayTitle)
                .font(.system(size: 11))
                .lineLimit(1)
            Button {
                do {
                    try browserUseApp.session.closeTab(tabId: tabID)
                } catch {
                    statusMessage = "Close failed: \(error.localizedDescription)"
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .opacity(isActive ? 1 : 0.6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isActive ? Color(nsColor: .controlBackgroundColor) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color.secondary.opacity(isActive ? 0.22 : 0.08), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            do { try browserUseApp.session.switchTo(tabId: tabID) }
            catch { statusMessage = error.localizedDescription }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let tab = browserUseApp.session.activeTabOrNil() {
            ZStack(alignment: .bottom) {
                BrowserUseWebViewHost(webView: tab.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let msg = statusMessage {
                    Text(msg)
                        .font(.caption2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                        .transition(.opacity)
                }
            }
        } else {
            emptyState
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "globe.badge.chevron.backward")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary.opacity(0.55))
            Text("No tabs open")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Type a URL above and press Return to start.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { @MainActor in
                    do { _ = try await browserUseApp.session.createTab(url: nil) }
                    catch { statusMessage = error.localizedDescription }
                }
            } label: {
                Label("New Tab", systemImage: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func navigate() {
        let text = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let normalized: String
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            normalized = text
        } else if text.contains(".") && !text.contains(" ") {
            normalized = "https://" + text
        } else {
            let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            normalized = "https://duckduckgo.com/?q=" + encoded
        }
        // BUG FIX (MEDIUM, SSRF): the address-bar heuristic happily accepted
        // `127.0.0.1`, `192.168.x.x`, `10.x.x.x`, `169.254.169.254` (AWS
        // metadata) and the rest of the RFC 1918 / link-local space. The
        // WKWebView then loaded the page, the agent could screenshot it and
        // round-trip the screenshot through the conversation history, and a
        // model could read IAM credentials out of the response. Route the
        // would-be URL through the same SSRF preflight `browser_fetch` uses;
        // duckduckgo search queries bypass the gate because the URL host is
        // hardcoded and cannot reach a private IP regardless of input.
        if let url = URL(string: normalized) {
            do {
                try VMBrowserApp.validateURLForFetch(url)
            } catch let e as VMBrowserApp.BrowserURLError {
                statusMessage = "Refused: \(e.localizedDescription)"
                return
            } catch {
                statusMessage = "Refused: \(error.localizedDescription)"
                return
            }
        }
        runEvent(.navigate(url: normalized, newTab: false))
    }

    private func runEvent(_ event: BrowserUseEvent) {
        Task { @MainActor in
            inFlight = true
            statusMessage = nil
            defer { inFlight = false }
            do {
                _ = try await browserUseApp.controller.handle(event)
                syncAddressFromActiveTab()
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func bootstrapInitialTabIfNeeded() {
        guard browserUseApp.session.activeTabId == nil else {
            syncAddressFromActiveTab()
            return
        }
        Task { @MainActor in
            do { _ = try await browserUseApp.session.createTab(url: nil) }
            catch { statusMessage = error.localizedDescription }
        }
    }

    private func syncAddressFromActiveTab() {
        if let tab = browserUseApp.session.activeTabOrNil() {
            addressText = tab.currentURL
        }
    }
}

// MARK: - NSViewRepresentable host

/// Hosts an externally-owned WKWebView (the BrowserUseSession's tab WebView)
/// inside SwiftUI. Crucially, the WebView is NOT created here — it's borrowed
/// from the session, so window open/close does not destroy session state.
///
/// `updateNSView` swaps the displayed WebView when the active tab changes by
/// replacing the host view's single subview.
private struct BrowserUseWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        attach(webView, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if container.subviews.first !== webView {
            container.subviews.forEach { $0.removeFromSuperview() }
            attach(webView, to: container)
        }
    }

    private func attach(_ web: WKWebView, to container: NSView) {
        web.translatesAutoresizingMaskIntoConstraints = false
        // The WebView may currently live in another NSView (rare: workspace
        // window re-mount). Detach before re-parenting to avoid AppKit's
        // "view already has a superview" warning.
        web.removeFromSuperview()
        container.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            web.topAnchor.constraint(equalTo: container.topAnchor),
            web.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}
