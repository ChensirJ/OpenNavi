import AppKit
import SwiftUI

struct WorkbenchActionButton: NSViewRepresentable {
    let id: String
    let title: String
    var icon: String? = nil
    var segmentSelected: Bool? = nil
    var enabled = true
    var defaultAction = false
    var cancelAction = false
    var willPress: ((NSWindow?) -> Void)? = nil
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        var willPress: ((NSWindow?) -> Void)?

        init(action: @escaping () -> Void) { self.action = action }

        @objc func press(_ sender: NSButton) {
            willPress?(sender.window)
            action()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: title, target: context.coordinator, action: #selector(Coordinator.press(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(id)
        button.controlSize = .small
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        context.coordinator.willPress = willPress
        button.isEnabled = enabled && context.environment.isEnabled
        button.keyEquivalent = defaultAction ? "\r" : cancelAction ? "\u{1b}" : ""
        button.setAccessibilityLabel(title)
        if let selected = segmentSelected {
            button.title = title
            button.isBordered = false
            button.font = .systemFont(ofSize: 12.5, weight: selected ? .medium : .regular)
            button.setAccessibilitySelected(selected)
        } else if let icon {
            button.title = ""
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.toolTip = title
        } else {
            button.title = title
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = WorkbenchPalette.radius
            button.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(button.isEnabled ? 0.078 : 0.04).cgColor
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        if segmentSelected != nil { return CGSize(width: proposal.width ?? 60, height: WorkbenchPalette.height) }
        let size = nsView.intrinsicContentSize
        if icon == nil { return CGSize(width: size.width + 14, height: WorkbenchPalette.height) }
        return CGSize(width: max(18, size.width), height: max(20, size.height))
    }
}
