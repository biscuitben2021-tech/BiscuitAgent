import SwiftUI
import AppKit

/// Editable, NSTextView-backed code editor with line numbers, mono font, and
/// hooks for LSP completion-as-you-type / hover. Used by `IDEAppView` to
/// replace the previous read-only `Text` editor surface.
///
/// Hooks:
///   - `text` — two-way binding to the editor's content. The host writes the
///     new value through to `IDEEditorState.updateActiveContent` so undo,
///     dirty-flagging, and tab-bar state stay in sync.
///   - `onCursorChange` — fires on every selection change with the
///     1-indexed (line, col) and the caret's rect in the **scroll-view's**
///     coordinate space. The host uses the rect to position a floating
///     completion popover near the caret.
///   - `onCommand` — fires when the editor receives a navigation command
///     (`moveUp:`, `moveDown:`, `insertNewline:`, `cancelOperation:`,
///     `insertTab:`). The host returns `true` to swallow the command (used
///     to drive the completion popover's selection / accept / dismiss
///     without stealing the keys back into the text view) or `false` to
///     let `NSTextView` handle it normally.
struct CodeTextView: NSViewRepresentable {

    @Binding var text: String
    let isEditable: Bool
    let language: String?
    let onCursorChange: (_ line: Int, _ col: Int, _ caretRectInView: CGRect) -> Void
    let onCommand: (Command) -> Bool
    /// Fires whenever the selected text range changes. Reports the
    /// selected substring (empty when there's no selection) so the host
    /// can drive Cmd+K-style "act on selection" UI without having to
    /// reach into the NSTextView. The (startLine, startCol, endLine,
    /// endCol) tuple is 1-indexed to match `cursorLine` / `cursorCol`
    /// elsewhere in the IDE.
    let onSelectionChange: (_ selectedText: String,
                            _ startLine: Int, _ startCol: Int,
                            _ endLine: Int, _ endCol: Int) -> Void

    enum Command {
        case moveUp
        case moveDown
        case accept     // Return / Tab
        case cancel     // Esc
    }

