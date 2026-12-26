import AppKit
import SwiftUI

final class LineNumberTextView: NSTextView {
    static let gutterWidth: CGFloat = 40

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)

        // Draw subtle gutter separator
        let gutterRect = NSRect(x: 0, y: rect.minY, width: Self.gutterWidth, height: rect.height)
        backgroundColor.setFill()
        gutterRect.fill()

        NSColor.separatorColor.withAlphaComponent(0.22).setFill()
        NSRect(x: Self.gutterWidth - 1, y: rect.minY, width: 1, height: rect.height).fill()

        guard let layoutManager, let textContainer else { return }
        let text = string as NSString
        let origin = textContainerOrigin
        let visibleInContainer = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleInContainer, in: textContainer)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        var lineNumber = 1
        var scanIndex = 0
        while scanIndex < charRange.location {
            let range = text.lineRange(for: NSRange(location: scanIndex, length: 0))
            scanIndex = NSMaxRange(range)
            lineNumber += 1
        }

        if text.length == 0 {
            let label = "1" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: Self.gutterWidth - size.width - 10, y: origin.y + 1), withAttributes: attrs)
            return
        }

        var index = charRange.location
        let end = NSMaxRange(charRange)
        while index <= end {
            let lineRange = text.lineRange(for: NSRange(location: min(index, text.length), length: 0))
            let lineRect: NSRect
            if lineRange.location >= text.length {
                lineRect = layoutManager.extraLineFragmentRect
            } else {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineRange.location)
                lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil, withoutAdditionalLayout: true)
            }
            if lineRect.height > 0 {
                let label = "\(lineNumber)" as NSString
                let size = label.size(withAttributes: attrs)
                let y = origin.y + lineRect.minY + (lineRect.height - size.height) / 2
                label.draw(at: NSPoint(x: Self.gutterWidth - size.width - 10, y: y), withAttributes: attrs)
            }
            lineNumber += 1
            let next = NSMaxRange(lineRange)
            if next <= index || next >= text.length { break }
            index = next
        }
    }

    override var textContainerOrigin: NSPoint {
        NSPoint(x: Self.gutterWidth + 10, y: 10)
    }
}

struct SQLEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    let postgres: Bool
    let completionWords: [String]

    private static let sqlKeywords = [
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE",
        "CREATE", "TABLE", "ALTER", "DROP", "INDEX", "VIEW", "JOIN", "LEFT JOIN", "INNER JOIN",
        "RIGHT JOIN", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "DISTINCT", "UNION",
        "CASE", "WHEN", "THEN", "ELSE", "END", "AND", "OR", "NOT", "NULL", "IS NULL", "IS NOT NULL",
        "PRIMARY KEY", "FOREIGN KEY", "REFERENCES", "BEGIN", "COMMIT", "ROLLBACK", "EXPLAIN", "TRUNCATE",
        "COUNT(", "SUM(", "AVG(", "MIN(", "MAX(", "COALESCE(", "ROW_NUMBER() OVER ("
    ]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 220))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: 520, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let editor = LineNumberTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 220), textContainer: textContainer)
        editor.minSize = NSSize(width: 0, height: 0)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.textColor = .textColor
        editor.insertionPointColor = .textColor
        editor.backgroundColor = .textBackgroundColor
        editor.typingAttributes = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.textColor
        ]
        editor.textContainerInset = NSSize(width: LineNumberTextView.gutterWidth + 10, height: 10)
        editor.string = text
        applyBaseAttributes(to: editor)

        scroll.documentView = editor
        context.coordinator.watch(scroll, editor: editor)
        context.coordinator.highlight(editor)
        return scroll
    }

    private func applyBaseAttributes(to editor: NSTextView) {
        guard let storage = editor.textStorage, storage.length > 0 else { return }
        storage.addAttributes([
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.textColor
        ], range: NSRange(location: 0, length: storage.length))
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let dialectChanged = context.coordinator.parent.postgres != postgres
        context.coordinator.parent = self
        if let editor = scroll.documentView as? NSTextView {
            if editor.string != text {
                editor.string = text
                applyBaseAttributes(to: editor)
                context.coordinator.highlight(editor)
                editor.needsDisplay = true
            } else if dialectChanged {
                context.coordinator.highlight(editor)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SQLEditor
        private weak var editor: NSTextView?
        private var tokens: [SQLSyntax.Token] = []
        private var paintedRange = NSRange(location: 0, length: 0)
        private var highlighting: Task<Void, Never>?
        init(_ parent: SQLEditor) { self.parent = parent }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let prefix = (textView.string as NSString).substring(with: charRange)
            guard !prefix.isEmpty else { return [] }
            let lowerPrefix = prefix.lowercased()
            let candidates = Array(Set(parent.completionWords + SQLEditor.sqlKeywords)).sorted()
            return candidates.filter { $0.lowercased().hasPrefix(lowerPrefix) }
        }

        deinit {
            highlighting?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func watch(_ scroll: NSScrollView, editor: NSTextView) {
            self.editor = editor
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }

        @objc private func viewportChanged() {
            paintVisibleTokens()
            editor?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            highlight(editor)
            parent.text = editor.string
            parent.selection = editor.selectedRange()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.selection = editor.selectedRange()
        }

        func highlight(_ editor: NSTextView) {
            highlighting?.cancel()
            tokens = []
            let text = editor.string
            let postgres = parent.postgres
            guard text.utf8.count <= SQLSyntax.editorBytes else { erasePaint(); return }
            highlighting = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                let scan = Task.detached { SQLSyntax.scan(text, postgres: postgres, collectStatements: false).tokens }
                let scanned = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
                guard !Task.isCancelled, let self, self.editor?.string == text else { return }
                erasePaint()
                tokens = scanned
                paintVisibleTokens()
            }
        }

        private func erasePaint() {
            if let editor, let layout = editor.layoutManager {
                let range = NSIntersectionRange(paintedRange, NSRange(location: 0, length: editor.string.utf16.count))
                if range.length > 0 { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range) }
            }
            paintedRange = NSRange(location: 0, length: 0)
        }

        private func paintVisibleTokens() {
            guard !tokens.isEmpty, let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return }
            let origin = editor.textContainerOrigin
            let rect = editor.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 0, dy: -48)
            let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
            let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            guard visible != paintedRange else { return }
            erasePaint()
            paintedRange = visible
            var lower = 0
            var upper = tokens.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if NSMaxRange(tokens[middle].range) <= visible.location { lower = middle + 1 }
                else { upper = middle }
            }
            for token in tokens[lower...] {
                if token.range.location >= NSMaxRange(visible) { break }
                let color: NSColor
                switch token.kind {
                case .keyword: color = .systemPurple
                case .string: color = .systemGreen
                case .comment: color = .secondaryLabelColor
                case .number: color = .systemOrange
                case .identifier: color = .systemTeal
                }
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: NSIntersectionRange(token.range, visible))
            }
        }
    }
}
