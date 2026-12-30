import CLibMySQL
import Foundation

struct MySQLSettings: Codable, Hashable, Sendable {
    var host = "127.0.0.1"
    var port = "3306"
    var database = ""
    var user = "root"
    var password = ""
    var sslMode = "disable"
    var profileName: String?
    var profileIdentifier: UUID?
    var profileGroup: String?
    var profileColor: ConnectionColor?
    var sshTunnel: SSHTunnelSettings?

    var label: String { "\(database.isEmpty ? "MySQL" : database) @ \(host):\(port)" }
    var endpointID: [String] { [host, port, database, user] }
    var profileID: [String] { profileIdentifier.map { [$0.uuidString] } ?? endpointID }
    var profileDisplayName: String { profileName ?? label }
    var connectionParameters: [String] { [host, port, database, user, password] }

    private enum CodingKeys: String, CodingKey { case host, port, database, user, sslMode, profileName, profileIdentifier, profileGroup, profileColor, sshTunnel }

    func validateConnectionParameters() throws {
        guard let port = UInt16(port), port > 0, !host.isEmpty, !user.isEmpty else {
            throw DatabaseError(message: ui("请填写主机、用户名及有效端口。"))
        }
        try sshTunnel?.validate()
        guard connectionParameters.allSatisfy({ !$0.contains("\0") }) else {
            throw DatabaseError(message: ui("连接参数包含无效字符。"))
        }
    }
}

final class MySQL {
    private var handle: UnsafeMutablePointer<MYSQL>?
    private var tunnel: SSHTunnel?
    private let settings: MySQLSettings
    private let cancelLock = NSLock()
    private var threadID: UInt = 0

    init(settings: MySQLSettings) throws {
        self.settings = settings
        try settings.validateConnectionParameters()
        var targetHost = settings.host
        var targetPort = UInt32(settings.port) ?? 3306
        if let ssh = settings.sshTunnel, ssh.isConfigured, let remotePort = UInt16(settings.port) {
            let opened = try SSHTunnel(settings: ssh, remoteHost: settings.host, remotePort: remotePort)
            self.tunnel = opened
            targetHost = "127.0.0.1"
            targetPort = UInt32(opened.localPort)
        }
        guard let handle = mysql_init(nil) else {
            self.tunnel?.close()
            throw DatabaseError(message: ui("无法分配 MySQL 连接。"))
        }
        self.handle = handle
        var connectTimeout: UInt32 = 10
        mysql_options(handle, MYSQL_OPT_CONNECT_TIMEOUT, &connectTimeout)
        var sslMode: UInt32
        switch settings.sslMode {
        case "disable": sslMode = UInt32(SSL_MODE_DISABLED.rawValue)
        case "require": sslMode = UInt32(SSL_MODE_REQUIRED.rawValue)
        case "verify-ca": sslMode = UInt32(SSL_MODE_VERIFY_CA.rawValue)
        case "verify-full": sslMode = UInt32(SSL_MODE_VERIFY_IDENTITY.rawValue)
        default: sslMode = UInt32(SSL_MODE_PREFERRED.rawValue)
        }
        mysql_options(handle, MYSQL_OPT_SSL_MODE, &sslMode)
        let flags = UInt(CLIENT_MULTI_STATEMENTS)
        guard mysql_real_connect(handle, targetHost, settings.user, settings.password, settings.database.isEmpty ? nil : settings.database,
                                 targetPort, nil, flags) != nil else {
            let message = String(cString: mysql_error(handle)); mysql_close(handle); self.handle = nil; self.tunnel?.close()
            throw DatabaseError(message: message)
        }
        mysql_set_character_set(handle, "utf8mb4")
        cancelLock.lock()
        threadID = UInt(mysql_thread_id(handle))
        cancelLock.unlock()
    }

    deinit {
        cancelLock.lock()
        threadID = 0
        cancelLock.unlock()
        if let handle { mysql_close(handle) }
        tunnel?.close()
    }

    func cancelActiveQuery() {
        cancelLock.lock()
        let tid = threadID
        cancelLock.unlock()
        guard tid > 0 else { return }
        if let control = try? MySQL(settings: settings) {
            _ = try? control.run("KILL QUERY \(tid)")
        }
    }

    func listDatabases() throws -> [String] {
        try run("SHOW DATABASES", limit: 1000).rows.compactMap { $0[0] }.sorted()
    }

    var isConnected: Bool { handle != nil && mysql_ping(handle) == 0 }

    private var db: UnsafeMutablePointer<MYSQL> { handle! }
    static func identifier(_ name: String) -> String { "`" + name.replacingOccurrences(of: "`", with: "``") + "`" }
    static func qualified(_ object: DatabaseObject) -> String { [object.schema, object.name].compactMap { $0 }.map(identifier).joined(separator: ".") }

