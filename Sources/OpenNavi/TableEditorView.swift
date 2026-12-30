import SwiftUI

final class TableEditorState: ObservableObject, Identifiable {
    let id = UUID()
    let snapshot: TableSnapshot
    @Published var selectedRow: Int?
    @Published var changes: [Int: RowChange] = [:]
    @Published var inserts: [[String: GridInsertValue]] = []
    var pending: Int { changes.count + inserts.count }
    @Published var preview = false
    @Published var saving = false
    @Published var error: String?
    @Published var confirmDiscard = false

    init(snapshot: TableSnapshot) {
        self.snapshot = snapshot
        selectedRow = snapshot.rows.indices.first
    }

    func value(row: Int, column: Int) -> String? {
        if case .update(let values) = changes[row] { return values[column] }
        return snapshot.rows[row][column]
    }

    func set(_ value: String?, row: Int, column: Int) {
        changes[row] = snapshot.updatingCell(row: row, column: column, value: value, in: changes[row])
    }

    func caption(for row: Int) -> String {
        snapshot.columns.indices.filter { snapshot.columns[$0].primary }.map { column in
            "\(snapshot.columns[column].name)=\(snapshot.rows[row][column] ?? "NULL")"
        }.joined(separator: ", ")
    }

    @MainActor func commit(using save: @MainActor ([Int: RowChange]) async throws -> Void) async {
        guard !saving, pending > 0 else { return }
        saving = true
        error = nil
        defer { saving = false }
        do { try await save(changes) }
        catch { self.error = (AppLanguage.english ? "Save failed. Edits retained.\n\(error.localizedDescription)" : "未能保存，修改仍保留在编辑器中。\n\(error.localizedDescription)") }
    }
}

