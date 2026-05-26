import SwiftUI

// MARK: - Multi-Session Grid View
//
// Replaces the conversation timeline (`ScrollView` + `LazyVStack` of
// `ChatMessageRow`s) inside `ChatView`'s message area when
// `MultiSessionManager.isEnabled == true`. The composer below the chat body
// stays untouched; routing of composer sends is handled inside
// `ChatViewModel.send()` (it forwards to `manager.sendMessage(...)` when
// the toggle is on).
//
// Layout math (from `MULTI_SESSION_PLAN.md` §4):
//   - 0  sessions → `MultiSessionEmptyStateView`
//   - 1  → 1 × 1 (full pane, no grid math)
//   - 2  → 2 × 1
//   - 3  → 3 × 1
//   - 4  → 2 × 2
//   - 5/6 → 3 × 2
//   - 7/8/9 → 3 × 3
//   - 10+ → 3 columns, ceil(count/3) rows — wrapped in a `ScrollView` so
//     cards never shrink below the (220 × 180) minimum.
//
// the project guardrails anti-pattern compliance:
//   1. We use a `GeometryReader` to size every card explicitly, so the grid
//      never collapses to zero. We additionally pin `.frame(minWidth:,
//      minHeight:)` on the outer container.
//   2. No `.animation(value:)` on streaming-rate text. The card's snippet
//      is the only streaming-rate string and it's plain `Text` (see
//      `SessionCardView`).
//   3. No `Canvas` / `TimelineView` anywhere in the grid or its cards.
//   4. We do NOT forward `manager.objectWillChange` into a parent
//      `ObservableObject`. The grid observes the manager directly via
//      `@ObservedObject` — SwiftUI's normal invalidation handles redraws.
//   5. Empty state delegates to `MultiSessionEmptyStateView` (three
//      primitives only).
//   6. Outer wrapping VStack uses `.frame(maxWidth: .infinity, maxHeight:
//      .infinity)` because it sits inside a `VStack` (`ChatView`'s message
//      area) whose Spacer behaviour does not implicitly fill (anti-pattern
//      #7).
struct MultiSessionGridView: View {
    @ObservedObject var manager: MultiSessionManager

    /// Gap between cards in pt. 12pt matches the plan and gives breathing
    /// room without making 4×1 grids look cramped on 1200pt-wide windows.
    private static let gap: CGFloat = 12

    /// Card minimum width / height per plan §4. We never render a card
    /// smaller than this — the grid wraps in a ScrollView before shrinking
    /// the cards further.
    private static let cardMinWidth: CGFloat = 220
    private static let cardMinHeight: CGFloat = 180

    /// Drag-handle visual height. 6pt matches the plan §4 spec and gives a
    /// comfortable hit area without dominating the layout.
    private static let dragHandleHeight: CGFloat = 6

    /// Minimum height the expanded panel will accept from the user's drag.
    /// Below this the panel is too small to show progress + recent output +
    /// the mini-composer at the same time.
    private static let expandedMinHeight: CGFloat = 200

    /// Floor on the remaining grid height. With the expanded panel pulled
    /// to the maximum, this is how much room the grid above MUST keep so
    /// at least one row of cards stays visible. Plan §4 number.
    private static let gridMinResidual: CGFloat = 240

    /// Tracks where the resize started so `.onChanged` deltas accumulate
    /// from the start of the drag, not from the previous frame's value.
    /// Without this the handle would jump on the second drag frame because
    /// `value.translation.height` is cumulative from the gesture's start —
    /// re-applying it on every frame would multiply the delta.
    @State private var resizeStartHeight: CGFloat?
    /// True while a session card is being dragged. `NSCursor.resizeUpDown`
    /// is pushed on hover and popped on leave — but the drag itself can
    /// take the cursor off the handle's hit region; we keep the
    /// hover-cursor active for the whole drag via this flag.
    @State private var isHandleHovering: Bool = false
    /// BUG FIX (milestone-2 audit): track whether we have an outstanding
    /// `NSCursor.resizeUpDown.push()` so push/pop stays balanced. Without
    /// this, a hover-on followed by a drag-off-window followed by a
    /// drag-back-on path would push twice (once per hover-on event) while
    /// only popping once (the drag end checks `isHandleHovering` and may
    /// skip the pop), leaving the system cursor stack permanently
    /// imbalanced — the resize cursor lingers in places it shouldn't,
    /// and the imbalance compounds with every repeat of the path.
    /// Each push sets this to true; each pop clears it; new push/pop
    /// only fires when the state flips.
    @State private var didPushCursor: Bool = false

