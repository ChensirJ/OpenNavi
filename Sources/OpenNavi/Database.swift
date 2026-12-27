import Foundation
import SQLite3

enum OpenNaviStorage {
    static func location(_ component: String, under support: URL = .applicationSupportDirectory) -> URL {
        let current = support.appendingPathComponent("OpenNavi", isDirectory: true).appendingPathComponent(component)
        let legacy = support.appendingPathComponent("DatabaseWorkbench", isDirectory: true).appendingPathComponent(component)
        let files = FileManager.default
        return !files.fileExists(atPath: current.path) && files.fileExists(atPath: legacy.path) ? legacy : current
    }
}

struct DatabaseError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct QueryResult {
    var columns: [String] = []
    var rows: [[String?]] = []
    var truncated = false
    var statements = 0
    var changes: Int64 = 0
}

struct QueryBatch {
    let summary: QueryResult
    let results: [QueryResult]
    var omittedResults = false
}

final class Database {
    private let handle: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, create: Bool = false, readOnly: Bool = false) throws {
        var connection: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &connection, flags, nil) == SQLITE_OK,
              let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? ui("无法打开数据库")
            sqlite3_close(connection)
            throw DatabaseError(message: message)
        }
        handle = connection
        sqlite3_busy_timeout(handle, 3000)
        sqlite3_exec(handle, "PRAGMA foreign_keys = ON;", nil, nil, nil)
    }

    deinit { sqlite3_close(handle) }

    private var error: DatabaseError { DatabaseError(message: String(cString: sqlite3_errmsg(handle))) }

    static func identifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    func validateSyntax(_ sql: String) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, "EXPLAIN \(sql)", -1, &statement, nil) == SQLITE_OK else { throw error }
        // Do not step the EXPLAIN statement (or any user statement).
    }

    static func isCompleteStatement(_ sql: String) -> Bool { sqlite3_complete(sql) != 0 }

    func objects() throws -> [DatabaseObject] {
        try run("SELECT name, type FROM main.sqlite_schema WHERE type IN ('table','view') AND name NOT GLOB 'sqlite_*' ORDER BY name COLLATE NOCASE", limit: Int.max).rows.compactMap { row in
            row[0].map { DatabaseObject(schema: "main", name: $0, isView: row[1] == "view") }
        }
    }

    func run(_ sql: String, limit: Int = 1000, byteLimit: Int? = nil, singleReadOnly: Bool = false) throws -> QueryResult {
        guard !sql.contains("\0") else { throw DatabaseError(message: ui("SQL 不能包含 NUL 字符。")) }
        return try sql.withCString { start in
            var cursor: UnsafePointer<CChar>? = start
            var result = QueryResult()
            let before = sqlite3_total_changes64(handle)
            var bytes = 0
            while let current = cursor, current.pointee != 0 {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(handle, current, -1, &statement, &cursor) == SQLITE_OK else { throw error }
                guard let statement else { continue }
                defer { sqlite3_finalize(statement) }
                if singleReadOnly, result.statements != 0 || sqlite3_stmt_readonly(statement) == 0 || sqlite3_column_count(statement) == 0 {
                    throw DatabaseError(message: ui("批作业 CSV 导出只接受一条返回行的只读查询。"))
                }
                result.statements += 1
                let count = sqlite3_column_count(statement)
                if count > 0 {
                    result.columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
                    result.rows.removeAll(keepingCapacity: true)
                    result.truncated = false
                }
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    if result.rows.count < limit {
                        if let byteLimit {
                            bytes += Int(count) * 24
                            for column in 0..<count {
                                switch sqlite3_column_type(statement, column) {
                                case SQLITE_TEXT: bytes += Int(sqlite3_column_bytes(statement, column))
                                case SQLITE_BLOB: bytes += 2 * Int(sqlite3_column_bytes(statement, column)) + 3
                                default: bytes += 32
                                }
                            }
                            guard bytes <= byteLimit else { throw DatabaseError(message: ui("CSV 导出超出结果容量限制，未写入文件。")) }
                        }
                        result.rows.append((0..<count).map { index -> String? in
                            switch sqlite3_column_type(statement, index) {
                            case SQLITE_NULL: return nil
                            case SQLITE_BLOB:
                                let size = Int(sqlite3_column_bytes(statement, index))
                                guard let bytes = sqlite3_column_blob(statement, index), size > 0 else { return "X''" }
                                let buffer = UnsafeRawBufferPointer(start: bytes, count: size)
                                return "X'" + buffer.map { String(format: "%02X", $0) }.joined() + "'"
                            default:
                                guard let text = sqlite3_column_text(statement, index) else { return nil }
                                return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, index))), as: UTF8.self)
                            }
                        })
                    } else {
                        result.truncated = true
                        // Read-only statements can stop at the preview limit. Writes must finish stepping.
                        if sqlite3_stmt_readonly(statement) != 0 { break }
                    }
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE || status == SQLITE_ROW else { throw error }
            }
            result.changes = sqlite3_total_changes64(handle) - before
            return result
        }
    }

    func batchSQL(_ sql: String) throws -> QueryResult {
        defer { if sqlite3_get_autocommit(handle) == 0 { _ = try? run("ROLLBACK") } }
        let result = try run(sql, limit: 0)
        guard sqlite3_get_autocommit(handle) != 0 else {
            throw DatabaseError(message: ui("SQL 步骤结束时仍有未提交事务，已回滚该事务。"))
        }
        guard result.statements > 0 else { throw DatabaseError(message: ui("没有可执行的 SQL 语句。")) }
        return result
    }

    func batchExport(_ sql: String) throws -> QueryResult {
        sqlite3_set_authorizer(handle, { _, action, _, _, _, _ in
            switch action {
            case SQLITE_SELECT, SQLITE_READ, SQLITE_FUNCTION, SQLITE_RECURSIVE: return SQLITE_OK
            default: return SQLITE_DENY
            }
        }, nil)
        defer { sqlite3_set_authorizer(handle, nil, nil) }
        return try run(sql, limit: 100_000, byteLimit: 64 * 1024 * 1024, singleReadOnly: true)
    }

    func importRows(_ rows: [[String]], into table: String) throws -> Int {
        try importRows(CSVInput(rows), into: table)
    }

    func importRows(_ rows: CSVInput, into table: String) throws -> Int {
        let fields = try rows.headers(caseInsensitive: true)
        let columns = fields.map(Self.identifier).joined(separator: ", ")
        let values = Array(repeating: "?", count: fields.count).joined(separator: ", ")
        let sql = "INSERT INTO main.\(Self.identifier(table)) (\(columns)) VALUES (\(values))"
        _ = try run("SAVEPOINT workbench_csv")
        do {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error }
            defer { sqlite3_finalize(statement) }
            while let row = try rows.next() {
                for (index, field) in row.enumerated() {
                    let status = field.withCString {
                        sqlite3_bind_text(statement, Int32(index + 1), $0, Int32(field.utf8.count), transient)
                    }
                    guard status == SQLITE_OK else { throw error }
                }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw error }
                sqlite3_reset(statement)
            }
            _ = try run("RELEASE workbench_csv")
            return rows.count
        } catch {
            _ = try? run("ROLLBACK TO workbench_csv; RELEASE workbench_csv")
            throw error
        }
    }

    func backup(to url: URL) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else {
            throw DatabaseError(message: ui("备份目标已存在，请选择新文件。"))
        }
        guard sqlite3_get_autocommit(handle) != 0 else {
            throw DatabaseError(message: ui("请先提交或回滚当前事务，再备份。"))
        }
        let staging = url.deletingLastPathComponent().appendingPathComponent(".workbench-\(UUID().uuidString).sqlite")
        defer { try? files.removeItem(at: staging) }
        do {
            let target = try Database(url: staging, create: true)
            guard let backup = sqlite3_backup_init(target.handle, "main", handle, "main") else { throw target.error }
            let step = sqlite3_backup_step(backup, -1)
            let finish = sqlite3_backup_finish(backup)
            guard step == SQLITE_DONE, finish == SQLITE_OK else { throw target.error }
        }
        try files.moveItem(at: staging, to: url)
    }

    func editSnapshot(_ object: DatabaseObject) throws -> TableSnapshot {
        guard !object.isView, object.schema == "main" else { throw DatabaseError(message: ui("只能编辑主数据库中的表。")) }
        let metadata = try run("PRAGMA main.table_xinfo(\(Self.identifier(object.name)));")
        let columns = metadata.rows.compactMap { row -> EditColumn? in
            guard let name = row[1] else { return nil }
            let primary = (Int(row[5] ?? "0") ?? 0) > 0
            return EditColumn(name: name, primary: primary, editable: row[6] == "0", insertable: row[6] == "0", hasInsertPrivilege: true)
        }
        guard columns.contains(where: \.primary) else { throw DatabaseError(message: ui("此表没有显式主键，不能编辑。")) }
        let names = columns.map { Self.identifier($0.name) }
        let tokens = names.map(TableEditing.sqliteToken)
        let order = columns.filter(\.primary).map { Self.identifier($0.name) }.joined(separator: ", ")
        let result = try run("SELECT \((names + tokens).joined(separator: ", ")) FROM \(object.qualifiedName) ORDER BY \(order) LIMIT 1001")
        let values = result.rows.map { Array($0.prefix(columns.count)) }
        let comparison = result.rows.map { Array($0.dropFirst(columns.count)) }
        return TableSnapshot(object: object, columns: columns, rows: values, sqliteTokens: comparison, truncated: result.truncated)
    }

    func saveEdits(_ changes: [Int: RowChange], snapshot: TableSnapshot, inserts: [[String: GridInsertValue]] = []) throws -> Int {
        try withWriteTransaction {
            let saved = try TableEditing.apply(changes, to: snapshot, dialect: .sqlite) { sql, parameters in
                try executeBound(sql, parameters.map { $0.map { .text(Data($0.utf8)) } ?? .null })
            }
            return try saved + TableEditing.insert(inserts, table: snapshot.object, mysql: false) { sql, parameters in
                try executeBound(sql, parameters.map { $0.map { .text(Data($0.utf8)) } ?? .null })
            }
        }
    }

    private func withWriteTransaction<T>(_ write: () throws -> T) throws -> T {
        guard sqlite3_get_autocommit(handle) != 0 else { throw DatabaseError(message: ui("请先结束 SQL 编辑器中的事务。")) }
        _ = try run("BEGIN IMMEDIATE")
        do {
            let result = try write()
            _ = try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    private func executeBound(_ sql: String, _ values: [SyncValue]) throws -> Int64 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .null: status = sqlite3_bind_null(statement, index)
            case .integer(let number): status = sqlite3_bind_int64(statement, index, number)
            case .real(let bits): status = sqlite3_bind_double(statement, index, Double(bitPattern: bits))
            case .text(let data):
                status = data.isEmpty ? sqlite3_bind_text(statement, index, "", 0, transient) : data.withUnsafeBytes {
                    sqlite3_bind_text64(statement, index, $0.baseAddress?.assumingMemoryBound(to: CChar.self), UInt64($0.count), transient, UInt8(SQLITE_UTF8))
                }
            case .blob(let data):
                status = data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) : data.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient)
                }
            }
            guard status == SQLITE_OK else { throw error }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error }
        return sqlite3_changes64(handle)
    }

    private func syncColumns(_ table: DatabaseObject) throws -> [SyncColumn] {
        let identifier = Self.identifier(table.name)
        let tableType = try run("PRAGMA main.table_list(\(identifier))").rows
        guard table.schema == "main", !table.isView, tableType.contains(where: { $0[0] == "main" && $0[1] == table.name && $0[2] == "table" }) else {
            throw DatabaseError(message: (AppLanguage.english ? "Sync requires a regular SQLite main table: \(table.name)" : "数据同步只支持 SQLite 主数据库中的普通表：\(table.name)"))
        }
        let fields = try run("PRAGMA main.table_xinfo(\(identifier))", limit: Int.max).rows
        guard fields.allSatisfy({ $0[6] == "0" }) else { throw DatabaseError(message: ui("暂不支持包含生成列或隐藏列的表。")) }
        let columns = fields.compactMap { row -> SyncColumn? in
            guard let name = row[1] else { return nil }
            let key = Int(row[5] ?? "0") ?? 0
            return SyncColumn(name: name, type: (row[2] ?? "").uppercased(), keyPosition: key > 0 ? key : nil)
        }
        guard columns.contains(where: { $0.keyPosition != nil }) else { throw DatabaseError(message: (AppLanguage.english ? "Explicit primary key required: \(table.name)" : "表必须有显式主键：\(table.name)")) }
        let indexes = try run("PRAGMA main.index_list(\(identifier))", limit: Int.max).rows
        if let keyIndex = indexes.first(where: { $0[3] == "pk" })?[1] {
            let parts = try run("PRAGMA main.index_xinfo(\(Self.identifier(keyIndex)))", limit: Int.max).rows
            guard parts.filter({ $0[5] == "1" }).allSatisfy({ $0[4]?.uppercased() == "BINARY" }) else {
                throw DatabaseError(message: ui("SQLite 同步暂不支持使用非 BINARY 排序规则的主键。"))
            }
        }
        return columns
    }

    func dataSnapshot(_ table: DatabaseObject) throws -> SyncSnapshot {
        try withStructureSnapshot {
            let columns = try syncColumns(table)
            let list = columns.map { Self.identifier($0.name) }.joined(separator: ", ")
            let keys = columns.filter { $0.keyPosition != nil }.map { Self.identifier($0.name) }.joined(separator: ", ")
            let sql = "SELECT \(list) FROM \(table.qualifiedName) ORDER BY \(keys) LIMIT \(SyncSnapshot.rowLimit + 1)"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error }
            defer { sqlite3_finalize(statement) }
            var rows: [[SyncValue]] = []
            var bytes = 0
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                guard rows.count < SyncSnapshot.rowLimit else { throw Self.syncSizeError }
                var row: [SyncValue] = []
                for offset in columns.indices {
                    let index = Int32(offset)
                    let value: SyncValue
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER: value = .integer(sqlite3_column_int64(statement, index))
                    case SQLITE_FLOAT: value = .real(sqlite3_column_double(statement, index).bitPattern)
                    case SQLITE_NULL: value = .null
                    case SQLITE_TEXT:
                        let pointer = sqlite3_column_text(statement, index)
                        let size = Int(sqlite3_column_bytes(statement, index))
                        guard size <= SyncSnapshot.byteLimit - bytes else { throw Self.syncSizeError }
                        value = .text(pointer.map { Data(bytes: $0, count: size) } ?? Data())
                    default:
                        let pointer = sqlite3_column_blob(statement, index)
                        let size = Int(sqlite3_column_bytes(statement, index))
                        guard size <= SyncSnapshot.byteLimit - bytes else { throw Self.syncSizeError }
                        value = .blob(pointer.map { Data(bytes: $0, count: size) } ?? Data())
                    }
                    bytes += value.size + MemoryLayout<SyncValue>.stride
                    guard bytes <= SyncSnapshot.byteLimit else { throw Self.syncSizeError }
                    row.append(value)
                }
                rows.append(row)
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw error }
            return SyncSnapshot(engine: .sqlite, table: table, columns: columns, rows: rows)
        }
    }

    func synchronize(_ plan: SyncPlan, selected: Set<Int>) throws -> Int {
        guard plan.engine == .sqlite else { throw DatabaseError(message: ui("目标引擎与数据比较不一致。")) }
        return try withWriteTransaction {
            guard try syncColumns(plan.table) == plan.columns else { throw DatabaseError(message: ui("目标表结构已变化，请重新比较。")) }
            let literal = "'" + plan.table.name.replacingOccurrences(of: "'", with: "''") + "'"
            let effects = try run("""
                SELECT 1 FROM main.sqlite_schema WHERE type = 'trigger' AND tbl_name = \(literal) COLLATE NOCASE
                UNION ALL
                SELECT 1 FROM pragma_table_list AS t JOIN pragma_foreign_key_list(t.name, 'main') AS f
                WHERE t.schema = 'main' AND t.type = 'table' AND f."table" = \(literal) COLLATE NOCASE
                  AND (f.on_update IN ('CASCADE','SET NULL','SET DEFAULT') OR f.on_delete IN ('CASCADE','SET NULL','SET DEFAULT'))
                LIMIT 1
                """)
            guard effects.rows.isEmpty else { throw DatabaseError(message: ui("目标表包含写入触发器或被级联外键引用，无法保证只修改所选行。")) }
            return try plan.synchronize(selected, execute: executeBound)
        }
    }

    private static var syncSizeError: DatabaseError { DatabaseError(message: ui("表超过同步上限（10,000 行或 32 MiB 快照），已停止比较。")) }

    func withStructureSnapshot<T>(_ read: () throws -> T) throws -> T {
        guard sqlite3_get_autocommit(handle) != 0 else { throw DatabaseError(message: ui("请先结束 SQLite 编辑器中的事务。")) }
        _ = try run("BEGIN")
        defer { _ = try? run("ROLLBACK") }
        return try read()
    }

    func tableDDL(_ object: DatabaseObject) throws -> String {
        let escaped = "'" + object.name.replacingOccurrences(of: "'", with: "''") + "'"
        let rows = try run("SELECT sql FROM main.sqlite_schema WHERE name = \(escaped) AND sql IS NOT NULL").rows
        guard let mainSQL = rows.first?[0] else { throw DatabaseError(message: (AppLanguage.english ? "DDL not found for \(object.label)." : "找不到 \(object.label) 的 DDL。")) }
        var parts = [mainSQL.hasSuffix(";") ? mainSQL : mainSQL + ";"]
        if !object.isView {
            let indexes = try run("SELECT sql FROM main.sqlite_schema WHERE type = 'index' AND tbl_name = \(escaped) AND sql IS NOT NULL ORDER BY name").rows
            for row in indexes {
                if let sql = row[0] { parts.append(sql.hasSuffix(";") ? sql : sql + ";") }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    func columnNames(for object: DatabaseObject) throws -> [String] {
        try run("PRAGMA main.table_xinfo(\(Self.identifier(object.name)))", limit: 1000).rows.compactMap { $0[1] }
    }
}

enum CSV {
    static func headers(_ rows: [[String]], caseInsensitive: Bool = false) throws -> [String] {
        guard let fields = rows.first, !fields.isEmpty,
              Set(fields.map { caseInsensitive ? $0.lowercased() : $0 }).count == fields.count,
              fields.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              rows.dropFirst().allSatisfy({ $0.count == fields.count }) else {
            throw DatabaseError(message: ui("CSV 必须有唯一的非空列名，每一行的字段数必须与表头一致。"))
        }
        return fields
    }

    static func encode(_ result: QueryResult) -> String {
        let rows = [result.columns] + result.rows.map { $0.map { $0 ?? "" } }
        return rows.map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }.joined(separator: "\r\n") + "\r\n"
    }

    static func decode(_ text: String) throws -> [[String]] {
        enum State { case plain, quoted, closed }
        let source = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        var state = State.plain
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var pending = false
        for character in source {
            if state == .quoted {
                if character == "\"" { state = .closed } else { field.append(character) }
                continue
            }
            if character == "\"", state == .closed {
                field.append(character)
                state = .quoted
            } else if character == "," || character == "\n" || character == "\r\n" || character == "\r" {
                row.append(field)
                field = ""
                state = .plain
                pending = character == ","
                if !pending {
                    rows.append(row)
                    row = []
                }
            } else if character == "\"", field.isEmpty {
                state = .quoted
                pending = true
            } else if state == .plain, character != "\"" {
                field.append(character)
                pending = true
            } else {
                throw DatabaseError(message: ui("CSV 包含无效的引号。"))
            }
        }
        guard state != .quoted else { throw DatabaseError(message: ui("CSV 有未闭合的引号。")) }
        if pending { rows.append(row + [field]) }
        return rows
    }
}

extension Database: SQLDumpDriver {
    func streamInserts(_ object: DatabaseObject, emit: (String) throws -> Void) throws -> Int {
        let info = try run("PRAGMA main.table_xinfo(\(Self.identifier(object.name)))", limit: 32768)
        let columns = info.rows.filter { $0[6] == "0" }.compactMap { $0[1] }.map(Self.identifier).joined(separator: ", ")
        guard !columns.isEmpty, !info.truncated else { throw DatabaseError(message: ui("无法读取完整列定义。")) }
        var statement: OpaquePointer?
        let query = "SELECT \(columns) FROM \(object.qualifiedName)"
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else { throw error }
        defer { sqlite3_finalize(statement) }
        let prefix = "INSERT INTO \(object.qualifiedName) (\(columns)) VALUES ("
        var count = 0
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return count }
            guard status == SQLITE_ROW else { throw error }
            let values = (0..<sqlite3_column_count(statement)).map { i -> String in
                switch sqlite3_column_type(statement, i) {
                case SQLITE_NULL: return "NULL"
                case SQLITE_INTEGER: return String(sqlite3_column_int64(statement, i))
                case SQLITE_FLOAT:
                    let number = sqlite3_column_double(statement, i)
                    return number.isFinite ? String(number) : (number < 0 ? "-1e999" : "1e999")
                default:
                    let text = sqlite3_column_type(statement, i) == SQLITE_TEXT
                    let bytes = sqlite3_column_blob(statement, i)
                    let size = Int(sqlite3_column_bytes(statement, i))
                    let data = bytes.map { Data(bytes: $0, count: size) } ?? Data()
                    if text, !data.contains(0), let string = String(data: data, encoding: .utf8) {
                        return ResultExporter.sqlLiteral(string)
                    }
                    let blob = "X'\(data.dumpHex)'"
                    return text ? "CAST(\(blob) AS TEXT)" : blob
                }
            }
            try emit(prefix + values.joined(separator: ", ") + ")")
            count += 1
        }
    }
}
