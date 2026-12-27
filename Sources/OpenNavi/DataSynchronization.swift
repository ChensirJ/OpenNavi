import Foundation

enum SyncValue: Hashable {
    case null, integer(Int64), real(UInt64), text(Data), blob(Data)

    var size: Int {
        switch self {
        case .text(let bytes), .blob(let bytes): return bytes.count
        default: return 8
        }
    }

    var display: String {
        switch self {
        case .null: return "NULL"
        case .integer(let value): return String(value)
        case .real(let bits): return String(Double(bitPattern: bits))
        case .text(let bytes):
            if bytes.isEmpty { return ui("（空字符串）") }
            return String(decoding: bytes.prefix(4096), as: UTF8.self) + (bytes.count > 4096 ? (AppLanguage.english ? "… (\(bytes.count) bytes)" : "…（\(bytes.count) 字节）") : "")
        case .blob(let bytes): return (AppLanguage.english ? "BLOB (\(bytes.count) bytes) " : "BLOB（\(bytes.count) 字节） ") + bytes.prefix(16).map { String(format: "%02x", $0) }.joined() + (bytes.count > 16 ? "…" : "")
        }
    }
}

struct SyncColumn: Equatable {
    let name: String
    let type: String
    let keyPosition: Int?
    var identity = false
}

struct SyncSnapshot {
    static let rowLimit = 10_000
    static let byteLimit = 32 * 1024 * 1024

    let engine: SchemaSnapshot.Engine
    let table: DatabaseObject
    let columns: [SyncColumn]
    let rows: [[SyncValue]]

    var keyOffsets: [Int] { columns.indices.filter { columns[$0].keyPosition != nil }.sorted {
        (columns[$0].keyPosition ?? 0) < (columns[$1].keyPosition ?? 0)
    } }
}

struct SyncDifference: Identifiable {
    enum Kind: String, CaseIterable { case insert = "新增", update = "修改", delete = "删除" }
    let id: Int
    let kind: Kind
    let source: [SyncValue]?
    let target: [SyncValue]?
    let key: [SyncValue]
}

struct SyncPlan {
    let id = UUID()
    let table: DatabaseObject
    let engine: SchemaSnapshot.Engine
    let columns: [SyncColumn]
    let differences: [SyncDifference]
    let sourceCount: Int
    let targetCount: Int

    static func compare(_ source: SyncSnapshot, _ target: SyncSnapshot) throws -> SyncPlan {
        let sourceFields = Dictionary(uniqueKeysWithValues: source.columns.enumerated().map { ($0.element.name, $0.offset) })
        let rearranged = target.columns.compactMap { sourceFields[$0.name] }
        guard source.engine == target.engine, source.columns.count == target.columns.count,
              rearranged.count == target.columns.count, rearranged.map({ source.columns[$0] }) == target.columns,
              !target.keyOffsets.isEmpty else {
            throw DatabaseError(message: ui("源和目标需要相同的列名、列类型和主键定义。请先完成结构比较。"))
        }
        func key(_ row: [SyncValue]) throws -> [SyncValue] {
            try target.keyOffsets.map { offset in
                let value = row[offset]
                if value == .null { throw DatabaseError(message: ui("表中存在 NULL 主键，无法安全同步。")) }
                if target.engine == .sqlite, case .real(let bits) = value,
                   let integer = Int64(exactly: Double(bitPattern: bits)) { return .integer(integer) }
                if target.engine == .postgres, case .text(let bytes) = value {
                    let type = target.columns[offset].type
                    if type == "numeric" || type.hasPrefix("numeric(") {
                        var numeric = String(decoding: bytes, as: UTF8.self)
                        if numeric.contains(".") {
                            while numeric.last == "0" { numeric.removeLast() }
                            if numeric.last == "." { numeric.removeLast() }
                        }
                        return .text(Data(numeric.utf8))
                    }
                    if ["real", "double precision"].contains(type), let number = Double(String(decoding: bytes, as: UTF8.self)), number == 0 {
                        return .text(Data("0".utf8))
                    }
                }
                return value
            }
        }
        var index: [[SyncValue]: Int] = [:]
        for (position, row) in target.rows.enumerated() {
            guard index.updateValue(position, forKey: try key(row)) == nil else { throw DatabaseError(message: ui("目标存在重复的比较主键。")) }
        }
        var seen: Set<[SyncValue]> = []
        var remaining = Set(target.rows.indices)
        var differences: [SyncDifference] = []
        let primary = Set(target.keyOffsets)
        let nonKeys = target.columns.indices.filter { !primary.contains($0) }
        for row in source.rows {
            let values = rearranged.map { row[$0] }
            let rowKey = try key(values)
            guard seen.insert(rowKey).inserted else { throw DatabaseError(message: ui("源存在重复的比较主键。")) }
            if let position = index[rowKey] {
                remaining.remove(position)
                let old = target.rows[position]
                if nonKeys.contains(where: { values[$0] != old[$0] }) {
                    differences.append(SyncDifference(id: differences.count, kind: .update, source: values, target: old, key: rowKey))
                }
            } else {
                differences.append(SyncDifference(id: differences.count, kind: .insert, source: values, target: nil, key: rowKey))
            }
        }
        for position in remaining.sorted() {
            let row = target.rows[position]
            differences.append(SyncDifference(id: differences.count, kind: .delete, source: nil, target: row, key: try key(row)))
        }
        return SyncPlan(table: target.table, engine: target.engine, columns: target.columns, differences: differences,
                        sourceCount: source.rows.count, targetCount: target.rows.count)
    }