struct TableEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: TableEditorState
    let save: @MainActor ([Int: RowChange]) async throws -> Void

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(model.snapshot.object.label, systemImage: "tablecells").font(.title2.bold())
                Spacer()
                if !model.preview {
                    Button(ui("新增行"), systemImage: "plus") { model.inserts.append([:]) }
                        .disabled(model.saving || !model.snapshot.columns.contains(where: \.insertable))
                }
            }
            Text(model.snapshot.truncated ? ui("按主键排序，仅载入前 1,000 行") : (AppLanguage.english ? "\(model.snapshot.rows.count) rows loaded" : "已载入 \(model.snapshot.rows.count) 行"))
                .foregroundStyle(.secondary)
            if model.preview { changePreview } else { editor }
            if let error = model.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button(ui("关闭")) {
                    if model.pending == 0 { dismiss() } else { model.confirmDiscard = true }
                }.disabled(model.saving)
                Spacer()
                Text((AppLanguage.english ? "\(model.pending) pending rows" : "\(model.pending) 行待提交")).foregroundStyle(.secondary)
                if model.preview {
                    Button(ui("返回编辑")) { model.preview = false }.disabled(model.saving)
                    WorkbenchActionButton(id: "table.commit", title: ui("提交事务"), enabled: !model.saving && model.pending > 0, defaultAction: true) { commit() }
                    if model.saving { ProgressView().controlSize(.small) }
                } else {
                    Button(ui("保存"), systemImage: "checkmark") {
                        if model.changes.values.contains(.delete) { model.preview = true } else { commit() }
                    }.buttonStyle(WorkbenchButtonStyle(primary: true)).keyboardShortcut("s").disabled(model.pending == 0 || model.saving)
                    Button(ui("预览变更…")) { model.error = nil; model.preview = true }.disabled(model.pending == 0)
                }
            }
        }.padding(18).frame(width: 940, height: 580)
            .interactiveDismissDisabled()
            .confirmationDialog(ui("放弃尚未提交的变更？"), isPresented: $model.confirmDiscard, titleVisibility: .visible) {
                Button(ui("放弃变更"), role: .destructive) { dismiss() }
                Button(ui("继续编辑"), role: .cancel) {}
            }
    }

    private var editor: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(model.inserts.indices, id: \.self) { index in
                            line(index, added: true).id("new-\(index)")
                        }
                        ForEach(model.snapshot.rows.indices, id: \.self) { index in
                            line(index, added: false)
                        }
                    } header: {
                        HStack(spacing: 0) {
                            Text(ui("行 / 操作")).frame(width: 112)
                            ForEach(model.snapshot.columns.indices, id: \.self) { i in
                                let col = model.snapshot.columns[i]
                                Text((col.primary ? "🔑 " : "") + col.name).lineLimit(1).frame(width: 184, alignment: .leading)
                            }
                        }.font(.headline).frame(height: 34).background(Color(nsColor: .controlBackgroundColor))
                    }
                }
            }
            .onChange(of: model.inserts.count) { old, count in
                if count > old { proxy.scrollTo("new-\(count-1)", anchor: .leading) }
            }
        }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
         .disabled(model.saving)
    }

    private func line(_ row: Int, added: Bool) -> some View {
        let deleted = !added && model.changes[row] == .delete
        return HStack(spacing: 0) {
            HStack {
                Text(added ? "+\(row+1)" : "\(row+1)").monospacedDigit()
                if !added && model.changes[row] != nil {
                    Button(ui("撤销"), systemImage: "arrow.uturn.backward") { model.changes[row] = nil }
                }
                if !deleted {
                    Button(ui("删除"), systemImage: "trash", role: .destructive) {
                        if added { model.inserts.remove(at: row) } else { model.changes[row] = .delete }
                    }
                }
            }.labelStyle(.iconOnly).buttonStyle(.borderless).frame(width: 112)
            ForEach(model.snapshot.columns.indices, id: \.self) { i in
                field(row, i, added: added).disabled(deleted).frame(width: 176).padding(.trailing, 8)
            }
        }.frame(height: 34)
        .background(deleted ? Color.red.opacity(0.14) : added ? Color.green.opacity(0.14) : model.changes[row] != nil ? Color.accentColor.opacity(0.1) : Color(nsColor: .alternatingContentBackgroundColors[row % 2]))
    }

    @ViewBuilder private func field(_ row: Int, _ index: Int, added: Bool) -> some View {
        let col = model.snapshot.columns[index]
        let entry = added && model.inserts.indices.contains(row) ? model.inserts[row][col.name] : nil
        let value = added ? entry?.parameter : model.value(row: row, column: index)
        let hint = added && entry == nil ? ui("默认值") : "NULL"
        if added ? col.insertable : model.snapshot.canEditCell(row: row, column: index) {
            HStack(spacing: 2) {
                TextField(hint, text: Binding(get: { value ?? "" }, set: { text in
                    if added {
                        if model.inserts.indices.contains(row) { model.inserts[row][col.name] = .text(text) }
                    } else { model.set(text, row: row, column: index) }
                }))
                WorkbenchPopoverMenu(width: 140, showChevron: false, plainTrigger: true, items: [
                    WorkbenchPopoverItem(ui("设为 NULL")) {
                        if added { model.inserts[row][col.name] = .null }
                        else { model.set(nil, row: row, column: index) }
                    }
                ] + (added ? [WorkbenchPopoverItem(ui("使用默认值")) { model.inserts[row][col.name] = nil }] : [])) {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                }
                .fixedSize()
            }
        } else { Text(value ?? hint).lineLimit(1).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
    }

    private var changePreview: some View {
        List {
            ForEach(model.inserts.indices, id: \.self) { i in
                Section((AppLanguage.english ? "New row \(i+1)" : "新增第 \(i+1) 行")) {
                    Text(model.inserts[i].keys.sorted().map { "\($0)：\(display(model.inserts[i][$0]?.parameter))" }.joined(separator: " · ") + ui("（其他列使用默认值）"))
                }
            }
            ForEach(model.changes.keys.sorted(), id: \.self) { row in
                Section(model.caption(for: row)) {
                    switch model.changes[row] {
                    case .delete:
                        Label(ui("删除整行"), systemImage: "trash").foregroundStyle(.red)
                        ForEach(model.snapshot.columns.indices, id: \.self) { column in
                            Text("\(model.snapshot.columns[column].name)：\(display(model.snapshot.rows[row][column]))")
                                .textSelection(.enabled)
                        }
                    case .update(let values):
                        ForEach(model.snapshot.changedColumns(row: row, values: values), id: \.self) { column in
                            VStack(alignment: .leading) {
                                Text(model.snapshot.columns[column].name).fontWeight(.semibold)
                                Text((AppLanguage.english ? "Before: \(display(model.snapshot.rows[row][column]))" : "原值：\(display(model.snapshot.rows[row][column]))"))
                                Text((AppLanguage.english ? "After: \(display(values[column]))" : "新值：\(display(values[column]))"))
                            }.textSelection(.enabled)
                        }
                    case nil: EmptyView()
                    }
                }
            }
        }
    }

    private func display(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return value.isEmpty ? ui("（空字符串）") : value
    }

    private func commit() {
        Task { await model.commit(using: save) }
    }
}

struct RecordField: View {
    let name: String
    let primary: Bool
    let editable: Bool
    let initialValue: String?
    @Binding var value: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(name, systemImage: primary ? "key" : "textformat").font(.caption)
            HStack {
                if editable {
                    TextField(ui("值"), text: Binding(get: { value ?? "" }, set: { value = $0 }), axis: .vertical)
                        .lineLimit(1...5).disabled(value == nil)
                        .accessibilityLabel(name)
                    Toggle("NULL", isOn: Binding(get: { value == nil }, set: { value = $0 ? nil : (initialValue ?? "") }))
                        .toggleStyle(.checkbox).accessibilityLabel((AppLanguage.english ? "\(name): Set NULL" : "\(name)：设为 NULL"))
                } else {
                    Text(value ?? "NULL").textSelection(.enabled)
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