    init(
        text: Binding<String>,
        isEditable: Bool = true,
        language: String? = nil,
        onCursorChange: @escaping (_ line: Int, _ col: Int, _ caretRectInView: CGRect) -> Void = { _, _, _ in },
        onCommand: @escaping (Command) -> Bool = { _ in false },
        onSelectionChange: @escaping (_ selectedText: String,
                                      _ startLine: Int, _ startCol: Int,
                                      _ endLine: Int, _ endCol: Int) -> Void = { _, _, _, _, _ in }
    ) {
        self._text = text
        self.isEditable = isEditable
        self.language = language
        self.onCursorChange = onCursorChange
        self.onCommand = onCommand
        self.onSelectionChange = onSelectionChange
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = false
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let textView = CodeNSTextView()
        textView.coordinator = context.coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        // BUG FIX: Match Xcode's default editor — disable width tracking and
        // drop the .width autoresize mask. Previous combo (widthTracksTextView
        // = true + .width autoresize + hasHorizontalScroller = true) forced the
        // text container to follow the scroll view width, which made lines wrap
        // and rendered the horizontal scroller useless.
        textView.autoresizingMask = []
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isRichText = false
        textView.usesFindBar = true
        textView.smartInsertDeleteEnabled = false
        textView.delegate = context.coordinator
        // BUG FIX (anti-pattern #5): cap the editor source rendered through
        // TextKit. A multi-MB file (e.g. minified JS bundle, generated
        // protobuf) would stall layout on initial load. When the source
        // exceeds the cap we render the prefix + a truncation footer AND
        // force the view read-only — otherwise the user's first keystroke
        // would write the truncated string back through the binding,
        // silently destroying the tail of the file.
        let (rendered, truncated) = CodeTextView.boundedRenderedString(text)
        textView.string = rendered
        context.coordinator.suppressWriteback = truncated
        textView.isEditable = isEditable && !truncated

        scroll.documentView = textView

        // Line-number ruler. The ruler observes the text view's storage and
        // redraws on edit / scroll, so we don't need to push line counts
        // ourselves.
        let ruler = LineNumberRulerView(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        context.coordinator.textView = textView
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? CodeNSTextView else { return }
        // BUG FIX: refresh the coordinator's `parent` reference on every
        // SwiftUI update. Otherwise callbacks like `onCursorChange` and
        // `onCommand` stay bound to the closures captured when the
        // representable was first built and the host's per-render state
        // (e.g. a new completion popover handler) is silently ignored.
        context.coordinator.parent = self
        let (rendered, truncated) = CodeTextView.boundedRenderedString(text)
        // Avoid feedback when the view itself is the source of truth. Compare
        // against the rendered (possibly capped) form — comparing against the
        // raw binding would loop forever on oversized files.
        if textView.string != rendered {
            // Preserve selection across the round-trip. NSTextView resets
            // selection to the start when `string` is reassigned.
            let savedSelection = textView.selectedRange()
            context.coordinator.suppressWriteback = truncated
            textView.string = rendered
            let renderedNSLen = (rendered as NSString).length
            let safeLocation = min(savedSelection.location, renderedNSLen)
            let safeLength = min(savedSelection.length, renderedNSLen - safeLocation)
            textView.setSelectedRange(NSRange(location: safeLocation, length: max(0, safeLength)))
        } else {
            context.coordinator.suppressWriteback = truncated
        }
        let shouldBeEditable = isEditable && !truncated
        if textView.isEditable != shouldBeEditable {
            textView.isEditable = shouldBeEditable
        }
    }

    // MARK: - Source size cap (anti-pattern #5 guard)

    /// Maximum source length rendered through TextKit. Beyond this we hand
    /// the editor a truncated prefix + footer and disable editing so the
    /// user's first keystroke can't silently overwrite the tail of the
    /// file. 2 MB is far larger than any hand-edited source.
    static let renderedSourceCap = 2 * 1024 * 1024

    /// Returns the string to push into NSTextView and whether it was
    /// truncated. The truncation footer is a comment-style line so it
    /// doesn't visually claim to be source code.
    static func boundedRenderedString(_ raw: String) -> (String, Bool) {
        if raw.count <= renderedSourceCap { return (raw, false) }
        let prefix = String(raw.prefix(renderedSourceCap))
        let footer = "\n\n// [File truncated for the editor view — \(raw.count) chars total. Editing disabled to protect the rest of the file.]"
        return (prefix + footer, true)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeTextView
        weak var textView: CodeNSTextView?
        private var lastReportedRange = NSRange(location: -1, length: 0)
        /// Set by makeNSView / updateNSView when the editor is showing a
        /// truncated view of an oversized file. With the view forced
        /// read-only this should never fire, but guard the writeback path
        /// belt-and-suspenders so a future regression that re-enables
        /// editing cannot silently overwrite the file's tail with the
        /// truncated prefix.
        var suppressWriteback: Bool = false

        init(_ parent: CodeTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let updated = textView.string
            // BUG FIX: never write the (possibly truncated) view content
            // back through the binding when the editor is showing a capped
            // view — would destroy the tail of an oversized file.
            if suppressWriteback {
                reportCursor(textView)
                return
            }
            // Don't write back if the view-side string hasn't actually moved
            // (NSTextView fires `textDidChange` on attribute-only edits too).
            if parent.text != updated {
                parent.text = updated
            }
            reportCursor(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let range = textView.selectedRange()
            // NSTextView fires this for every keystroke; suppress duplicates so
            // the host doesn't reschedule its debounce on a no-op move.
            if range == lastReportedRange { return }
            lastReportedRange = range
            reportCursor(textView)
            reportSelection(textView, range: range)
        }

        /// Compute the (line, col) span of the selection and the selected
        /// substring; hand both to the host. A zero-length range still
        /// fires (with empty `selectedText`) so the host can clear any
        /// stale "Edit selection" affordance when the user clicks away.
        private func reportSelection(_ textView: NSTextView, range: NSRange) {
            let nsString = textView.string as NSString
            let safeStart = min(range.location, nsString.length)
            let safeLen = min(range.length, nsString.length - safeStart)
            let selectedText = safeLen > 0
                ? nsString.substring(with: NSRange(location: safeStart, length: safeLen))
                : ""

            // Compute (line, col) for both ends of the range. One pass
            // through the string up to the end is enough because the start
            // position is always ≤ end.
            var startLine = 1, startCol = 1
            var endLine = 1, endCol = 1
            var line = 1
            var lineStart = 0
            let endIndex = safeStart + safeLen
            for i in 0..<min(endIndex, nsString.length) {
                if i == safeStart {
                    startLine = line
                    startCol = (i - lineStart) + 1
                }
                if nsString.character(at: i) == 10 /* \n */ {
                    line += 1
                    lineStart = i + 1
                }
            }
            // Capture the start position when it sits at the very end of
            // the document (loop above wouldn't hit `i == safeStart`).
            //
            // BUG FIX (LOW): this branch is unreachable for any
            // `safeLen > 0` because `safeLen = min(range.length,
            // nsString.length - safeStart)` clamps to 0 when
            // `safeStart == nsString.length`. The fallback only fires
            // for zero-length selections (safeStart == endIndex AND
            // safeLen == 0). A future refactor that widens
            // `safeLen` should leave this guard in place — without it
            // a selection that starts at EOF would report (1, 1)
            // instead of the actual line/column at the end of the
            // document.
            if safeStart == endIndex {
                startLine = line
                startCol = (safeStart - lineStart) + 1
            }
            endLine = line
            endCol = (endIndex - lineStart) + 1

            parent.onSelectionChange(selectedText, startLine, startCol, endLine, endCol)
        }

        /// Intercept navigation commands so the host can drive its completion
        /// popover without stealing focus from the text view. Returning `true`
        /// tells `NSTextView` we handled the command (suppresses the default
        /// behavior); `false` lets the text view handle it.
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                if parent.onCommand(.moveUp) { return true }
            case #selector(NSResponder.moveDown(_:)):
                if parent.onCommand(.moveDown) { return true }
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertTab(_:)):
                if parent.onCommand(.accept) { return true }
            case #selector(NSResponder.cancelOperation(_:)):
                if parent.onCommand(.cancel) { return true }
            default:
                break
            }
            return false
        }

