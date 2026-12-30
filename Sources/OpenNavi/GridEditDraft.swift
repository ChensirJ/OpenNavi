import SwiftUI

struct GridEditDraft {
    struct RowKey: Hashable {
        // PostgreSQL can distinguish text keys that Swift String equality treats as equivalent.
        private let components: [Data]

        init?(columns: [EditColumn], values: [String?]) {
            guard columns.count == values.count else { return nil }
            let keys = columns.indices.filter { columns[$0].primary }
            guard !keys.isEmpty else { return nil }
            let components = keys.compactMap { values[$0].map { Data($0.utf8) } }
            guard components.count == keys.count else { return nil }
            self.components = components
        }
    }

    enum Row: Hashable {
        case existing(RowKey)
        case insert(Int)
    }

    struct Cell: Equatable {
        let row: Row
        let column: Int

        var insertIndex: Int? {
            if case .insert(let index) = row { return index }
            return nil
        }
    }

    let table: DatabaseObject
    let columns: [EditColumn]
    private var snapshots: [Row: TableSnapshot] = [:]
    private var snapshotOrder: [Row] = []
    private(set) var changes: [Row: RowChange] = [:]
    private(set) var inserts: [[String: GridInsertValue]] = []
    private(set) var active: Cell?
    var saving = false
    var error: String?

    init(cell: Cell, snapshot: TableSnapshot) {
        table = snapshot.object
        columns = snapshot.columns
        active = cell
        snapshots[cell.row] = snapshot
        snapshotOrder.append(cell.row)
    }

    init(table: DatabaseObject, columns: [EditColumn]) {
        self.table = table
        self.columns = columns
        appendInsert()
    }

    var hasChanges: Bool { !changes.isEmpty || !inserts.isEmpty }
    var canSetActiveValue: Bool {
        guard let active else { return false }
        return active.insertIndex == nil || columns[active.column].insertable
    }

    mutating func endCellEditing() { active = nil }

    var changedCellCount: Int {
        changes.reduce(0) { count, entry in
            guard case .update(let values) = entry.value, let original = snapshots[entry.key] else { return count }
            return count + original.changedColumns(row: 0, values: values).count
        }
    }

    mutating func select(_ cell: Cell) -> Bool {
        if let index = cell.insertIndex {
            guard inserts.indices.contains(index), columns.indices.contains(cell.column), columns[cell.column].insertable else { return false }
        } else {
            guard snapshots[cell.row]?.canEditCell(row: 0, column: cell.column) == true else { return false }
        }
        active = cell
        return true
    }

    mutating func add(_ cell: Cell, snapshot: TableSnapshot) throws {
        guard snapshot.object == table, snapshot.columns == columns else {
            throw DatabaseError(message: ui("表结构或编辑权限已变化。请取消本批草稿后重新打开表。"))
        }
        snapshots[cell.row] = snapshot
        snapshotOrder.append(cell.row)
        active = cell
    }

    func value(at cell: Cell) -> String? {
        if let index = cell.insertIndex { return insertValue(row: index, column: cell.column)?.parameter }
        if case .update(let values) = changes[cell.row] { return values[cell.column] }
        return originalValue(at: cell)
    }

    func originalValue(at cell: Cell) -> String? { snapshots[cell.row]?.rows[0][cell.column] }

    func insertValue(row: Int, column: Int) -> GridInsertValue? { inserts[row][columns[column].name] }

    mutating func appendInsert() {
        active = columns.firstIndex(where: \.insertable).map { Cell(row: .insert(inserts.count), column: $0) }
        inserts.append([:])
    }

    mutating func setActiveDefault() {
        guard !saving, let active, let index = active.insertIndex, canSetActiveValue else { return }
        inserts[index].removeValue(forKey: columns[active.column].name)
    }

    func isChanged(_ cell: Cell) -> Bool {
        guard case .update(let values) = changes[cell.row], let original = snapshots[cell.row] else { return false }
        return original.changedColumns(row: 0, values: values).contains(cell.column)
    }

    mutating func setActiveValue(_ value: String?) {
        guard !saving, let active, canSetActiveValue else { return }
        if let index = active.insertIndex {
            inserts[index][columns[active.column].name] = value.map(GridInsertValue.text) ?? .null
        } else if let snapshot = snapshots[active.row] {
            changes[active.row] = snapshot.updatingCell(row: 0, column: active.column, value: value, in: changes[active.row])
        }
    }

    func transactionUpdates() -> (TableSnapshot, [Int: RowChange])? {
        guard !changes.isEmpty else { return nil }
        let orderedRows = snapshotOrder.filter { changes[$0] != nil }
        let combined = TableSnapshot(object: table, columns: columns,
                                     rows: orderedRows.map { snapshots[$0]!.rows[0] }, sqliteTokens: nil, truncated: false)
        let updates = Dictionary(uniqueKeysWithValues: orderedRows.enumerated().compactMap { offset, row in
            changes[row].map { (offset, $0) }
        })
        return (combined, updates)
    }
}

struct GridCellInput: View {
    @Binding var value: String
    let columnName: String
    let saving: Bool
    var placeholder = "NULL"
    var onTab: ((Int) -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $value)
            .textFieldStyle(.plain)
            .font(.system(.body, design: .monospaced))
            .accessibilityLabel((AppLanguage.english ? "Edit \(columnName)" : "编辑 \(columnName)"))
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.tab]) { press in
                if let onTab {
                    onTab(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                return .ignored
            }
            .disabled(saving)
    }
}

struct GridEditBar: View {
    let draft: GridEditDraft
    let setNull: () -> Void
    let setDefault: () -> Void
    let addRow: (() -> Void)?
    let save: () -> Void
    let discard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let active = draft.active {
                    if let index = active.insertIndex {
                        Label((AppLanguage.english ? "New row \(index + 1)" : "新增第 \(index + 1) 行"), systemImage: "plus.square")
                    } else {
                        Label((AppLanguage.english ? "Edit \(draft.columns[active.column].name)" : "编辑 \(draft.columns[active.column].name)"), systemImage: "pencil")
                    }
                } else {
                    Label(ui("跨页草稿"), systemImage: "square.stack")
                }
                Text((AppLanguage.english ? "\(draft.changes.count) rows / \(draft.changedCellCount) cells edited · \(draft.inserts.count) added" : "修改 \(draft.changes.count) 行 / \(draft.changedCellCount) 格 · 新增 \(draft.inserts.count) 行"))
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if draft.saving { ProgressView().controlSize(.small) }
                if let addRow {
                    WorkbenchActionButton(id: "grid.insert.add", title: ui("新增行"), enabled: !draft.saving, action: addRow)
                }
                if draft.active?.insertIndex != nil {
                    WorkbenchActionButton(id: "grid.insert.default", title: ui("用默认值"), enabled: !draft.saving && draft.canSetActiveValue, action: setDefault)
                }
                WorkbenchActionButton(id: "grid.set-null", title: ui("设为 NULL"), enabled: !draft.saving && draft.canSetActiveValue, action: setNull)
                WorkbenchActionButton(id: "grid.discard", title: ui("取消全部"), enabled: !draft.saving, cancelAction: true, action: discard)
                WorkbenchActionButton(id: "grid.commit", title: ui("提交全部"), enabled: !draft.saving && draft.hasChanges, action: save)
            }.fixedSize()
            }
            if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .font(.callout)
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