    /// When the user opens the files-edited sheet, this records WHICH
    /// session's edits we're showing. Bound to the `.sheet` modifier so
    /// the sheet survives manager updates that re-build the surrounding
    /// view hierarchy.
    @State private var filesSheetSessionID: UUID?

    var body: some View {
        GeometryReader { proxy in
            // Filling the proxy size manually (rather than relying on the
            // inner VStack to be `Spacer()`-stretched) keeps the grid
            // sized to the chat detail pane width / height even when the
            // window is narrow. The outer `.frame(maxWidth:, maxHeight:)`
            // pins it; this reads back the resolved size for layout math.
            let containerSize = proxy.size
            let count = manager.sessions.count

            // Branch order matters: fullscreen takes over the whole pane,
            // including hiding the grid. Inline-expand splits the pane
            // (grid above, expanded panel below). Else the plain grid.
            if let fullscreenID = manager.fullscreenSessionID,
               let session = manager.sessions.first(where: { $0.id == fullscreenID }) {
                fullscreenBody(session: session)
            } else if let expandedID = manager.expandedSessionID,
                      let session = manager.sessions.first(where: { $0.id == expandedID }) {
                splitBody(
                    session: session,
                    containerSize: containerSize,
                    sessionCount: count
                )
            } else if count == 0 {
                MultiSessionEmptyStateView(onCreate: {
                    let id = manager.createSession(seedingMessage: nil)
                    manager.selectSession(id)
                })
            } else {
                let layout = layoutFor(count: count, container: containerSize)
                gridBody(layout: layout)
            }
        }
        // Per the project guardrails anti-pattern #7: a `GeometryReader` inside a parent
        // `VStack` (the chat body) does NOT automatically fill the parent
        // without an explicit frame modifier. Pin both axes so the grid
        // claims all the available message-area space.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: filesSheetBinding) { session in
            SessionFilesEditedSheet(
                session: session,
                onClose: { filesSheetSessionID = nil }
            )
        }
    }

    // MARK: - Expanded / fullscreen layouts

    /// Split view: grid on top, expanded session card on the bottom with
    /// a draggable handle between them. The grid above uses the same
    /// `gridBody(layout:)` as the un-expanded case but with a layout
    /// computed against the REMAINING height (container - expanded height
    /// - handle height). This keeps the cards from shrinking below the
    /// safety floor while preserving the visual continuity (the cards
    /// stay laid out as the same grid they were in pre-expand).
    @ViewBuilder
    private func splitBody(session: MultiSession, containerSize: CGSize, sessionCount: Int) -> some View {
        // Clamp the expanded panel's requested height against the parent
        // container's actual size. The clamp is the load-bearing piece —
        // without it, a stale `manager.expandedHeight` (e.g. user dragged
        // the panel huge then collapsed the window) could push the grid
        // above to a negative height and crash autolayout. Range:
        //   [`expandedMinHeight` ... container.height - `gridMinResidual`]
        // — see plan §4 "draggable handle, clamped 200…(geometry.height
        // - 240)".
        let maxExpandedHeight = max(Self.expandedMinHeight, containerSize.height - Self.gridMinResidual)
        let expandedHeight = max(Self.expandedMinHeight, min(manager.expandedHeight, maxExpandedHeight))

        // Compute the grid layout against the residual height the grid
        // actually has. We subtract `expandedHeight` + handle height so
        // cards don't get sized for a height we no longer have.
        let residualHeight = max(Self.gridMinResidual, containerSize.height - expandedHeight - Self.dragHandleHeight)
        let gridContainerSize = CGSize(width: containerSize.width, height: residualHeight)
        let gridLayout = layoutFor(count: sessionCount, container: gridContainerSize)

        VStack(spacing: 0) {
            // Grid above. Anti-pattern #1: pin the height explicitly so
            // SwiftUI doesn't grow the grid past its allotted residual.
            gridBody(layout: gridLayout)
                .frame(maxWidth: .infinity)
                .frame(height: residualHeight)

            // Drag handle between grid and expanded panel.
            dragHandle(containerHeight: containerSize.height)

            // Expanded panel below. `SessionCardExpandedView` accepts the
            // height as a prop and pins itself to that value — no other
            // place computes the final size, so the math stays in one
            // place.
            SessionCardExpandedView(
                session: session,
                eventStore: manager.eventStore(for: session.id),
                height: expandedHeight,
                onClose: { manager.expand(nil) },
                onFullscreen: { manager.fullscreen(session.id) },
                onCancel: { manager.cancel(session.id) },
                onDismiss: { manager.dismiss(session.id) },
                onShowAllFiles: { filesSheetSessionID = session.id },
                onSend: { text in
                    manager.sendMessage(text, targetSessionID: session.id)
                },
                composerDraft: draftBinding(for: session.id),
                onBranch: { messageID in
                    manager.branchSession(sessionID: session.id, at: messageID)
                },
                onRegenerate: { messageID in
                    manager.regenerate(sessionID: session.id, from: messageID)
                },
                onEditPrompt: { messageID in
                    manager.editPrompt(sessionID: session.id, from: messageID)
                }
            )
        }
        // Outer container of the split view fills the parent so the math
        // above lines up with the real available size — anti-pattern #7.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Fullscreen takeover — the grid is hidden entirely.
    @ViewBuilder
    private func fullscreenBody(session: MultiSession) -> some View {
        SessionCardFullscreenView(
            session: session,
            eventStore: manager.eventStore(for: session.id),
            onBack: {
                // Plan §4: "Back button returns to grid OR to inline-
                // expanded state, whichever the user came from." We
                // preserve the `expandedSessionID` (set when the user
                // tapped ⛶ from the expanded panel) so clearing the
                // fullscreen id alone returns them to the inline-expanded
                // view they came from. If the user opened fullscreen
                // straight from the grid, `expandedSessionID` was nil
                // and the back button drops them to the grid.
                manager.fullscreen(nil)
            },
            onCancel: { manager.cancel(session.id) },
            onDismiss: { manager.dismiss(session.id) },
            onSend: { text in
                manager.sendMessage(text, targetSessionID: session.id)
            },
            composerDraft: draftBinding(for: session.id),
            onBranch: { messageID in
                manager.branchSession(sessionID: session.id, at: messageID)
            },
            onRegenerate: { messageID in
                manager.regenerate(sessionID: session.id, from: messageID)
            },
            onEditPrompt: { messageID in
                manager.editPrompt(sessionID: session.id, from: messageID)
            }
        )
    }

    /// Sheet item binding. Maps the optional `filesSheetSessionID` onto
    /// the actual `MultiSession` so `.sheet(item:)` can present /
    /// dismiss based on the lookup.
    private var filesSheetBinding: Binding<MultiSession?> {
        Binding<MultiSession?>(
            get: {
                guard let id = filesSheetSessionID else { return nil }
                return manager.sessions.first(where: { $0.id == id })
            },
            set: { newValue in
                filesSheetSessionID = newValue?.id
            }
        )
    }

    private func draftBinding(for sessionID: UUID) -> Binding<String> {
        Binding(
            get: { manager.composerDraft(for: sessionID) },
            set: { manager.setComposerDraft($0, for: sessionID) }
        )
    }

    // MARK: - Drag handle

    /// Drag handle that resizes the expanded panel. Visible only when the
    /// inline-expand panel is showing (this method is only called from
    /// `splitBody`). `.cursor(.resizeUpDown)` is pushed on hover via
    /// `.onHover` + `NSCursor` per the project guardrails macOS convention; the gesture
    /// itself updates `manager.expandedHeight` clamped against the
    /// container's current height.
    private func dragHandle(containerHeight: CGFloat) -> some View {
        let maxExpandedHeight = max(Self.expandedMinHeight, containerHeight - Self.gridMinResidual)
        return Rectangle()
            .fill(Color.clear)
            .frame(height: Self.dragHandleHeight)
            .contentShape(Rectangle())
            .overlay(
                // Visual hairline — the rectangle itself is invisible so
                // the hit area is generous, but we want a subtle line so
                // users see the resize affordance.
                Capsule()
                    .fill(DesignSystem.muted.opacity(isHandleHovering ? 0.6 : 0.3))
                    .frame(width: 36, height: 3)
            )
            .onHover { hovering in
                isHandleHovering = hovering
                if hovering {
                    // Only push once per hover entry — repeated entries
                    // (drag-off, drag-back-on, etc.) would otherwise
                    // accumulate cursor pushes that never pop.
                    if !didPushCursor {
                        NSCursor.resizeUpDown.push()
                        didPushCursor = true
                    }
                } else if resizeStartHeight == nil {
                    // Don't pop while a drag is in flight — the cursor
                    // would briefly flicker back to default if the drag
                    // moves the pointer off the handle's hit region.
                    if didPushCursor {
                        NSCursor.pop()
                        didPushCursor = false
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if resizeStartHeight == nil {
                            // First frame of the drag — capture the start
                            // height so subsequent frames apply deltas
                            // from a stable baseline. Without this the
                            // gesture's cumulative `translation.height`
                            // would re-apply on every frame, multiplying
                            // the delta until the handle escapes the
                            // clamp range.
                            resizeStartHeight = manager.expandedHeight
                        }
                        let start = resizeStartHeight ?? manager.expandedHeight
                        // Drag UP (negative translation.height) grows the
                        // bottom panel — plan §4 convention. Drag DOWN
                        // shrinks it. Clamp into the allowed range.
                        let proposed = start - value.translation.height
                        let clamped = max(Self.expandedMinHeight, min(proposed, maxExpandedHeight))
                        manager.expandedHeight = clamped
                    }
                    .onEnded { _ in
                        resizeStartHeight = nil
                        // Pop the cursor if it's no longer over the handle.
                        // Guard against double-pop when the hover-out already
                        // fired during the drag — `didPushCursor` is the
                        // single source of truth for whether we owe a pop.
                        if !isHandleHovering, didPushCursor {
                            NSCursor.pop()
                            didPushCursor = false
                        }
                    }
            )
            // BUG FIX: if the dragHandle is unmounted mid-drag (e.g. a
            // keyboard shortcut swaps the grid out for a fullscreen
            // session card while the user is dragging), `onEnded` never
            // fires and the pushed resize cursor sticks globally until
            // the next NSCursor reset. Pop on disappear if we owe one.
            .onDisappear {
                if didPushCursor {
                    NSCursor.pop()
                    didPushCursor = false
                }
                resizeStartHeight = nil
                isHandleHovering = false
            }
            .background(DesignSystem.raised.opacity(0.6))
            .help("Drag to resize the expanded session panel.")
    }

    // MARK: - Layout

    /// Resolved grid layout for a given count + container size. Pure value
    /// math; no side effects so the layout logic can be tested in isolation.
    private struct GridLayout {
        let columns: Int
        let rows: Int
        let cardWidth: CGFloat
        let cardHeight: CGFloat
        /// True when the card height would have to shrink below
        /// `cardMinHeight` to fit `rows` rows inside the container. In that
        /// case we wrap the inner grid in a `ScrollView` so cards keep
        /// their minimum height and the user scrolls.
        let needsVerticalScroll: Bool
    }

    private func layoutFor(count: Int, container: CGSize) -> GridLayout {
        let columns: Int
        let rows: Int
        switch count {
        case 1: columns = 1; rows = 1
        case 2: columns = 2; rows = 1
        case 3: columns = 3; rows = 1
        case 4: columns = 2; rows = 2
        case 5, 6: columns = 3; rows = 2
        case 7, 8, 9: columns = 3; rows = 3
        default:
            columns = 3
            rows = Int(ceil(Double(count) / 3.0))
        }

        // +1 for the trailing "+ New Session" tile in the same grid. That
        // tile occupies one card slot in a row of `columns`. The slot count
        // is `count + 1`; if it spills past `columns * rows` we add a row.
        let slotCount = count + 1
        let effectiveRows = max(rows, Int(ceil(Double(slotCount) / Double(columns))))

        // Compute card dimensions to fit the container with `gap` padding
        // outside and between cards. Clamp to the minimum so the card
        // contents (status pill + progress + snippet + files-edited row)
        // always have room to lay out — anti-pattern #1.
        let gapTotalH = CGFloat(columns + 1) * Self.gap
        let gapTotalV = CGFloat(effectiveRows + 1) * Self.gap
        let rawW = (container.width - gapTotalH) / CGFloat(columns)
        let rawH = (container.height - gapTotalV) / CGFloat(effectiveRows)
        let cardW = max(Self.cardMinWidth, rawW)
        let cardH = max(Self.cardMinHeight, rawH)

        // If the natural card height would be below the floor (i.e. raw < min),
        // the rows don't fit vertically — wrap the inner grid in a ScrollView
        // so the user scrolls instead of cards being squished.
        let needsScroll = rawH < Self.cardMinHeight

        return GridLayout(
            columns: columns,
            rows: effectiveRows,
            cardWidth: cardW,
            cardHeight: cardH,
            needsVerticalScroll: needsScroll
        )
    }

    @ViewBuilder
    private func gridBody(layout: GridLayout) -> some View {
        // Build slot tuples: a sequence of [session-card | new-session-tile]
        // entries laid out in row-major order. We use a `LazyVGrid` because
        // it handles the wrapping; the card minimum constraint is enforced
        // by the explicit `.frame(width:, height:)` on each child.
        let gridItems = Array(
            repeating: GridItem(.fixed(layout.cardWidth), spacing: Self.gap),
            count: layout.columns
        )

        let grid = LazyVGrid(columns: gridItems, alignment: .leading, spacing: Self.gap) {
            ForEach(manager.sessions) { session in
                SessionCardView(
                    session: session,
                    isSelected: manager.selectedSessionID == session.id,
                    onTap: {
                        // Phase C: tapping a card toggles inline-expand
                        // (plan §4 + Phase C spec #3). If the user taps
                        // the already-expanded card, we collapse back to
                        // grid; otherwise we expand the tapped session.
                        // The card's previous selection-toggle behavior is
                        // unwound — selection is now driven by the "New
                        // session" tile (which auto-selects the new card)
                        // and the expanded-view's mini-composer (which
                        // targets the expanded session directly), so
                        // tap-to-select is no longer needed.
                        if manager.expandedSessionID == session.id {
                            manager.expand(nil)
                        } else {
                            manager.expand(session.id)
                        }
                    },
                    onShowFiles: { filesSheetSessionID = session.id },
                    onCancel: { manager.cancel(session.id) },
                    onDismiss: { manager.dismiss(session.id) }
                )
                .frame(width: layout.cardWidth, height: layout.cardHeight)
            }

            // Trailing "+ New Session" tile in the same grid. Sized
            // identically to a card so the row stays visually uniform.
            newSessionTile
                .frame(width: layout.cardWidth, height: layout.cardHeight)
        }
        .padding(Self.gap)

        if layout.needsVerticalScroll {
            ScrollView(.vertical, showsIndicators: true) { grid }
        } else {
            grid
        }
    }

    /// "+ New Session" tile rendered as the trailing element of the grid.
    /// Tapping it creates a new session and selects it so the next composer
    /// send targets it directly. Visual treatment matches `SessionCardView`
    /// (same min-frame, raised background) but dashes the border so the
    /// user can tell it's an action affordance, not a live card.
    private var newSessionTile: some View {
        Button(action: {
            let id = manager.createSession(seedingMessage: nil)
            manager.selectSession(id)
        }) {
            VStack(spacing: 10) {
                Spacer(minLength: 0)
                Image(systemName: "plus.circle")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(DesignSystem.accent)
                Text("New session")
                    .font(DesignSystem.sans(13, weight: .medium))
                    .foregroundStyle(DesignSystem.accent)
                Spacer(minLength: 0)
            }
            // Same min frame as `SessionCardView` so layout never collapses
            // below the safety floor even if the parent passes an unusual
            // width/height (anti-pattern #1 belt-and-suspenders).
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(minWidth: 220, minHeight: 180)
            .background(DesignSystem.raised.opacity(0.5))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        DesignSystem.accent.opacity(0.4),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help("Create a new session. Your next composer message will target this session.")
    }
}