        private func reportCursor(_ textView: NSTextView) {
            let range = textView.selectedRange()
            let nsString = textView.string as NSString
            let safeLocation = min(range.location, nsString.length)

            // Compute (line, col) by scanning newlines up to the caret.
            var line = 1
            var lineStart = 0
            for i in 0..<safeLocation {
                if nsString.character(at: i) == 10 /* \n */ {
                    line += 1
                    lineStart = i + 1
                }
            }
            let col = (safeLocation - lineStart) + 1

            // Caret rect in the scroll view's coordinate space — the host uses
            // it to anchor the completion popover.
            var rect = CGRect.zero
            if let lm = textView.layoutManager, let tc = textView.textContainer {
                let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: safeLocation, length: 0), actualCharacterRange: nil)
                let bounding = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                let inset = textView.textContainerOrigin
                rect = bounding.offsetBy(dx: inset.x, dy: inset.y)
                if let scroll = textView.enclosingScrollView, let document = scroll.documentView {
                    rect = document.convert(rect, to: scroll.contentView)
                }
            }

            parent.onCursorChange(line, col, rect)
        }
    }
}

// MARK: - NSTextView subclass

/// Subclass exists so the line-number ruler and host coordinator can
/// reach back through `coordinator`. Behaviorally identical to `NSTextView`.
final class CodeNSTextView: NSTextView {
    weak var coordinator: CodeTextView.Coordinator?
}

// MARK: - Line number ruler

/// Cocoa ruler that draws right-aligned 1-indexed line numbers in the gutter.
/// Subscribes to the text view's storage so it redraws on every edit and
/// scrolls with the document.
final class LineNumberRulerView: NSRulerView {

    init(textView: NSTextView) {
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 36

        if let storage = textView.textStorage {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(invalidate),
                name: NSTextStorage.didProcessEditingNotification,
                object: storage
            )
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidate),
            name: NSView.boundsDidChangeNotification,
            object: textView.enclosingScrollView?.contentView
        )
        textView.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func invalidate() { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = clientView as? NSTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        // Background fill — subtle gutter so the line numbers don't blend into
        // the editor body.
        NSColor.controlBackgroundColor.withAlphaComponent(0.5).setFill()
        rect.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        let nsString = textView.string as NSString
        let visibleRect = textView.visibleRect
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)

        // Find which line number the visible range starts on.
        var lineNumber = 1
        if visibleCharRange.location > 0 {
            for i in 0..<visibleCharRange.location {
                if nsString.character(at: i) == 10 { lineNumber += 1 }
            }
        }

        // Walk visible lines, drawing the number at each line fragment's y.
        var index = visibleCharRange.location
        let endIndex = visibleCharRange.location + visibleCharRange.length

        while index <= endIndex && index <= nsString.length {
            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: NSRange(location: index, length: 0),
                actualCharacterRange: nil
            )
            var lineRect = layoutManager.lineFragmentRect(
                forGlyphAt: glyphRange.location,
                effectiveRange: nil,
                withoutAdditionalLayout: true
            )
            // Convert to ruler coordinate space.
            lineRect.origin.y -= visibleRect.origin.y
            lineRect.origin.y += textView.textContainerOrigin.y

            let label = "\(lineNumber)" as NSString
            let size = label.size(withAttributes: attrs)
            let x = ruleThickness - size.width - 6
            let y = lineRect.origin.y + (lineRect.height - size.height) / 2
            label.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)

            // Advance to the next newline in the source.
            let lineEnd = nsString.range(
                of: "\n",
                options: [],
                range: NSRange(location: index, length: nsString.length - index)
            )
            if lineEnd.location == NSNotFound {
                break
            }
            index = lineEnd.location + 1
            lineNumber += 1
        }
    }
}
