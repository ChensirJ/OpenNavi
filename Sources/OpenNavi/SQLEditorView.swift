import AppKit
import SwiftUI

final class LineNumberTextView: NSTextView {
    static let gutterWidth: CGFloat = 40
    private let editorUndoManager = UndoManager()
    override var undoManager: UndoManager? { editorUndoManager }
    var errorLine: Int? {
        didSet {
            if oldValue != errorLine { needsDisplay = true }
        }
    }
    var onTriggerCompletion: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .control, event.charactersIgnoringModifiers == " " {
            onTriggerCompletion?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command {
            switch key {
            case "z":
                if undoManager?.canUndo == true { undoManager?.undo() }
                return true
            case "/":
                toggleLineComment()
                return true
            case "d":
                duplicateSelectionOrLine()
                return true
            case "]":
                adjustIndent(indent: true)
                return true
            case "[":
                adjustIndent(indent: false)
                return true
            case "f":
                return triggerFind(.showFindInterface)
            case "g":
                return triggerFind(.nextMatch)
            default:
                break
            }
        } else if flags == [.command, .shift] {
            switch key {
            case "z":
                if undoManager?.canRedo == true { undoManager?.redo() }
                return true
            case "g":
                return triggerFind(.previousMatch)
            default:
                break
            }
        } else if flags == [.command, .option], key == "f" {
            return triggerFind(.showReplaceInterface)
        }

        return super.performKeyEquivalent(with: event)
    }

    private func triggerFind(_ action: NSTextFinder.Action) -> Bool {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
        return true
    }

    private func toggleLineComment() {
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: sel)
        let block = ns.substring(with: lineRange)
        let hasTrailingNewline = block.hasSuffix("\n")
        var lines = block.components(separatedBy: "\n")
        if hasTrailingNewline { lines.removeLast() }
        guard !lines.isEmpty else { return }

