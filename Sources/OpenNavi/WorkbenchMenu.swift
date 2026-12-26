import AppKit
import SwiftUI

enum WorkbenchCommand: String, CaseIterable {
    case openSQLite, connect, disconnect, backup, run, export, nextTab

    var title: String {
        switch self {
        case .openSQLite: ui("管理 SQLite 文件…")
        case .connect: ui("连接管理…")
        case .disconnect: ui("断开当前会话")
        case .backup: ui("备份中心…")
        case .run: ui("运行 SQL")
        case .export: ui("导出 CSV…")
        case .nextTab: ui("下一个查询标签")
        }
    }

    var icon: String {
        switch self {
        case .openSQLite: "folder"
        case .connect: "server.rack"
        case .disconnect: "xmark.circle"
        case .backup: "externaldrive"
        case .run: "play.fill"
        case .export: "square.and.arrow.up"
        case .nextTab: "rectangle.on.rectangle"
        }
    }

    var key: Character {
        switch self {
        case .openSQLite: "o"
        case .connect: "l"
        case .disconnect: "d"
        case .backup: "b"
        case .run: "\r"
        case .export: "e"
        case .nextTab: "]"
        }
    }

    var modifiers: EventModifiers {
        switch self {
        case .openSQLite, .run: .command
        case .backup, .nextTab: [.command, .shift]
        case .connect, .disconnect, .export: [.command, .option]
        }
    }

    var appKitModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        return flags
    }
}

struct WorkbenchCommandContext {
    let enabled: (WorkbenchCommand) -> Bool
    let perform: (WorkbenchCommand) -> Void
}

struct WorkbenchMenuButton: NSViewRepresentable {
    let label: String
    let icon: String
    let commands: [WorkbenchCommand]
    let context: WorkbenchCommandContext

    final class Control: NSButton {
        weak var commandsCoordinator: Coordinator?

        func commandMenu() -> NSMenu? { commandsCoordinator?.menu(for: window) }
    }

    private final class WindowMenu: NSMenu {
        weak var owner: NSWindow?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if let owner, event.windowNumber > 0, event.windowNumber != owner.windowNumber { return false }
            return super.performKeyEquivalent(with: event)
        }
    }

    final class Coordinator: NSObject {
        var context: WorkbenchCommandContext
        var commands: [WorkbenchCommand]

        init(context: WorkbenchCommandContext, commands: [WorkbenchCommand]) {
            self.context = context
            self.commands = commands
        }

        func menu(for window: NSWindow? = nil) -> NSMenu {
            let menu = WindowMenu()
            menu.owner = window
            menu.autoenablesItems = false
            for command in commands {
                let item = NSMenuItem(title: command.title, action: #selector(invoke(_:)), keyEquivalent: String(command.key))
                item.identifier = NSUserInterfaceItemIdentifier(command.rawValue)
                item.image = NSImage(systemSymbolName: command.icon, accessibilityDescription: nil)
                item.keyEquivalentModifierMask = command.appKitModifiers
                item.target = self
                item.isEnabled = context.enabled(command)
                menu.addItem(item)
            }
            return menu
        }

        @objc private func invoke(_ item: NSMenuItem) {
            guard let id = item.identifier?.rawValue, let command = WorkbenchCommand(rawValue: id), context.enabled(command) else { return }
            context.perform(command)
        }

        @objc func show(_ sender: Control) {
            sender.commandMenu()?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(context: context, commands: commands) }

    func makeNSView(context: Context) -> NSButton {
        let button = Control(frame: .zero)
        button.title = ""
        button.identifier = NSUserInterfaceItemIdentifier(label)
        button.commandsCoordinator = context.coordinator
        button.target = context.coordinator
        button.action = #selector(Coordinator.show(_:))
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.contentTintColor = .labelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.controlSize = .small
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.context = self.context
        button.isEnabled = context.environment.isEnabled && commands.contains(where: self.context.enabled)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

private struct WorkbenchCommandKey: FocusedValueKey {
    typealias Value = WorkbenchCommandContext
}

extension FocusedValues {
    var workbenchCommands: WorkbenchCommandContext? {
        get { self[WorkbenchCommandKey.self] }
        set { self[WorkbenchCommandKey.self] = newValue }
    }
}

struct WorkbenchCommands: Commands {
    @FocusedValue(\.workbenchCommands) private var context

    static let connection: [WorkbenchCommand] = [.connect, .openSQLite]
    static let session: [WorkbenchCommand] = [.disconnect]
    static let backup: [WorkbenchCommand] = [.backup]
    static let query: [WorkbenchCommand] = [.run, .export, .nextTab]

    var body: some Commands {
        CommandMenu(ui("连接")) { items(Self.connection) }
        CommandMenu(ui("查询")) { items(Self.query) }
        CommandMenu(ui("会话")) { items(Self.session) }
        CommandMenu(ui("备份")) { items(Self.backup) }
    }

    private func items(_ commands: [WorkbenchCommand]) -> some View {
        ForEach(commands, id: \.self) { command in
            Button(command.title, systemImage: command.icon) { context?.perform(command) }
                .keyboardShortcut(KeyEquivalent(command.key), modifiers: command.modifiers)
                .disabled(context?.enabled(command) != true)
        }
    }
}