    // Each executor call must use the same transaction and return the actual affected row count.
    func synchronize(_ selected: Set<Int>, execute: (String, [SyncValue]) throws -> Int64) throws -> Int {
        guard selected.allSatisfy(differences.indices.contains) else { throw DatabaseError(message: ui("存在无效的差异选择。")) }
        let names = columns.map { engine == .mysql ? MySQL.identifier($0.name) : Database.identifier($0.name) }
        let keyOffsets = columns.indices.filter { columns[$0].keyPosition != nil }
        let qualified = engine == .mysql ? MySQL.qualified(table) : table.qualifiedName
        let sqlite = engine == .sqlite
        let mysql = engine == .mysql
        // Free rows first, then update or add; constraints still decide whether the batch can commit.
        let selectedRows = differences.filter { selected.contains($0.id) }
        for difference in selectedRows.filter({ $0.kind == .delete }) + selectedRows.filter({ $0.kind != .delete }) {
            var parameters: [SyncValue] = []
            func bind(_ value: SyncValue) -> String {
                parameters.append(value)
                return sqlite || mysql ? "?" : "$\(parameters.count)"
            }
            let action: String
            if difference.kind == .insert, let new = difference.source {
                let placeholders = new.map(bind).joined(separator: ", ")
                let conflictPolicy = sqlite ? " OR ABORT" : ""
                let overrides = columns.contains(where: \.identity) ? " OVERRIDING SYSTEM VALUE" : ""
                let keys = keyOffsets.map { names[$0] }.joined(separator: ", ")
                action = mysql ? "INSERT INTO \(qualified) (\(names.joined(separator: ", "))) VALUES (\(placeholders))" : "INSERT\(conflictPolicy) INTO \(qualified) (\(names.joined(separator: ", ")))\(overrides) VALUES (\(placeholders)) ON CONFLICT (\(keys)) DO NOTHING"
            } else if let old = difference.target {
                let prefix: String
                if difference.kind == .update, let new = difference.source {
                    let changed = columns.indices.filter { columns[$0].keyPosition == nil && new[$0] != old[$0] }
                    let assignments = changed.map { "\(names[$0]) = \(bind(new[$0]))" }.joined(separator: ", ")
                    prefix = "UPDATE\(sqlite ? " OR ABORT" : (mysql ? "" : " ONLY")) \(qualified) SET \(assignments)"
                } else {
                    prefix = "DELETE FROM\(sqlite || mysql ? "" : " ONLY") \(qualified)"
                }
                let keys = keyOffsets.map { "\(names[$0]) = \(bind(old[$0]))" }
                let before = columns.indices.map { offset -> String in
                    let parameter = bind(old[offset])
                    if sqlite { return "\(names[offset]) IS \(parameter)" }
                    if mysql { return "CAST(\(names[offset]) AS BINARY) <=> CAST(\(parameter) AS BINARY)" }
                    return "(\(names[offset])::text COLLATE \"C\") IS NOT DISTINCT FROM \(parameter)::text"
                }
                action = "\(prefix) WHERE \((keys + before).joined(separator: " AND "))"
            } else {
                throw DatabaseError(message: ui("差异缺少行数据。"))
            }
            let affected = try execute(action, parameters)
            guard affected == 1 else {
                throw DatabaseError(message: (AppLanguage.english ? "Target key \(difference.key.map(\.display).joined(separator: ", ")) changed or is not writable. Batch rolled back. Compare again." : "主键 \(difference.key.map(\.display).joined(separator: ", ")) 的目标行在预览后已变化或不可写。整批已回滚，请重新比较。"))
            }
        }
        return selectedRows.count
    }
}