    func run(_ sql: String, limit: Int = 1000) throws -> QueryResult {
        let batch = try runBatch(sql, limit: limit)
        return batch.results.last ?? batch.summary
    }

    func runBatch(_ sql: String, limit: Int = 1000) throws -> QueryBatch {
        guard mysql_query(db, sql) == 0 else { throw DatabaseError(message: String(cString: mysql_error(db))) }
        var summary = QueryResult()
        var results: [QueryResult] = []
        var omitted = false
        var budget = SyncSnapshot.byteLimit
        while true {
            summary.statements += 1
            if let result = mysql_use_result(db) {
                defer { mysql_free_result(result) }
                var current = QueryResult()
                current.statements = 1
                let fields = Int(mysql_num_fields(result))
                current.columns = (0..<fields).compactMap { index in
                    let field = mysql_fetch_field_direct(result, UInt32(index)); return field.map { String(cString: $0.pointee.name) }
                }
                while let row = mysql_fetch_row(result) {
                    guard current.rows.count < limit, !current.truncated, results.count < 20,
                          let lengths = mysql_fetch_lengths(result) else {
                        current.truncated = true
                        continue
                    }
                    let size = (0..<fields).reduce(24) { $0 + Int(lengths[$1]) + MemoryLayout<String?>.stride }
                    guard size <= budget else { current.truncated = true; continue }
                    budget -= size
                    current.rows.append((0..<fields).map { index -> String? in
                        guard let value = row[index] else { return nil }
                        let bytes = Data(bytes: value, count: Int(lengths[index]))
                        return String(data: bytes, encoding: .utf8) ?? "0x" + bytes.dumpHex
                    })
                }
                guard mysql_errno(db) == 0 else { throw DatabaseError(message: String(cString: mysql_error(db))) }
                if results.count < 20 {
                    results.append(current)
                } else {
                    omitted = true
                }
            } else if mysql_field_count(db) == 0 {
                let affected = mysql_affected_rows(db)
                if affected != ~UInt64(0) { summary.changes += Int64(affected) }
            } else {
                throw DatabaseError(message: String(cString: mysql_error(db)))
            }
            let next = mysql_next_result(db)
            if next == 0 { continue }
            if next > 0 { throw DatabaseError(message: String(cString: mysql_error(db))) }
            break
        }
        return QueryBatch(summary: summary, results: results, omittedResults: omitted)
    }

