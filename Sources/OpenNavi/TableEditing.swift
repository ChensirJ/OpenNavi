import Foundation

extension DatabaseObject {
    var tablePreviewSQL: String { "SELECT * FROM \(qualifiedName) LIMIT 1001;" }
}

struct EditColumn: Equatable {
    let name: String
    let primary: Bool
    let editable: Bool
    var insertable = false
    var hasInsertPrivilege = false
}

enum GridInsertValue: Equatable {
    case null
    case text(String)

    var parameter: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}

struct TableSnapshot {
    let object: DatabaseObject
    let columns: [EditColumn]
    let rows: [[String?]]
    let sqliteTokens: [[String?]]?
    let truncated: Bool

    var canEdit: Bool { columns.contains(where: \.primary) }

    func canEditCell(row: Int, column: Int) -> Bool {
        columns[column].editable && !columns[column].primary &&
        sqliteTokens?[row][column]?.hasPrefix("blob:") != true
    }

    func changedColumns(row: Int, values: [String?]) -> [Int] {
        columns.indices.filter { offset in
            switch (rows[row][offset], values[offset]) {
            case (nil, nil): return false
            case (.some(let original), .some(let edited)): return !original.utf8.elementsEqual(edited.utf8)
            default: return true
            }
        }
    }

    func updatingCell(row: Int, column: Int, value: String?, in change: RowChange?) -> RowChange? {
        var values = rows[row]
        if case .update(let current) = change { values = current }
        values[column] = value
        return changedColumns(row: row, values: values).isEmpty ? nil : .update(values)
    }
}

enum RowChange: Equatable {
    case update([String?])
    case delete
}

enum TableEditing {
    enum Dialect { case sqlite, postgres, mysql }

    static func sqliteToken(_ identifier: String) -> String {
        "(CASE typeof(\(identifier)) WHEN 'null' THEN NULL WHEN 'real' THEN 'real:' || printf('%!.26g', \(identifier)) ELSE typeof(\(identifier)) || ':' || hex(\(identifier)) END)"
    }

    static func apply(_ changes: [Int: RowChange], to snapshot: TableSnapshot, dialect: Dialect,
                      execute: (String, [String?]) throws -> Int64) throws -> Int {
        guard snapshot.canEdit else { throw DatabaseError(message: ui("此表没有主键，不能编辑。")) }
        let quote = dialect == .mysql ? MySQL.identifier : Database.identifier
        let target = dialect == .mysql ? MySQL.qualified(snapshot.object) : snapshot.object.qualifiedName
        var saved = 0
        for index in changes.keys.sorted() {
            guard snapshot.rows.indices.contains(index), let change = changes[index] else {
                throw DatabaseError(message: ui("找不到要保存的原始行。"))
            }
            let original = snapshot.rows[index]
            guard snapshot.columns.indices.allSatisfy({ !snapshot.columns[$0].primary || original[$0] != nil }) else {
                throw DatabaseError(message: (AppLanguage.english ? "Row \(index + 1) has NULL in its primary key. Cannot save." : "第 \(index + 1) 行的主键包含 NULL，不能保存。"))
            }
            var parameters: [String?] = []
            func bind(_ value: String?) -> String {
                parameters.append(value)
                return dialect == .postgres ? "$\(parameters.count)" : "?"
            }
            let action: String
            switch change {
            case .update(let values):
                guard values.count == original.count else { throw DatabaseError(message: ui("行的列数已变化。")) }
                let changed = snapshot.changedColumns(row: index, values: values)
                guard !changed.isEmpty else { continue }
                guard changed.allSatisfy({ snapshot.canEditCell(row: index, column: $0) }) else {
                    throw DatabaseError(message: ui("主键、生成列和二进制列不能在表格中修改。"))
                }
                let assignments = changed.map { "\(quote(snapshot.columns[$0].name)) = \(bind(values[$0]))" }
                action = "UPDATE \(target) SET \(assignments.joined(separator: ", "))"
            case .delete:
                action = "DELETE FROM \(target)"
            }
            let keys = snapshot.columns.indices.filter { snapshot.columns[$0].primary }.compactMap { offset -> String? in
                let name = quote(snapshot.columns[offset].name)
                if dialect == .postgres || dialect == .mysql { return "\(name) = \(bind(original[offset]))" }
                if let token = snapshot.sqliteTokens?[index][offset], token.hasPrefix("integer:") || token.hasPrefix("text:") {
                    return "\(name) = \(bind(original[offset]))"
                }
                return nil
            }
            let predicates = snapshot.columns.indices.map { offset in
                let name = quote(snapshot.columns[offset].name)
                let value = dialect == .sqlite ? snapshot.sqliteTokens?[index][offset] : original[offset]
                let parameter = bind(value)
                if dialect == .postgres {
                    return "(\(name)::text COLLATE \"C\") IS NOT DISTINCT FROM \(parameter)::text"
                }
                if dialect == .mysql { return "(CAST(\(name) AS BINARY) <=> CAST(\(parameter) AS BINARY))" }
                return "\(sqliteToken(name)) COLLATE BINARY IS \(parameter)"
            }
            let count = try execute(action + " WHERE " + (keys + predicates).joined(separator: " AND "), parameters)
            guard count == 1 else {
                throw DatabaseError(message: (AppLanguage.english ? "Conflict in row \(index + 1): changed, deleted or not writable. Batch rolled back. Reload the table." : "第 \(index + 1) 行发生冲突：原始行已变更、删除或不可写。整批保存已撤销，请重新加载。"))
            }
            saved += 1
        }
        return saved
    }
}

extension TableEditing {
    static func insert(_ rows: [[String: GridInsertValue]], table: DatabaseObject, mysql: Bool,
                       execute: (String, [String?]) throws -> Int64) throws -> Int {
        let target = mysql ? MySQL.qualified(table) : table.qualifiedName
        let quote = mysql ? MySQL.identifier : Database.identifier
        for row in rows {
            let keys = row.keys.sorted()
            let columns = keys.map(quote).joined(separator: ", ")
            let params = Array(repeating: "?", count: keys.count).joined(separator: ", ")
            let clause = keys.isEmpty && !mysql ? "DEFAULT VALUES" : "(\(columns)) VALUES (\(params))"
            guard try execute("INSERT INTO \(target) \(clause)", keys.map { row[$0]?.parameter }) == 1 else {
                throw DatabaseError(message: ui("新增行未写入，事务已取消。"))
            }
        }
        return rows.count
    }
}