        let allCommented = lines.allSatisfy { line in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            return trimmed.isEmpty || trimmed.hasPrefix("--")
        }
        let updatedLines = lines.map { line -> String in
            if allCommented {
                if let range = line.range(of: "-- ") {
                    var copy = line; copy.removeSubrange(range); return copy
                } else if let range = line.range(of: "--") {
                    var copy = line; copy.removeSubrange(range); return copy
                }
                return line
            } else {
                return line.trimmingCharacters(in: .whitespaces).isEmpty ? line : "-- " + line
            }
        }
        let replacement = updatedLines.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        if shouldChangeText(in: lineRange, replacementString: replacement) {
            replaceCharacters(in: lineRange, with: replacement)
            didChangeText()
            let newEnd = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
            setSelectedRange(NSRange(location: max(lineRange.location, newEnd), length: 0))
        }
    }

    private func duplicateSelectionOrLine() {
        let ns = string as NSString
        let sel = selectedRange()
        if sel.length > 0 {
            let selected = ns.substring(with: sel)
            let insertRange = NSRange(location: NSMaxRange(sel), length: 0)
            if shouldChangeText(in: insertRange, replacementString: selected) {
                replaceCharacters(in: insertRange, with: selected)
                didChangeText()
                setSelectedRange(NSRange(location: insertRange.location, length: (selected as NSString).length))
            }
        } else {
            let lineRange = ns.lineRange(for: sel)
            var lineText = ns.substring(with: lineRange)
            let insertLoc: Int
            if lineText.hasSuffix("\n") {
                insertLoc = NSMaxRange(lineRange)
            } else {
                insertLoc = NSMaxRange(lineRange)
                lineText = "\n" + lineText
            }
            let insertRange = NSRange(location: insertLoc, length: 0)
            if shouldChangeText(in: insertRange, replacementString: lineText) {
                replaceCharacters(in: insertRange, with: lineText)
                didChangeText()
                let caret = insertLoc + (lineText as NSString).length - (lineText.hasSuffix("\n") ? 1 : 0)
                setSelectedRange(NSRange(location: caret, length: 0))
            }
        }
    }

    private func adjustIndent(indent: Bool) {
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: sel)
        let block = ns.substring(with: lineRange)
        let hasTrailingNewline = block.hasSuffix("\n")
        var lines = block.components(separatedBy: "\n")
        if hasTrailingNewline { lines.removeLast() }
        guard !lines.isEmpty else { return }

        let updatedLines = lines.map { line -> String in
            if indent {
                return "  " + line
            } else if line.hasPrefix("  ") {
                return String(line.dropFirst(2))
            } else if line.hasPrefix("\t") || line.hasPrefix(" ") {
                return String(line.dropFirst())
            }
            return line
        }
        let replacement = updatedLines.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
        if shouldChangeText(in: lineRange, replacementString: replacement) {
            replaceCharacters(in: lineRange, with: replacement)
            didChangeText()
            setSelectedRange(NSRange(location: lineRange.location, length: (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)))
        }
    }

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

        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let errorAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.systemRed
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
            let attrs = errorLine == 1 ? errorAttrs : normalAttrs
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
                let isErr = (errorLine == lineNumber)
                if isErr {
                    NSColor.systemRed.withAlphaComponent(0.08).setFill()
                    NSRect(x: Self.gutterWidth, y: origin.y + lineRect.minY, width: max(0, bounds.width - Self.gutterWidth), height: lineRect.height).fill()
                    NSColor.systemRed.setFill()
                    let dotY = origin.y + lineRect.minY + (lineRect.height - 5) / 2
                    NSBezierPath(ovalIn: NSRect(x: 6, y: dotY, width: 5, height: 5)).fill()
                }
                let label = "\(lineNumber)" as NSString
                let attrs = isErr ? errorAttrs : normalAttrs
                let size = label.size(withAttributes: attrs)
                let y = origin.y + lineRect.minY + (lineRect.height - size.height) / 2
                label.draw(at: NSPoint(x: Self.gutterWidth - size.width - 10, y: y), withAttributes: attrs)
            }
            lineNumber += 1
            let next = NSMaxRange(lineRange)
            if next <= index || next >= text.length { break }
            index = next
        }

        // Draw trailing empty line number when text ends with a newline
        if text.length > 0 {
            let lastChar = text.character(at: text.length - 1)
            if lastChar == 10 || lastChar == 13 {
                let extraRect = layoutManager.extraLineFragmentRect
                if extraRect.height > 0 {
                    let isErr = (errorLine == lineNumber)
                    if isErr {
                        NSColor.systemRed.withAlphaComponent(0.08).setFill()
                        NSRect(x: Self.gutterWidth, y: origin.y + extraRect.minY, width: max(0, bounds.width - Self.gutterWidth), height: extraRect.height).fill()
                        NSColor.systemRed.setFill()
                        let dotY = origin.y + extraRect.minY + (extraRect.height - 5) / 2
                        NSBezierPath(ovalIn: NSRect(x: 6, y: dotY, width: 5, height: 5)).fill()
                    }
                    let label = "\(lineNumber)" as NSString
                    let attrs = isErr ? errorAttrs : normalAttrs
                    let size = label.size(withAttributes: attrs)
                    let y = origin.y + extraRect.minY + (extraRect.height - size.height) / 2
                    label.draw(at: NSPoint(x: Self.gutterWidth - size.width - 10, y: y), withAttributes: attrs)
                }
            }
        }
    }

    func jumpToLine(_ targetLine: Int) {
        guard targetLine >= 1 else { return }
        let ns = string as NSString
        var currentLine = 1
        var offset = 0
        while currentLine < targetLine && offset < ns.length {
            let range = ns.lineRange(for: NSRange(location: offset, length: 0))
            let next = NSMaxRange(range)
            if next <= offset { break }
            offset = next
            currentLine += 1
        }
        let targetRange = NSRange(location: min(offset, ns.length), length: 0)
        window?.makeFirstResponder(self)
        setSelectedRange(targetRange)
        scrollRangeToVisible(targetRange)
    }

    override var textContainerOrigin: NSPoint {
        NSPoint(x: Self.gutterWidth + 10, y: 10)
    }
}

final class SQLEditorScrollView: NSScrollView {
    override func layout() {
        super.layout()
        syncDocumentSize()
    }

    func syncDocumentSize() {
        guard let editor = documentView as? NSTextView else { return }
        let contentSize = contentView.bounds.size
        guard contentSize.width > 0, contentSize.height > 0 else { return }
        if editor.minSize != contentSize {
            editor.minSize = contentSize
        }
        if editor.frame.width != contentSize.width || editor.frame.height < contentSize.height {
            editor.setFrameSize(NSSize(width: contentSize.width, height: max(editor.frame.height, contentSize.height)))
        }
    }