    func validateSyntax(_ sql: String) throws {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let head = trimmed.prefix(while: \.isLetter).uppercased()
        guard ["SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "REPLACE"].contains(head) else { return }
        _ = try run("EXPLAIN \(trimmed)", limit: 1)
    }

    func objects() throws -> [DatabaseObject] {
        let result = try run("SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE, TABLE_COMMENT FROM information_schema.tables WHERE TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys') ORDER BY TABLE_SCHEMA,TABLE_NAME", limit: Int.max)
        return result.rows.compactMap { row in
            guard let schema = row[0], let name = row[1] else { return nil }
            let isView = row[2] == "VIEW"
            let raw = row.count > 3 ? row[3]?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let comment = (raw?.isEmpty == false && !(isView && raw == "VIEW")) ? raw : nil
            return DatabaseObject(schema: schema, name: name, isView: isView, comment: comment)
        }
    }

    private func metadataFilter(_ table: DatabaseObject) -> String {
        let schema = table.schema.map(Self.textLiteral) ?? "DATABASE()"
        return "TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(Self.textLiteral(table.name))"
    }

    func primaryKeyColumns(_ object: DatabaseObject) throws -> [String] {
        try run("SELECT COLUMN_NAME FROM information_schema.key_column_usage WHERE \(metadataFilter(object)) AND CONSTRAINT_NAME = 'PRIMARY' ORDER BY ORDINAL_POSITION", limit: 100).rows.compactMap { $0[0] }
    }

    func tablePage(_ table: DatabaseObject, size: Int, cursor: Postgres.PageCursor?, filter: String = "", sort: [Postgres.PageSort] = []) throws -> (result: QueryResult, paged: Bool, hasPrevious: Bool) {
        let keys = try primaryKeyColumns(table)
        let before: Bool
        let prior: QueryResult?
        switch cursor {
        case .after(let result): prior = result; before = false
        case .before(let result): prior = result; before = true
        case nil: prior = nil; before = false
        }
        var seen: Set<String> = []
        var order = sort.filter { seen.insert($0.column).inserted }.map { ($0.column, $0.ascending) }
        for key in keys where seen.insert(key).inserted { order.append((key, true)) }
        var conditions: [String] = []
        if !filter.isEmpty {
            let fields = try run("SELECT COLUMN_NAME FROM information_schema.columns WHERE \(metadataFilter(table)) ORDER BY ORDINAL_POSITION", limit: 4096).rows.compactMap { $0[0] }
            guard !fields.isEmpty else { throw DatabaseError(message: ui("无法读取表字段。")) }
            let needle = Self.textLiteral(filter)
            let terms = fields.map { "LOCATE(LOWER(\(needle)),LOWER(COALESCE(CAST(\(Self.identifier($0)) AS CHAR), 'NULL'))) > 0" }
            conditions.append("(" + terms.joined(separator: " OR ") + ")")
        }
        if let prior {
            guard !keys.isEmpty, let row = before ? prior.rows.first : prior.rows.last else {
                throw DatabaseError(message: ui("当前页没有可用的翻页位置。"))
            }
            var equal: [String] = []
            var alternatives: [String] = []
            for (name, ascending) in order {
                guard let index = prior.columns.firstIndex(of: name), row.indices.contains(index) else {
                    throw DatabaseError(message: ui("翻页字段已发生变化，请刷新。"))
                }
                let col = Self.identifier(name)
                let forward = ascending != before
                // MySQL orders NULL before non-NULL for ascending order.
                let next: String
                if let value = row[index] {
                    let bound = Self.textLiteral(value)
                    next = forward ? "\(col) > \(bound)" : "(\(col) < \(bound) OR \(col) IS NULL)"
                    alternatives.append((equal + [next]).joined(separator: " AND "))
                    equal.append("\(col) <=> \(bound)")
                } else {
                    if forward { alternatives.append((equal + ["\(col) IS NOT NULL"]).joined(separator: " AND ")) }
                    equal.append("\(col) IS NULL")
                }
            }
            conditions.append("(" + alternatives.joined(separator: " OR ") + ")")
        }
        var sql = "SELECT * FROM \(Self.qualified(table))"
        if !conditions.isEmpty { sql += " WHERE " + conditions.joined(separator: " AND ") }
        if !order.isEmpty {
            sql += " ORDER BY " + order.map { name, ascending in
                Self.identifier(name) + (ascending != before ? " ASC" : " DESC")
            }.joined(separator: ", ")
        }
        var result = try run(sql + " LIMIT \(size + 1)", limit: size)
        let previous = before ? result.truncated : prior != nil
        if before { result.rows.reverse(); result.truncated = true }
        return (result, !keys.isEmpty, previous)
    }

    func editColumns(_ object: DatabaseObject) throws -> [EditColumn] {
        let rows = try run("SELECT COLUMN_NAME, COLUMN_KEY, EXTRA, IS_NULLABLE FROM information_schema.columns WHERE \(metadataFilter(object)) ORDER BY ORDINAL_POSITION", limit: 1000).rows
        return rows.compactMap { row in
            guard let name = row[0] else { return nil }
            let primary = row[1] == "PRI"; let generated = row[2]?.contains("GENERATED") == true || row[2]?.contains("auto_increment") == true
            return EditColumn(name: name, primary: primary, editable: !primary && !generated, insertable: !generated, hasInsertPrivilege: true)
        }
    }

    func editSnapshot(_ object: DatabaseObject) throws -> TableSnapshot {
        let columns = try editColumns(object); guard columns.contains(where: \.primary) else { throw DatabaseError(message: ui("此表没有主键，不能编辑。")) }
        let result = try run("SELECT * FROM \(Self.qualified(object)) ORDER BY \(columns.filter(\.primary).map { Self.identifier($0.name) }.joined(separator: ", ")) LIMIT 1001")
        return TableSnapshot(object: object, columns: columns, rows: result.rows, sqliteTokens: nil, truncated: result.truncated)
    }

    func saveEdits(_ changes: [Int: RowChange], snapshot: TableSnapshot, inserts: [[String: GridInsertValue]] = []) throws -> Int {
        _ = try run("START TRANSACTION")
        do {
            let saved = try TableEditing.apply(changes, to: snapshot, dialect: .mysql) { sql, values in
                try executePrepared(sql, values)
            }
            let added = try TableEditing.insert(inserts, table: snapshot.object, mysql: true, execute: executePrepared)
            _ = try run("COMMIT")
            return saved + added
        } catch { _ = try? run("ROLLBACK"); throw error }
    }

    func importRows(_ rows: [[String]], into object: DatabaseObject) throws -> Int {
        try importRows(CSVInput(rows), into: object)
    }

    func importRows(_ rows: CSVInput, into object: DatabaseObject) throws -> Int {
        let fields = try rows.headers()
        let names = fields.map(Self.identifier).joined(separator: ", ")
        _ = try run("START TRANSACTION")
        do {
            while let row = try rows.next() {
                guard row.count == fields.count else { throw DatabaseError(message: ui("CSV 列数不一致。")) }
                let markers = Array(repeating: "?", count: fields.count).joined(separator: ", ")
                _ = try executePrepared("INSERT INTO \(Self.qualified(object)) (\(names)) VALUES (\(markers))", row)
            }
            _ = try run("COMMIT")
            return rows.count
        } catch { _ = try? run("ROLLBACK"); throw error }
    }

    func batchSQL(_ sql: String) throws -> QueryResult { try run(sql) }
    func batchExport(_ sql: String) throws -> QueryResult { try run(sql, limit: 100_000) }

    func dataSnapshot(_ table: DatabaseObject) throws -> SyncSnapshot {
        let schema = table.schema.map(Self.textLiteral) ?? "DATABASE()"
        let name = Self.textLiteral(table.name)
        let metadata = try run("""
            SELECT c.COLUMN_NAME,c.COLUMN_TYPE,c.EXTRA,k.ORDINAL_POSITION,c.DATA_TYPE,t.ENGINE
            FROM information_schema.columns c
            JOIN information_schema.tables t ON t.TABLE_SCHEMA=c.TABLE_SCHEMA AND t.TABLE_NAME=c.TABLE_NAME
            LEFT JOIN information_schema.key_column_usage k ON k.TABLE_SCHEMA=c.TABLE_SCHEMA
            AND k.TABLE_NAME=c.TABLE_NAME AND k.COLUMN_NAME=c.COLUMN_NAME AND k.CONSTRAINT_NAME='PRIMARY'
            WHERE c.TABLE_SCHEMA=\(schema) AND c.TABLE_NAME=\(name) ORDER BY c.ORDINAL_POSITION
            """, limit: 4096)
        guard !metadata.truncated else { throw DatabaseError(message: ui("列定义不完整。")) }
        let columns: [SyncColumn] = try metadata.rows.map { row in
            guard let name = row[0], let type = row[1], row[5] == "InnoDB",
                  row[2]?.contains(" GENERATED") == false, row[2]?.contains("INVISIBLE") == false,
                  !["binary","varbinary","bit","blob","tinyblob","mediumblob","longblob","geometry"].contains(row[4] ?? "") else {
                throw DatabaseError(message: ui("同步仅支持无生成列、隐藏列和二进制列的 InnoDB 表。"))
            }
            return SyncColumn(name: name, type: type, keyPosition: row[3].flatMap(Int.init))
        }
        guard columns.contains(where: { $0.keyPosition != nil }) else { throw DatabaseError(message: ui("同步需要主键。")) }
        let result = try run("SELECT * FROM \(Self.qualified(table)) LIMIT \(SyncSnapshot.rowLimit + 1)", limit: SyncSnapshot.rowLimit)
        guard !result.truncated, result.columns == columns.map(\.name) else {
            throw DatabaseError(message: ui("表超过 10,000 行或 32 MiB，或列定义已变化。"))
        }
        return SyncSnapshot(engine: .mysql, table: table, columns: columns, rows: result.rows.map { $0.map { $0.map { .text(Data($0.utf8)) } ?? .null } })
    }

    func synchronize(_ plan: SyncPlan, selected: Set<Int>) throws -> Int {
        _ = try run("START TRANSACTION")
        do {
            let count = try plan.synchronize(selected) { sql, parameters in
                try executePrepared(sql, parameters.map { value -> String? in
                    switch value {
                    case .null: return nil
                    case .text(let bytes):
                        if let text = String(data: bytes, encoding: .utf8) { return text }
                    default: break
                    }
                    throw DatabaseError(message: ui("不支持的 MySQL 同步值。"))
                })
            }
            _ = try run("COMMIT")
            return count
        } catch { _ = try? run("ROLLBACK"); throw error }
    }

    func executePrepared(_ sql: String, _ values: [String?]) throws -> Int64 {
        guard let stmt = mysql_stmt_init(db) else { throw DatabaseError(message: String(cString: mysql_error(db))) }
        var bindings = Array(repeating: MYSQL_BIND(), count: values.count)
        defer {
            mysql_stmt_close(stmt)
            for binding in bindings { binding.buffer?.deallocate() }
        }
        func failure() -> DatabaseError { DatabaseError(message: String(cString: mysql_stmt_error(stmt))) }
        guard mysql_stmt_prepare(stmt, sql, UInt(sql.utf8.count)) == 0 else { throw failure() }
        guard mysql_stmt_param_count(stmt) == values.count else { throw DatabaseError(message: ui("参数数量不匹配。")) }
        for (i, value) in values.enumerated() {
            guard let value else { bindings[i].buffer_type = MYSQL_TYPE_NULL; continue }
            let bytes = Array(value.utf8CString)
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 1)
            bytes.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            bindings[i].buffer = buffer
            bindings[i].buffer_type = MYSQL_TYPE_STRING
            bindings[i].buffer_length = UInt(bytes.count - 1)
        }
        guard !mysql_stmt_bind_named_param(stmt, &bindings, UInt32(values.count), nil),
              mysql_stmt_execute(stmt) == 0 else { throw failure() }
        guard mysql_warning_count(db) == 0 else { throw DatabaseError(message: ui("MySQL 写入产生警告，已停止提交。")) }
        return Int64(bitPattern: mysql_stmt_affected_rows(stmt))
    }

