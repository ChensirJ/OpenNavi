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

extension View {
    func workbenchTheme() -> some View {
        buttonStyle(WorkbenchButtonStyle())
            .menuStyle(WorkbenchMenuStyle())
            .textFieldStyle(.roundedBorder)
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