    override func mouseDown(with event: NSEvent) {
        if let editor = documentView as? NSTextView {
            let pointInEditor = editor.convert(event.locationInWindow, from: nil)
            if !editor.bounds.contains(pointInEditor) {
                window?.makeFirstResponder(editor)
                let end = (editor.string as NSString).length
                editor.setSelectedRange(NSRange(location: end, length: 0))
                return
            }
        }
        super.mouseDown(with: event)
    }
}

private final class SQLCompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let panel: NSPanel
    private let tableView: NSTableView
    private let scrollView: NSScrollView
    private(set) var items: [SQLCompletionItem] = []
    private(set) var replaceRange = NSRange(location: 0, length: 0)
    var onAccept: ((SQLCompletionItem, NSRange) -> Void)?

    var isVisible: Bool { panel.isVisible && !items.isEmpty }

    var selectedItem: SQLCompletionItem? {
        let row = tableView.selectedRow
        return items.indices.contains(row) ? items[row] : items.first
    }

    override init() {
        let contentRect = NSRect(x: 0, y: 0, width: 380, height: 224)
        panel = NSPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = true

        let visual = NSVisualEffectView(frame: contentRect)
        visual.material = .popover
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 10
        visual.layer?.masksToBounds = true
        visual.layer?.borderWidth = 0.5
        visual.layer?.borderColor = NSColor.separatorColor.cgColor

        scrollView = NSScrollView(frame: contentRect)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]

        tableView = NSTableView(frame: scrollView.bounds)
        tableView.style = .inset
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("completion"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        scrollView.documentView = tableView
        visual.addSubview(scrollView)
        panel.contentView = visual

        super.init()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.doubleAction = #selector(rowClicked)
    }

    func show(items: [SQLCompletionItem], replaceRange: NSRange, in editor: NSTextView) {
        guard !items.isEmpty, let window = editor.window, let layoutManager = editor.layoutManager else {
            hide()
            return
        }
        self.items = items
        self.replaceRange = replaceRange
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)

        let visibleRows = min(items.count, 8)
        let rowStep = tableView.rowHeight + tableView.intercellSpacing.height
        let verticalChrome: CGFloat = 18
        let height = CGFloat(visibleRows) * rowStep + verticalChrome
        let width: CGFloat = 380

        // Compute caret screen position
        let charCount = (editor.string as NSString).length
        let loc = max(0, min(replaceRange.location, charCount))
        let glyphIndex = charCount == 0 ? 0 : layoutManager.glyphIndexForCharacter(at: min(loc, max(0, charCount - 1)))
        var caretRect: NSRect
        if charCount == 0 {
            caretRect = NSRect(origin: editor.textContainerOrigin, size: NSSize(width: 2, height: 18))
        } else if loc >= charCount {
            let lineRect = layoutManager.extraLineFragmentRect.height > 0
                ? layoutManager.extraLineFragmentRect
                : layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: editor.textContainer!)
            caretRect = lineRect.offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        } else {
            caretRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: editor.textContainer!)
                .offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        }

        let rectInWindow = editor.convert(caretRect, to: nil)
        let rectOnScreen = window.convertToScreen(rectInWindow)

        var originX = rectOnScreen.minX - 6
        var originY = rectOnScreen.minY - height - 4
        if let screen = window.screen?.visibleFrame {
            if originY < screen.minY {
                originY = rectOnScreen.maxY + 4
            }
            if originX + width > screen.maxX {
                originX = screen.maxX - width - 8
            }
            originX = max(screen.minX + 8, originX)
        }

        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        tableView.sizeLastColumnToFit()
        if !panel.isVisible {
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }
    }

    func hide() {
        items = []
        if let parent = panel.parent {
            parent.removeChildWindow(panel)
        }
        panel.orderOut(nil)
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        let current = max(0, tableView.selectedRow)
        let next = (current + delta + items.count) % items.count
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard items.indices.contains(row) else { return }
        let item = items[row]
        let range = replaceRange
        hide()
        onAccept?(item, range)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        let id = NSUserInterfaceItemIdentifier("SQLCompletionCell")
        let cell: NSTableCellView
        let badge: NSTextField
        let title: NSTextField
        let detail: NSTextField

        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView,
           let b = reused.viewWithTag(1) as? NSTextField,
           let t = reused.viewWithTag(2) as? NSTextField,
           let d = reused.viewWithTag(3) as? NSTextField {
            cell = reused; badge = b; title = t; detail = d
        } else {
            cell = NSTableCellView(frame: .zero)
            cell.identifier = id

            badge = NSTextField(labelWithString: "")
            badge.tag = 1
            badge.alignment = .center
            badge.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 4
            badge.layer?.masksToBounds = true
            badge.translatesAutoresizingMaskIntoConstraints = false

            title = NSTextField(labelWithString: "")
            title.tag = 2
            title.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
            title.lineBreakMode = .byTruncatingTail
            title.translatesAutoresizingMaskIntoConstraints = false
            title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            title.setContentHuggingPriority(.defaultLow, for: .horizontal)

            detail = NSTextField(labelWithString: "")
            detail.tag = 3
            detail.alignment = .right
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            detail.translatesAutoresizingMaskIntoConstraints = false
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detail.setContentHuggingPriority(.required, for: .horizontal)

            cell.addSubview(badge)
            cell.addSubview(title)
            cell.addSubview(detail)

            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                badge.widthAnchor.constraint(equalToConstant: 18),
                badge.heightAnchor.constraint(equalToConstant: 16),

                title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 7),
                title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 10),
                detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                detail.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                detail.widthAnchor.constraint(lessThanOrEqualToConstant: 150)
            ])
        }

        badge.stringValue = item.kind.badge
        let badgeColor: NSColor
        switch item.kind {
        case .keyword: badgeColor = .systemPurple
        case .table: badgeColor = .systemTeal
        case .column: badgeColor = .systemBlue
        case .function: badgeColor = .systemOrange
        case .schema: badgeColor = .secondaryLabelColor
        }
        badge.textColor = badgeColor
        badge.layer?.backgroundColor = badgeColor.withAlphaComponent(0.16).cgColor
        title.stringValue = item.label
        detail.stringValue = item.detail ?? ""
        return cell
    }
}