    func tableDDL(_ object: DatabaseObject) throws -> String {
        let keyword = object.isView ? "VIEW" : "TABLE"
        let result = try run("SHOW CREATE \(keyword) \(Self.qualified(object))")
        guard let row = result.rows.first, row.count >= 2, let ddl = row[1] else {
            throw DatabaseError(message: (AppLanguage.english ? "Cannot get DDL for \(object.label)." : "无法获取 \(object.label) 的 DDL。"))
        }
        return ddl.hasSuffix(";") ? ddl : ddl + ";"
    }

    func columnNames(for object: DatabaseObject) throws -> [String] {
        try run("SELECT COLUMN_NAME FROM information_schema.columns WHERE \(metadataFilter(object)) ORDER BY ORDINAL_POSITION", limit: 1000).rows.compactMap { $0[0] }
    }

    func columnComments(for object: DatabaseObject) throws -> [String: String] {
        let rows = try run("SELECT COLUMN_NAME, COLUMN_COMMENT FROM information_schema.columns WHERE \(metadataFilter(object)) AND COLUMN_COMMENT <> '' ORDER BY ORDINAL_POSITION", limit: 1000).rows
        var map: [String: String] = [:]
        for row in rows where row.count >= 2 {
            if let name = row[0], let raw = row[1]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                map[name.lowercased()] = raw
            }
        }
        return map
    }
}

