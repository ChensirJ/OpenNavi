import SwiftUI

struct ColumnFilterPanel: View {
    @Binding var draft: Postgres.ColumnFilter
    let columns: [String]
    let busy: Bool
    let error: String?
    let cancel: () -> Void
    let apply: () -> Void

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(ui("按列筛选"), systemImage: "line.3.horizontal.decrease.circle").font(.headline)
            ScrollView {
                FilterGroupEditor(group: $draft, columns: columns, depth: 1,
                                  canAdd: draft.itemCount < Postgres.ColumnFilter.maximumItems)
                    .padding(2)
            }.frame(height: CGFloat(min(draft.itemCount + 2, 7)) * 32)
            if draft.allConditions.isEmpty {
                Text(ui("没有列条件。应用后仍保留整表搜索和排序；空组会被忽略。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button(ui("清空条件")) { draft = Postgres.ColumnFilter() }.disabled(draft.itemCount == 0)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(ui("取消"), action: cancel).keyboardShortcut(.cancelAction)
                WorkbenchActionButton(id: "column-filter.apply", title: ui("应用条件"), defaultAction: true, action: apply)
            }
        }
        .disabled(busy)
        .padding(16)
        .frame(width: 590)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 12)
        .accessibilityAddTraits(.isModal)
    }
}

private struct FilterGroupEditor: View {
    @Binding var group: Postgres.ColumnFilter
    let columns: [String]
    let depth: Int
    let canAdd: Bool
    var remove: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(depth == 1 ? ui("组合") : ui("条件组"), systemImage: "rectangle.3.group")
                WorkbenchChoice(ui("组合方式"), selection: $group.match, showTitle: false, display: { Text(ui(group.match.rawValue)) }) {
                    ForEach(Postgres.ColumnFilter.Match.allCases, id: \.self) { Text(ui($0.rawValue)).tag($0) }
                }.labelsHidden().fixedSize()
                Spacer()
                WorkbenchActionButton(id: "column-filter.condition.add.\(group.id)", title: ui("添加条件"), enabled: canAdd && !columns.isEmpty) {
                    if let column = columns.first { group.conditions.append(.init(column: column)) }
                }
                if depth < Postgres.ColumnFilter.maximumDepth {
                    WorkbenchActionButton(id: "column-filter.group.add.\(group.id)", title: ui("添加条件组"), enabled: canAdd && !columns.isEmpty) {
                        group.groups.append(Postgres.ColumnFilter())
                    }
                }
                if let remove {
                    Button(ui("移除条件组"), systemImage: "minus.circle", action: remove).labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            ForEach($group.conditions) { $condition in
                HStack {
                    WorkbenchChoice(ui("列"), selection: $condition.column, showTitle: false, display: { Text(condition.column) }) {
                        ForEach(columns, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(width: 145)
                    WorkbenchChoice(ui("比较方式"), selection: $condition.comparison, showTitle: false, display: { Text(ui(condition.comparison.rawValue)) }) {
                        ForEach(Postgres.ColumnFilter.Condition.Comparison.allCases, id: \.self) { Text(ui($0.rawValue)).tag($0) }
                    }.labelsHidden().frame(width: AppLanguage.english ? 138 : 110)
                    if condition.comparison.needsValue {
                        TextField(ui("值"), text: $condition.value).textFieldStyle(.roundedBorder)
                    } else {
                        Text(ui("无需输入值")).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button(ui("移除此条件"), systemImage: "minus.circle") {
                        let id = condition.id
                        group.conditions.removeAll { $0.id == id }
                    }.labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            ForEach($group.groups) { $child in
                FilterGroupEditor(group: $child, columns: columns, depth: depth + 1, canAdd: canAdd) {
                    let id = child.id
                    group.groups.removeAll { $0.id == id }
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 7)
            }
        }
    }
}