struct SQLEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    let tabID: String
    let postgres: Bool
    let completionCatalog: SQLCompletionCatalog
    let syntaxErrorLine: Int?
    let jumpToLineRequest: (id: Int, line: Int)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = SQLEditorScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 220))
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
        editor.minSize = NSSize(width: 0, height: 220)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.delegate = context.coordinator
        editor.isEditable = true
        editor.isSelectable = true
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
        editor.errorLine = syntaxErrorLine
        editor.onTriggerCompletion = { [weak coordinator = context.coordinator, weak editor] in
            guard let coordinator, let editor else { return }
            coordinator.triggerCompletion(in: editor, force: true)
        }
        editor.string = text
        applyBaseAttributes(to: editor)
        editor.allowsUndo = true

        scroll.documentView = editor
        scroll.syncDocumentSize()
        context.coordinator.watch(scroll, editor: editor)
        context.coordinator.highlight(editor)
        return scroll
    }

    private func applyBaseAttributes(to editor: NSTextView) {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.textColor
        ]
        editor.typingAttributes = baseAttrs
        guard let storage = editor.textStorage, storage.length > 0 else { return }
        storage.addAttributes(baseAttrs, range: NSRange(location: 0, length: storage.length))
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let dialectChanged = context.coordinator.parent.postgres != postgres
        let tabChanged = context.coordinator.parent.tabID != tabID
        context.coordinator.parent = self
        if let editorScroll = scroll as? SQLEditorScrollView {
            editorScroll.syncDocumentSize()
        }
        if let editor = scroll.documentView as? LineNumberTextView {
            editor.errorLine = syntaxErrorLine
            if !context.coordinator.isUpdatingFromEditor, !editor.hasMarkedText(), editor.string != text {
                context.coordinator.hideCompletion()
                if tabChanged {
                    editor.string = text
                    applyBaseAttributes(to: editor)
                    editor.undoManager?.removeAllActions()
                } else {
                    let fullRange = NSRange(location: 0, length: (editor.string as NSString).length)
                    context.coordinator.isUpdatingFromEditor = true
                    if editor.shouldChangeText(in: fullRange, replacementString: text) {
                        editor.replaceCharacters(in: fullRange, with: text)
                        applyBaseAttributes(to: editor)
                        editor.didChangeText()
                    } else {
                        editor.string = text
                        applyBaseAttributes(to: editor)
                    }
                    context.coordinator.isUpdatingFromEditor = false
                }
                context.coordinator.highlight(editor)
                editor.needsDisplay = true
            } else if dialectChanged {
                context.coordinator.highlight(editor)
            }
            if let jump = jumpToLineRequest, jump.id != context.coordinator.lastJumpID {
                context.coordinator.lastJumpID = jump.id
                editor.jumpToLine(jump.line)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SQLEditor
        var isUpdatingFromEditor = false
        var lastJumpID = 0
        private weak var editor: NSTextView?
        private var tokens: [SQLSyntax.Token] = []
        private var paintedRange = NSRange(location: 0, length: 0)
        private var highlighting: Task<Void, Never>?
        private let completionPopup = SQLCompletionPopup()

        init(_ parent: SQLEditor) {
            self.parent = parent
            super.init()
            completionPopup.onAccept = { [weak self] item, range in
                guard let self, let editor = self.editor else { return }
                self.insertCompletion(item, replaceRange: range, in: editor)
            }
        }

        deinit {
            highlighting?.cancel()
            completionPopup.hide()
            NotificationCenter.default.removeObserver(self)
        }

        func watch(_ scroll: NSScrollView, editor: NSTextView) {
            self.editor = editor
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey),
                                                   name: NSWindow.didResignKeyNotification, object: nil)
        }

        @objc private func viewportChanged() {
            paintVisibleTokens()
            editor?.needsDisplay = true
        }

        @objc private func windowDidResignKey(_ notification: Notification) {
            if let win = notification.object as? NSWindow, win == editor?.window {
                completionPopup.hide()
            }
        }

        func hideCompletion() {
            completionPopup.hide()
        }

        func triggerCompletion(in editor: NSTextView, force: Bool) {
            guard !editor.hasMarkedText() else { completionPopup.hide(); return }
            let sel = editor.selectedRange()
            guard sel.length == 0 else { completionPopup.hide(); return }
            let result = SQLCompletionEngine.suggest(
                sql: editor.string,
                cursorUTF16: sel.location,
                catalog: parent.completionCatalog,
                postgres: parent.postgres,
                forceEmptyPrefix: force
            )
            // Don't pop up if the only match is identical to what's already typed (unless manually triggered)
            if !force, result.items.count == 1,
               let only = result.items.first,
               result.replaceRange.length > 0 {
                let typed = (editor.string as NSString).substring(with: result.replaceRange)
                if typed.caseInsensitiveCompare(only.label) == .orderedSame {
                    completionPopup.hide()
                    return
                }
            }
            if result.items.isEmpty {
                completionPopup.hide()
            } else {
                completionPopup.show(items: result.items, replaceRange: result.replaceRange, in: editor)
            }
        }

        private func insertCompletion(_ item: SQLCompletionItem, replaceRange: NSRange, in editor: NSTextView) {
            let currentLen = (editor.string as NSString).length
            guard replaceRange.location <= currentLen, NSMaxRange(replaceRange) <= currentLen else { return }
            if editor.shouldChangeText(in: replaceRange, replacementString: item.insertText) {
                editor.replaceCharacters(in: replaceRange, with: item.insertText)
                editor.didChangeText()
                let targetCursor = max(0, replaceRange.location + (item.insertText as NSString).length - item.cursorBackOffset)
                editor.setSelectedRange(NSRange(location: targetCursor, length: 0))
            }
            completionPopup.hide()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if completionPopup.isVisible {
                switch commandSelector {
                case #selector(NSResponder.moveDown(_:)):
                    completionPopup.moveSelection(delta: 1)
                    return true
                case #selector(NSResponder.moveUp(_:)):
                    completionPopup.moveSelection(delta: -1)
                    return true
                case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
                    if let item = completionPopup.selectedItem {
                        insertCompletion(item, replaceRange: completionPopup.replaceRange, in: textView)
                        return true
                    }
                case #selector(NSResponder.cancelOperation(_:)):
                    completionPopup.hide()
                    return true
                default:
                    break
                }
            } else if commandSelector == #selector(NSResponder.complete(_:)) {
                triggerCompletion(in: textView, force: true)
                return true
            }
            return false
        }

        func textDidEndEditing(_ notification: Notification) {
            completionPopup.hide()
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            guard !editor.hasMarkedText() else {
                completionPopup.hide()
                return
            }
            highlight(editor)
            isUpdatingFromEditor = true
            defer { isUpdatingFromEditor = false }
            if parent.text != editor.string {
                parent.text = editor.string
            }
            let range = editor.selectedRange()
            if parent.selection != range {
                parent.selection = range
            }
            triggerCompletion(in: editor, force: false)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            guard !editor.hasMarkedText() else { return }
            let range = editor.selectedRange()
            if parent.selection != range {
                parent.selection = range
            }
            if range.length > 0 {
                completionPopup.hide()
            }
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