extension MySQL: SQLDumpDriver {
    static func textLiteral(_ value: String) -> String {
        "CONVERT(X'\(Data(value.utf8).dumpHex)' USING utf8mb4)"
    }

    func streamInserts(_ object: DatabaseObject, emit: (String) throws -> Void) throws -> Int {
        let schema = object.schema.map(Self.textLiteral) ?? "DATABASE()"
        let info = try run("""
            SELECT COLUMN_NAME,DATA_TYPE FROM information_schema.columns
            WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(Self.textLiteral(object.name))
            AND EXTRA NOT LIKE '%VIRTUAL GENERATED%' AND EXTRA NOT LIKE '%STORED GENERATED%'
            ORDER BY ORDINAL_POSITION
            """, limit: 4096)
        let names = info.rows.compactMap { $0[0] }.map(Self.identifier).joined(separator: ", ")
        guard !info.truncated, !names.isEmpty else { throw DatabaseError(message: ui("无法读取可写列。")) }
        let target = Self.qualified(object)
        let prefix = "INSERT INTO \(target) (\(names)) VALUES ("
        guard mysql_query(db, "SELECT \(names) FROM \(target)") == 0, let result = mysql_use_result(db) else {
            throw DatabaseError(message: String(cString: mysql_error(db)))
        }
        defer { mysql_free_result(result) }
        var count = 0
        while let row = mysql_fetch_row(result) {
            guard let lengths = mysql_fetch_lengths(result) else { throw DatabaseError(message: ui("无法获取字段长度。")) }
            let values = (0..<Int(mysql_num_fields(result))).map { i -> String in
                guard let ptr = row[i] else { return "NULL" }
                let hex = "X'\(Data(bytes: ptr, count: Int(lengths[i])).dumpHex)'"
                let binary = ["binary","varbinary","blob","tinyblob","mediumblob","longblob","bit","geometry"]
                return binary.contains(info.rows[i][1] ?? "") ? hex : "CONVERT(\(hex) USING utf8mb4)"
            }
            try emit(prefix + values.joined(separator: ", ") + ")")
            count += 1
        }
        guard mysql_errno(db) == 0 else { throw DatabaseError(message: String(cString: mysql_error(db))) }
        return Int(mysql_num_rows(result))
    }
}
