import SwiftUI

// Explicit surfaces keep the key window and inactive windows visually consistent.
enum WorkbenchPalette {
    static let canvas = Color(nsColor: .textBackgroundColor)
    static let fill = Color.primary.opacity(0.078)
    static let selection = Color.primary.opacity(0.145)
    static let radius: CGFloat = 6
    static let height: CGFloat = 23
}

struct WorkbenchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.colorSchemeContrast) private var contrast
    var menu = false
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        let compact = size == .small || size == .mini
        return HStack(spacing: 5) {
            configuration.label
            if menu {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .font(.system(size: compact ? 11.5 : 12.5, weight: primary ? .medium : .regular))
        .lineLimit(1)
        .padding(.horizontal, compact ? 7 : 9)
        .frame(minHeight: compact ? 21 : WorkbenchPalette.height)
        .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
        .background(WorkbenchPalette.fill, in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
        .background(Color.primary.opacity(configuration.isPressed ? 0.13 : 0), in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: WorkbenchPalette.radius).stroke(.secondary, lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.46)
    }
}

struct WorkbenchMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(WorkbenchButtonStyle(menu: true))
    }
}

struct WorkbenchTextFieldStyle: TextFieldStyle {
    @Environment(\.isEnabled) private var enabled

    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(Color.primary.opacity(enabled ? 0.055 : 0.03), in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
            .overlay(
                RoundedRectangle(cornerRadius: WorkbenchPalette.radius)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .opacity(enabled ? 1 : 0.6)
    }
}

struct WorkbenchCheckboxStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(configuration.isOn ? Color.accentColor : Color.primary.opacity(0.04))
                        .frame(width: 15, height: 15)
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(configuration.isOn ? Color.accentColor : Color.primary.opacity(0.24), lineWidth: 1)
                        .frame(width: 15, height: 15)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                }
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
    }
}

struct WorkbenchGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            configuration.content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.028), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }
}

struct WorkbenchField: View {
    let title: String
    let prompt: String
    @Binding var text: String

    init(_ title: String, text: Binding<String>, prompt: String = "") {
        self.title = title
        self._text = text
        self.prompt = prompt
    }

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, prompt: prompt.isEmpty ? nil : Text(prompt))
                .labelsHidden()
        }
    }
}

struct WorkbenchSecureField: View {
    let title: String
    @Binding var text: String

    init(_ title: String, text: Binding<String>) {
        self.title = title
        self._text = text
    }

    var body: some View {
        LabeledContent(title) {
            SecureField(title, text: $text)
                .labelsHidden()
        }
    }
}

struct WorkbenchPopoverItem: Identifiable {
    let id = UUID()
    let title: String
    let icon: String?
    let role: ButtonRole?
    let disabled: Bool
    let isDivider: Bool
    let action: () -> Void

    init(_ title: String, icon: String? = nil, role: ButtonRole? = nil, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.role = role
        self.disabled = disabled
        self.isDivider = false
        self.action = action
    }

    static var divider: WorkbenchPopoverItem {
        WorkbenchPopoverItem(isDivider: true)
    }

    private init(isDivider: Bool) {
        self.title = ""
        self.icon = nil
        self.role = nil
        self.disabled = true
        self.isDivider = isDivider
        self.action = {}
    }
}

struct WorkbenchPopoverMenu<LabelView: View>: View {
    @State private var isPresented = false
    let width: CGFloat
    let items: [WorkbenchPopoverItem]
    let label: LabelView
    var showChevron: Bool = true
    var plainTrigger: Bool = false

    init(width: CGFloat = 190, showChevron: Bool = true, plainTrigger: Bool = false, items: [WorkbenchPopoverItem], @ViewBuilder label: () -> LabelView) {
        self.width = width
        self.showChevron = showChevron
        self.plainTrigger = plainTrigger
        self.items = items
        self.label = label()
    }

    var body: some View {
        Group {
            if plainTrigger {
                Button { isPresented.toggle() } label: { label }
                    .buttonStyle(.plain)
            } else {
                Button { isPresented.toggle() } label: { label }
                    .buttonStyle(WorkbenchButtonStyle(menu: showChevron))
            }
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        if item.isDivider {
                            Divider().padding(.vertical, 3)
                        } else {
                            Button {
                                isPresented = false
                                item.action()
                            } label: {
                                HStack(spacing: 8) {
                                    if let icon = item.icon {
                                        Image(systemName: icon)
                                            .font(.system(size: 12))
                                            .foregroundStyle(item.disabled ? Color.secondary.opacity(0.4) : (item.role == .destructive ? Color.red : Color.secondary))
                                            .frame(width: 15)
                                    }
                                    Text(item.title)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(item.disabled ? Color.secondary.opacity(0.4) : (item.role == .destructive ? Color.red : Color.primary))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(item.disabled)
                        }
                    }
                }
                .padding(6)
            }
            .frame(minWidth: width, maxWidth: max(width, 260), maxHeight: 300)
            .background(WorkbenchPalette.canvas)
        }
    }
}

extension View {
    func workbenchTheme() -> some View {
        buttonStyle(WorkbenchButtonStyle())
            .menuStyle(WorkbenchMenuStyle())
            .textFieldStyle(WorkbenchTextFieldStyle())
            .toggleStyle(WorkbenchCheckboxStyle())
            .groupBoxStyle(WorkbenchGroupBoxStyle())
            .background(WorkbenchPalette.canvas)
    }
}

// Use a native menu for navigation, type-ahead and check marks, but draw its
// trigger ourselves rather than using the accent-colored popup bezel.
struct WorkbenchChoice<Value: Hashable, Content: View, Display: View>: View {
    let title: String
    @Binding var selection: Value
    let showTitle: Bool
    let content: Content
    let display: Display

    init(_ title: String, selection: Binding<Value>, showTitle: Bool = true,
         @ViewBuilder display: () -> Display, @ViewBuilder content: () -> Content) {
        self.title = title
        _selection = selection
        self.showTitle = showTitle
        self.content = content()
        self.display = display()
    }

    private var trigger: some View {
        Menu {
            Picker(title, selection: $selection) { content }.pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                display.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(WorkbenchButtonStyle())
        .accessibilityLabel(title)
    }

    var body: some View {
        if showTitle && !title.isEmpty {
            LabeledContent(title) { trigger }
        } else { trigger }
    }
}

struct WorkbenchSegments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let items: [Value]
    let name: (Value) -> String
    let id: String

    init(_ title: String, selection: Binding<Value>, items: [Value], id: String = "segment", name: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.items = items
        self.id = id
        self.name = name
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element) { index, value in
                WorkbenchActionButton(id: "\(id).\(index)", title: name(value), segmentSelected: selection == value) {
                    selection = value
                }
                .frame(maxWidth: .infinity, minHeight: WorkbenchPalette.height)
                .background(selection == value ? WorkbenchPalette.selection : Color.clear,
                            in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
                .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .frame(height: WorkbenchPalette.height)
        .background(WorkbenchPalette.fill, in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}
