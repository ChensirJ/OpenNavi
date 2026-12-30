import CLibPQ
import Foundation
import SwiftUI

enum ConnectionColor: String, Codable, CaseIterable, Hashable, Sendable {
    case red, orange, yellow, green, blue, purple, pink

    var title: String {
        switch self {
        case .red: ui("红（生产）")
        case .orange: ui("橙（预发）")
        case .yellow: ui("黄（测试）")
        case .green: ui("绿（开发）")
        case .blue: ui("蓝")
        case .purple: ui("紫")
        case .pink: ui("粉")
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        }
    }
}

struct DatabaseObject: Hashable {
    let schema: String?
    let name: String
    let isView: Bool
    var comment: String? = nil

    var label: String { schema.map { "\($0).\(name)" } ?? name }
    var qualifiedName: String { ([schema, name].compactMap { $0 }).map(Database.identifier).joined(separator: ".") }

    static func == (lhs: DatabaseObject, rhs: DatabaseObject) -> Bool {
        lhs.schema == rhs.schema && lhs.name == rhs.name && lhs.isView == rhs.isView
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(schema)
        hasher.combine(name)
        hasher.combine(isView)
    }
}

struct PostgresSettings: Codable, Hashable, Sendable {
    var host = "localhost"
    var port = "5432"
    var database = "postgres"
    var user = NSUserName()
    var password = ""
    var sslMode = "prefer"
    var profileName: String?
    var profileIdentifier: UUID?
    var profileGroup: String?
    var profileColor: ConnectionColor?
    var sshTunnel: SSHTunnelSettings?

    var label: String { "\(database) @ \(host):\(port)" }
    var endpointID: [String] { [host, port, database, user] }
    var profileID: [String] { profileIdentifier.map { [$0.uuidString] } ?? endpointID }
    var profileDisplayName: String { profileName ?? label }

    // Passwords are only kept in memory for the current connection attempt.
    private enum CodingKeys: String, CodingKey { case host, port, database, user, sslMode, profileName, profileIdentifier, profileGroup, profileColor, sshTunnel }

    var connectionParameters: [String] { [host, port, database, user, password, sslMode] }

    static func sslModeTitle(_ mode: String) -> String {
        switch mode {
        case "verify-full": ui("验证证书和主机名")
        case "verify-ca": ui("验证证书")
        case "require": ui("要求加密（不校验证书）")
        case "prefer": ui("优先加密（不支持则明文）")
        default: ui("不加密")
        }
    }

    func validateConnectionParameters() throws {
        guard let port = UInt16(port), port > 0, !host.isEmpty, !user.isEmpty, !database.isEmpty else {
            throw DatabaseError(message: ui("请填写主机、数据库、用户名及有效端口。"))
        }
        try sshTunnel?.validate()
        let viaTunnel = sshTunnel?.isConfigured == true
        if !viaTunnel, sslMode.hasPrefix("verify"), host.hasPrefix("/") || host.contains(",") {
            throw DatabaseError(message: ui("TLS 连接需要单个主机名或 IP 地址。"))
        }
        guard connectionParameters.allSatisfy({ !$0.contains("\0") }) else {
            throw DatabaseError(message: ui("连接参数包含无效字符。"))
        }
    }
}

final class Postgres {
    private let handle: OpaquePointer
    private var tunnel: SSHTunnel?
    private let cancelLock = NSLock()
    private var cancelHandle: OpaquePointer?

    init(settings: PostgresSettings) throws {
        try settings.validateConnectionParameters()
        var effective = settings
        if let ssh = settings.sshTunnel, ssh.isConfigured, let remotePort = UInt16(settings.port) {
            let opened = try SSHTunnel(settings: ssh, remoteHost: settings.host, remotePort: remotePort)
            self.tunnel = opened
            effective.host = "127.0.0.1"
            effective.port = String(opened.localPort)
        }
        let options = ["host", "port", "dbname", "user", "password", "sslmode", "connect_timeout", "client_encoding", "application_name",
                       "keepalives", "keepalives_idle", "keepalives_interval", "keepalives_count"]
        let values = effective.connectionParameters + ["5", "UTF8", "OpenNavi", "1", "30", "10", "3"]
        guard let connection = Self.withCStringArray(options, { keys in
            Self.withCStringArray(values) { PQconnectdbParams(keys, $0, 0) }
        }) else {
            self.tunnel?.close()
            throw DatabaseError(message: ui("无法分配 PostgreSQL 连接。"))
        }
        guard PQstatus(connection) == CONNECTION_OK else {
            let error = Self.error(PQerrorMessage(connection))
            PQfinish(connection)
            self.tunnel?.close()
            throw error
        }
        handle = connection
        cancelHandle = PQgetCancel(connection)
    }

    deinit {
        cancelLock.lock()
        if let cancelHandle {
            PQfreeCancel(cancelHandle)
            self.cancelHandle = nil
        }
        cancelLock.unlock()
        PQfinish(handle)
        tunnel?.close()
    }

    func cancelActiveQuery() {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        guard let cancelHandle else { return }
        var errBuf = [CChar](repeating: 0, count: 256)
        _ = PQcancel(cancelHandle, &errBuf, Int32(errBuf.count))
    }

    func listDatabases() throws -> [String] {
        try run("SELECT datname FROM pg_catalog.pg_database WHERE datistemplate = false AND datallowconn = true ORDER BY datname", limit: 1000)
            .rows.compactMap { $0[0] }
    }

    var isConnected: Bool { PQstatus(handle) == CONNECTION_OK }

    private static func error(_ message: UnsafePointer<CChar>?) -> DatabaseError {
        DatabaseError(message: message.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ui("PostgreSQL 操作失败。"))
    }

    private static func withCStringArray<T>(_ strings: [String?], _ body: (UnsafePointer<UnsafePointer<CChar>?>?) -> T) -> T {
        let allocations = strings.map { $0.flatMap { strdup($0) } }
        defer { allocations.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = allocations.map { $0.map { UnsafePointer($0) } } + [nil]
        return pointers.withUnsafeBufferPointer { body($0.baseAddress) }
    }

    func objects() throws -> [DatabaseObject] {
        let result = try run("""
            SELECT n.nspname, c.relname, c.relkind::text, pg_catalog.obj_description(c.oid, 'pg_class')
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
              AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
            ORDER BY n.nspname, c.relname
            """, limit: Int.max)
        return result.rows.compactMap { row in
            guard let schema = row[0], let name = row[1] else { return nil }
            let rawComment = row.count > 3 ? row[3]?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let comment = rawComment?.isEmpty == false ? rawComment : nil
            return DatabaseObject(schema: schema, name: name, isView: row[2] == "v" || row[2] == "m", comment: comment)
        }
    }

    func primaryKeyColumns(_ object: DatabaseObject) throws -> [String] {
        try executeParameters("""
            SELECT a.attname
            FROM pg_catalog.pg_index i
            JOIN pg_catalog.pg_class c ON c.oid = i.indrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, position)
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.attnum
            WHERE n.nspname = $1 AND c.relname = $2 AND i.indisprimary AND k.position <= i.indnkeyatts
              AND (c.relkind = 'p' OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits h WHERE h.inhparent = c.oid))
            ORDER BY k.position
            """, [object.schema ?? "public", object.name]).rows.compactMap { $0[0] }
    }

    enum PageCursor {
        case after(QueryResult)
        case before(QueryResult)
    }

    struct PageSort: Equatable {
        static let maximumColumns = 8
        let column: String
        let ascending: Bool
    }

    struct ColumnFilter: Identifiable, Equatable {
        static let maximumDepth = 3
        static let maximumItems = 20
        enum Match: String, CaseIterable { case all = "全部满足", any = "任一满足" }

        struct Condition: Identifiable, Equatable {
            enum Comparison: String, CaseIterable {
                case equal = "等于", notEqual = "不等于", greater = "大于", less = "小于"
                case contains = "包含文本", isNull = "为 NULL", isNotNull = "不为 NULL"

                var needsValue: Bool { self != .isNull && self != .isNotNull }
            }

            let id = UUID()
            var column: String
            var comparison: Comparison = .equal
            var value = ""
        }

        let id = UUID()
        var match: Match = .all
        var conditions: [Condition] = []
        var groups: [ColumnFilter] = []

        var allConditions: [Condition] { conditions + groups.flatMap(\.allConditions) }
        var itemCount: Int { conditions.count + groups.count + groups.reduce(0) { $0 + $1.itemCount } }
        private var depth: Int { 1 + (groups.map(\.depth).max() ?? 0) }

        func predicate(values: inout [String?]) throws -> String? {
            guard depth <= Self.maximumDepth, itemCount <= Self.maximumItems else {
                throw DatabaseError(message: (AppLanguage.english ? "Filters support \(Self.maximumDepth) levels and \(Self.maximumItems) total conditions and groups." : "筛选最多支持 \(Self.maximumDepth) 层和 \(Self.maximumItems) 项条件及分组。"))
            }
            return groupPredicate(values: &values)
        }

        private func groupPredicate(values: inout [String?]) -> String? {
            var predicates = conditions.map { condition -> String in
                let column = "source.\(Database.identifier(condition.column))"
                if condition.comparison.needsValue { values.append(condition.value) }
                let parameter = "$\(values.count)"
                switch condition.comparison {
                case .equal: return "\(column) = \(parameter)"
                case .notEqual: return "\(column) <> \(parameter)"
                case .greater: return "\(column) > \(parameter)"
                case .less: return "\(column) < \(parameter)"
                case .contains: return "pg_catalog.strpos(pg_catalog.lower(\(column)::text), pg_catalog.lower(\(parameter))) > 0"
                case .isNull: return "\(column) IS NULL"
                case .isNotNull: return "\(column) IS NOT NULL"
                }
            }
            for group in groups {
                if let predicate = group.groupPredicate(values: &values) { predicates.append(predicate) }
            }
            guard !predicates.isEmpty else { return nil }
            return "(" + predicates.joined(separator: match == .all ? " AND " : " OR ") + ")"
        }
    }

    func tablePage(_ table: DatabaseObject, size: Int, cursor: PageCursor?, filter: String = "", sort: [PageSort] = [], columnFilter: ColumnFilter = ColumnFilter()) throws -> (result: QueryResult, paged: Bool, hasPrevious: Bool) {
        let sortNames = Set(sort.map(\.column))
        guard sort.count <= PageSort.maximumColumns, sortNames.count == sort.count else {
            throw DatabaseError(message: (AppLanguage.english ? "Sort by up to \(PageSort.maximumColumns) distinct columns." : "最多可按 \(PageSort.maximumColumns) 个不同的列排序。"))
        }
        let keys = table.isView ? [] : try primaryKeyColumns(table)
        guard !keys.isEmpty else {
            guard cursor == nil, filter.isEmpty, sort.isEmpty, columnFilter.allConditions.isEmpty else { throw DatabaseError(message: ui("此表没有可用的主键，请重新打开表。")) }
            return (try run(table.tablePreviewSQL), false, false)
        }
        let tieBreakers = keys.filter { !sortNames.contains($0) }
        let columns = tieBreakers.map { "source.\(Database.identifier($0))" }
        var values: [String?] = []
        var conditions: [String] = []
        var backwards = false
        if let cursor {
            let prior: QueryResult
            switch cursor {
            case .after(let result): prior = result
            case .before(let result): prior = result; backwards = true
            }
            guard let boundary = backwards ? prior.rows.first : prior.rows.last else {
                throw DatabaseError(message: ui("当前页没有可用的翻页位置，请重新打开表。"))
            }
            for key in tieBreakers {
                guard let index = prior.columns.firstIndex(of: key), let value = boundary[index] else {
                    throw DatabaseError(message: ui("表的主键已变更，请重新打开表。"))
                }
                values.append(value)
            }
            let parameters = values.indices.map { "$\($0 + 1)" }.joined(separator: ", ")
            var seek = columns.isEmpty ? "FALSE" : "(\(columns.joined(separator: ", "))) \(backwards ? "<" : ">") (\(parameters))"
            // Build the lexicographic comparison from the last tie-breaker back to the first sort column.
            for term in sort.reversed() {
                let column = "source.\(Database.identifier(term.column))"
                guard let index = prior.columns.firstIndex(of: term.column) else {
                    throw DatabaseError(message: ui("排序列已变更，请重新打开表。"))
                }
                if let value = boundary[index] {
                    values.append(value)
                    let parameter = "$\(values.count)"
                    let comparison = term.ascending != backwards ? ">" : "<"
                    let nullsAfter = backwards ? "" : "\(column) IS NULL OR "
                    seek = "(\(nullsAfter)\(column) \(comparison) \(parameter) OR (\(column) = \(parameter) AND \(seek)))"
                } else {
                    let nonNullsBefore = backwards ? "\(column) IS NOT NULL OR " : ""
                    seek = "(\(nonNullsBefore)(\(column) IS NULL AND \(seek)))"
                }
            }
            conditions.append(seek)
        }
        if !filter.isEmpty {
            values.append(filter)
            conditions.append(try tableTextPredicate(table, parameter: "$\(values.count)"))
        }
        if let predicate = try columnFilter.predicate(values: &values) {
            conditions.append(predicate)
        }
        let predicate = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let direction = backwards ? "DESC" : "ASC"
        let order = sort.map { term in
            let sortDirection = term.ascending != backwards ? "ASC" : "DESC"
            let nulls = backwards ? "FIRST" : "LAST"
            return "source.\(Database.identifier(term.column)) \(sortDirection) NULLS \(nulls)"
        }
        let ordering = (order + columns.map { "\($0) \(direction)" }).joined(separator: ", ")
        let sql = "SELECT source.* FROM \(table.qualifiedName) AS source\(predicate) ORDER BY \(ordering) LIMIT \(size + 1)"
        var result = try executeParameters(sql, values, limit: size)
        let hasPrevious = backwards ? result.truncated : cursor != nil
        if backwards {
            result.rows.reverse()
            result.truncated = true // A forward cursor can return to the page we came from.
        }
        return (result, true, hasPrevious)
    }

    private func tableTextPredicate(_ table: DatabaseObject, parameter: String) throws -> String {
        let fields = try executeParameters("""
            SELECT a.attname, a.atttypid IN (
                'pg_catalog.text'::pg_catalog.regtype, 'pg_catalog.varchar'::pg_catalog.regtype, 'pg_catalog.bool'::pg_catalog.regtype,
                'pg_catalog.int2'::pg_catalog.regtype, 'pg_catalog.int4'::pg_catalog.regtype,
                'pg_catalog.int8'::pg_catalog.regtype, 'pg_catalog.numeric'::pg_catalog.regtype
            ) AS direct_text
            FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = pg_catalog.to_regclass($1) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """, [table.qualifiedName], limit: 2000)
        guard !fields.rows.isEmpty, !fields.truncated else {
            throw DatabaseError(message: ui("无法读取整表筛选的列。请重新打开表。"))
        }
        let matches = fields.rows.compactMap { field -> String? in
            guard let name = field[0] else { return nil }
            let column = "source.\(Database.identifier(name))"
            // Only bypass JSON conversion for built-in types whose text matches json_each_text.
            // Extracting each other value from JSON preserves dates, arrays, JSON nulls and custom casts.
            let value = field[1] == "t" ? "\(column)::pg_catalog.text" : "(pg_catalog.to_json(\(column)) OPERATOR(pg_catalog.#>>) '{}'::pg_catalog.text[])"
            return "pg_catalog.strpos(pg_catalog.lower(COALESCE(\(value), 'NULL') COLLATE pg_catalog.\"default\"), pg_catalog.lower(\(parameter))) > 0"
        }
        return "(" + matches.joined(separator: " OR ") + ")"
    }

    func describe(_ object: DatabaseObject) throws -> QueryResult {
        try executeParameters("""
            SELECT a.attname AS column_name, pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
                   a.attnotnull AS not_null, pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS column_default,
                   pg_catalog.col_description(c.oid, a.attnum) AS comment
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """, [object.schema ?? "public", object.name])
    }

    func run(_ sql: String, limit: Int = 1000, byteLimit: Int? = nil) throws -> QueryResult {
        try sendQuery(sql)
        return try collect(limit: limit, byteLimit: byteLimit)
    }

    func validateSyntax(_ sql: String) throws {
        guard let result = PQprepare(handle, "", sql, 0, nil) else { throw Self.error(PQerrorMessage(handle)) }
        defer { PQclear(result) }
        guard PQresultStatus(result) == PGRES_COMMAND_OK else { throw Self.error(PQresultErrorMessage(result)) }
    }

    func runBatch(_ sql: String) throws -> QueryBatch {
        try sendQuery(sql)
        var results: [QueryResult] = []
        var omittedResults = false
        let summary = try collect(limit: 1000, previewBudget: 32 * 1024 * 1024) { result in
            guard results.count < 20 else { omittedResults = true; return }
            results.append(result)
        }
        return QueryBatch(summary: summary, results: results, omittedResults: omittedResults)
    }

    private func sendQuery(_ sql: String) throws {
        guard !sql.contains("\0"), PQsendQuery(handle, sql) == 1 else { throw Self.error(PQerrorMessage(handle)) }
        PQsetSingleRowMode(handle)
    }

    private func collect(limit: Int, byteLimit: Int? = nil, previewBudget: Int? = nil,
                         onResult: ((QueryResult) -> Void)? = nil) throws -> QueryResult {
        var summary = QueryResult()
        var readingRows = false
        var failure: DatabaseError?
        var bytes = 0
        var remainingPreviewBytes = previewBudget
        while let result = PQgetResult(handle) {
            defer { PQclear(result) }
            switch PQresultStatus(result) {
            case PGRES_SINGLE_TUPLE, PGRES_TUPLES_OK:
                if !readingRows {
                    summary.columns = columns(result)
                    summary.rows.removeAll(keepingCapacity: true)
                    summary.truncated = false
                    bytes = 0
                }
                for index in 0..<PQntuples(result) {
                    if let byteLimit {
                        if failure != nil { continue }
                        for field in 0..<PQnfields(result) {
                            bytes += Int(PQgetlength(result, index, field)) + MemoryLayout<SyncValue>.stride
                        }
                        if bytes > byteLimit {
                            failure = DatabaseError(message: ui("查询结果超过允许的容量，已停止读取。"))
                            continue
                        }
                    }
                    guard summary.rows.count < limit, onResult == nil || !summary.truncated else {
                        summary.truncated = true
                        continue
                    }
                    if let remaining = remainingPreviewBytes {
                        var rowBytes = MemoryLayout<[String?]>.stride
                        for field in 0..<PQnfields(result) {
                            rowBytes += Int(PQgetlength(result, index, field)) + MemoryLayout<String?>.stride
                        }
                        guard rowBytes <= remaining else { summary.truncated = true; continue }
                        remainingPreviewBytes = remaining - rowBytes
                    }
                    summary.rows.append(row(result, index))
                }
                readingRows = PQresultStatus(result) == PGRES_SINGLE_TUPLE
                if !readingRows {
                    summary.statements += 1
                    if String(cString: PQcmdStatus(result)).hasPrefix("SELECT") == false { summary.changes += changes(result) }
                    if let onResult {
                        onResult(summary)
                        summary.columns = []
                        summary.rows = []
                        summary.truncated = false
                    }
                    PQsetSingleRowMode(handle)
                }
            case PGRES_COMMAND_OK:
                summary.statements += 1
                summary.changes += changes(result)
                PQsetSingleRowMode(handle)
            case PGRES_EMPTY_QUERY: break
            case PGRES_COPY_IN:
                failure = DatabaseError(message: ui("SQL 编辑器不支持 COPY FROM STDIN，请使用 CSV 导入。"))
                PQputCopyEnd(handle, "COPY FROM STDIN is not supported in the editor")
            case PGRES_COPY_OUT:
                failure = DatabaseError(message: ui("SQL 编辑器不支持 COPY TO STDOUT，请使用结果导出。"))
                var buffer: UnsafeMutablePointer<CChar>?
                while PQgetCopyData(handle, &buffer, 0) > 0 { PQfreemem(buffer) }
            default:
                if failure == nil { failure = Self.error(PQresultErrorMessage(result)) }
            }
        }
        if let failure { throw failure }
        if PQstatus(handle) != CONNECTION_OK { throw Self.error(PQerrorMessage(handle)) }
        return summary
    }

    private func columns(_ result: OpaquePointer) -> [String] {
        (0..<PQnfields(result)).map { String(cString: PQfname(result, $0)) }
    }

    private func row(_ result: OpaquePointer, _ index: Int32) -> [String?] {
        (0..<PQnfields(result)).map { field in
            PQgetisnull(result, index, field) == 1 ? nil : String(cString: PQgetvalue(result, index, field))
        }
    }

    private func changes(_ result: OpaquePointer) -> Int64 { Int64(String(cString: PQcmdTuples(result))) ?? 0 }

    func executeParameters(_ sql: String, _ values: [String?], limit: Int = 1000, byteLimit: Int? = nil) throws -> QueryResult {
        guard values.allSatisfy({ $0?.contains("\0") != true }) else { throw DatabaseError(message: ui("PostgreSQL 文本值不能包含 NUL 字符。")) }
        guard Self.withCStringArray(values, { PQsendQueryParams(handle, sql, Int32(values.count), nil, $0, nil, nil, 0) }) == 1 else {
            throw Self.error(PQerrorMessage(handle))
        }
        PQsetSingleRowMode(handle)
        return try collect(limit: limit, byteLimit: byteLimit)
    }

    func batchSQL(_ sql: String) throws -> QueryResult {
        defer {
            let state = PQtransactionStatus(handle)
            if state == PQTRANS_INTRANS || state == PQTRANS_INERROR { _ = try? run("ROLLBACK") }
        }
        let result = try run(sql, limit: 0)
        guard PQtransactionStatus(handle) == PQTRANS_IDLE else {
            throw DatabaseError(message: ui("SQL 步骤结束时仍有未提交事务，已尝试回滚该事务。"))
        }
        guard result.statements > 0 else { throw DatabaseError(message: ui("没有可执行的 SQL 语句。")) }
        return result
    }

    func batchExport(_ sql: String) throws -> QueryResult {
        _ = try run("BEGIN READ ONLY")
        defer { if PQtransactionStatus(handle) != PQTRANS_IDLE { _ = try? run("ROLLBACK") } }
        return try executeParameters(sql, [], limit: 100_000, byteLimit: 64 * 1024 * 1024)
    }

    func importRows(_ rows: [[String]], into object: DatabaseObject) throws -> Int {
        try importRows(CSVInput(rows), into: object)
    }

    func importRows(_ rows: CSVInput, into object: DatabaseObject) throws -> Int {
        let fields = try rows.headers()
        let placeholders = fields.indices.map { "$\($0 + 1)" }.joined(separator: ", ")
        let names = fields.map(Database.identifier).joined(separator: ", ")
        let sql = "INSERT INTO \(object.qualifiedName) (\(names)) VALUES (\(placeholders))"
        let ownsTransaction = PQtransactionStatus(handle) == PQTRANS_IDLE
        let savepoint = "wb_csv_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        _ = try run(ownsTransaction ? "BEGIN" : "SAVEPOINT \(savepoint)")
        do {
            while let row = try rows.next() { _ = try executeParameters(sql, row.map(Optional.some)) }
            _ = try run(ownsTransaction ? "COMMIT" : "RELEASE SAVEPOINT \(savepoint)")
        } catch {
            _ = try? run(ownsTransaction ? "ROLLBACK" : "ROLLBACK TO SAVEPOINT \(savepoint); RELEASE SAVEPOINT \(savepoint)")
            throw error
        }
        return rows.count
    }

    func editColumns(_ object: DatabaseObject) throws -> [EditColumn] {
        guard !object.isView else { throw DatabaseError(message: ui("视图不能在表格中编辑。")) }
        let metadata = try executeParameters("""
            SELECT a.attname,
                   EXISTS (SELECT 1 FROM pg_catalog.pg_index i
                           CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, position)
                           WHERE i.indrelid = c.oid AND i.indisprimary AND i.indisvalid
                             AND k.position <= i.indnkeyatts AND k.attnum = a.attnum),
                   a.attgenerated = '' AND a.attidentity <> 'a' AND a.atttypid <> 'pg_catalog.bytea'::regtype,
                    pg_catalog.has_column_privilege(c.oid, a.attnum, 'UPDATE'),
                    pg_catalog.has_column_privilege(c.oid, a.attnum, 'INSERT')
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('r', 'p')
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """, [object.schema, object.name])
        return metadata.rows.compactMap { row -> EditColumn? in
            guard let name = row[0] else { return nil }
            return EditColumn(name: name, primary: row[1] == "t", editable: row[2] == "t" && row[3] == "t",
                              insertable: row[2] == "t" && row[4] == "t", hasInsertPrivilege: row[4] == "t")
        }
    }

    func editSnapshot(_ object: DatabaseObject) throws -> TableSnapshot {
        let columns = try editColumns(object)
        let keys = columns.filter(\.primary).map { "edit_source." + Database.identifier($0.name) }
        guard !keys.isEmpty else { throw DatabaseError(message: ui("此对象不是带有效主键的表，不能编辑。")) }
        let names = columns.map { Database.identifier($0.name) + "::text" }
        let result = try run("SELECT \(names.joined(separator: ", ")) FROM \(object.qualifiedName) AS edit_source ORDER BY \(keys.joined(separator: ", ")) LIMIT 1001")
        return TableSnapshot(object: object, columns: columns, rows: result.rows, sqliteTokens: nil, truncated: result.truncated)
    }

    func gridEditSnapshot(_ table: DatabaseObject, names: [String], row: [String?], column index: Int) throws -> TableSnapshot {
        let columns = try editColumns(table)
        guard columns.map(\.name) == names, row.count == columns.count, columns.indices.contains(index),
              columns[index].editable, !columns[index].primary, !(try primaryKeyColumns(table)).isEmpty else {
            throw DatabaseError(message: ui("此单元格不可编辑，或表结构／权限已变化。请重新打开表。"))
        }
        var values: [String?] = []
        let keys = columns.indices.filter { columns[$0].primary }.map { offset in
            values.append(row[offset])
            return "source.\(Database.identifier(columns[offset].name)) = $\(values.count)"
        }
        let textColumns = names.map { "source.\(Database.identifier($0))::text" }.joined(separator: ", ")
        let result = try executeParameters("""
            SELECT source.*, \(textColumns) FROM \(table.qualifiedName) AS source WHERE \(keys.joined(separator: " AND ")) LIMIT 2
            """, values, limit: 2)
        guard result.rows.count == 1, let current = result.rows.first, current.count == row.count * 2,
              zip(current.prefix(row.count), row).allSatisfy({ actual, displayed in
                  switch (actual, displayed) {
                  case (nil, nil): return true
                  case (.some(let left), .some(let right)): return left.utf8.elementsEqual(right.utf8)
                  default: return false
                  }
              }) else {
            throw DatabaseError(message: ui("原始行已变更或删除，请刷新表后再编辑。"))
        }
        return TableSnapshot(object: table, columns: columns, rows: [Array(current.dropFirst(row.count))], sqliteTokens: nil, truncated: false)
    }

    func saveEdits(_ changes: [Int: RowChange], snapshot: TableSnapshot) throws -> Int {
        try saveGridBatch(snapshot.object, updates: (snapshot, changes), inserts: [])
    }

    func saveGridBatch(_ table: DatabaseObject, updates: (TableSnapshot, [Int: RowChange])?, inserts: [[String: GridInsertValue]]) throws -> Int {
        try withWriteTransaction {
            var saved = 0
            if let (snapshot, changes) = updates {
                saved = try TableEditing.apply(changes, to: snapshot, dialect: .postgres) { sql, parameters in
                    try executeParameters(sql, parameters).changes
                }
            }
            for (index, row) in inserts.enumerated() {
                let keys = row.keys.sorted()
                let columns = keys.map(Database.identifier).joined(separator: ", ")
                let placeholders = keys.indices.map { "$\($0 + 1)" }.joined(separator: ", ")
                let clause = keys.isEmpty ? "DEFAULT VALUES" : "(\(columns)) VALUES (\(placeholders))"
                do {
                    let result = try executeParameters("INSERT INTO \(table.qualifiedName) \(clause)", keys.map { row[$0]?.parameter })
                    guard result.changes == 1 else { throw DatabaseError(message: ui("数据库未插入该行。")) }
                } catch {
                    throw DatabaseError(message: (AppLanguage.english ? "Insert \(index + 1) failed. Batch rolled back.\n\(error.localizedDescription)" : "新增第 \(index + 1) 行失败，整批保存已撤销。\n\(error.localizedDescription)"))
                }
                saved += 1
            }
            return saved
        }
    }

    private func withWriteTransaction<T>(_ write: () throws -> T) throws -> T {
        guard PQtransactionStatus(handle) == PQTRANS_IDLE else { throw DatabaseError(message: ui("请先结束 SQL 编辑器中的事务。")) }
        _ = try run("BEGIN ISOLATION LEVEL READ COMMITTED READ WRITE")
        do {
            let result = try write()
            _ = try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    private func syncColumns(_ table: DatabaseObject) throws -> [SyncColumn] {
        let metadata = try executeParameters("""
            SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), k.position::text,
                   a.attidentity <> '', a.attgenerated <> '', t.typname, t.typnamespace = 'pg_catalog'::regnamespace,
                   COALESCE(col.collisdeterministic, true), COALESCE(op.opcdefault, true)
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
            JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
            LEFT JOIN LATERAL (
                SELECT x.position, x.coll_oid, x.op_oid
                FROM pg_catalog.pg_index i,
                     unnest(i.indkey::smallint[], i.indcollation::oid[], i.indclass::oid[]) WITH ORDINALITY x(attnum, coll_oid, op_oid, position)
                WHERE i.indrelid = c.oid AND i.indisprimary AND i.indisvalid AND i.indimmediate
                  AND x.position <= i.indnkeyatts AND x.attnum = a.attnum
            ) k ON true
            LEFT JOIN pg_catalog.pg_collation col ON col.oid = k.coll_oid
            LEFT JOIN pg_catalog.pg_opclass op ON op.oid = k.op_oid
            WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind = 'r'
              AND NOT c.relispartition AND NOT c.relrowsecurity
              AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhrelid = c.oid OR i.inhparent = c.oid)
              AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
            """, [table.schema, table.name], limit: Int.max)
        guard !table.isView, metadata.rows.contains(where: { $0[2] != nil }), metadata.rows.allSatisfy({ $0[4] == "f" }) else {
            throw DatabaseError(message: (AppLanguage.english ? "Sync needs an ordinary table with a nondeferrable primary key. Partitions, inheritance, row security and generated columns are unsupported: \(table.label)" : "数据同步需要普通表和有效的非延迟主键，不支持分区、继承、行级安全和生成列：\(table.label)"))
        }
        let supported = Set(["int2", "int4", "int8", "uuid", "text", "varchar", "bpchar", "bool", "bytea", "date", "timestamp", "timestamptz", "numeric", "float4", "float8"])
        guard metadata.rows.filter({ $0[2] != nil }).allSatisfy({ supported.contains($0[5] ?? "") && $0[6] == "t" && $0[7] == "t" && $0[8] == "t" }) else {
            throw DatabaseError(message: (AppLanguage.english ? "Unsafe key type or collation: \(table.label)" : "主键列类型或排序规则无法安全比较：\(table.label)"))
        }
        return metadata.rows.compactMap { row in
            guard let name = row[0], let type = row[1] else { return nil }
            return SyncColumn(name: name, type: type, keyPosition: row[2].flatMap { Int($0) }, identity: row[3] == "t")
        }
    }

    private func configureSyncSession() throws {
        _ = try run("""
            SET LOCAL search_path = pg_catalog;
            SET LOCAL TimeZone = 'UTC';
            SET LOCAL DateStyle = 'ISO, YMD';
            SET LOCAL IntervalStyle = 'iso_8601';
            SET LOCAL extra_float_digits = 3;
            SET LOCAL bytea_output = 'hex';
            SET LOCAL lock_timeout = '5s';
            """)
    }

    func dataSnapshot(_ table: DatabaseObject) throws -> SyncSnapshot {
        try withStructureSnapshot {
            try configureSyncSession()
            let columns = try syncColumns(table)
            let fields = columns.map { Database.identifier($0.name) + "::text" }.joined(separator: ", ")
            let keys = columns.filter { $0.keyPosition != nil }.map { "src." + Database.identifier($0.name) }.joined(separator: ", ")
            let sql = "SELECT \(fields) FROM ONLY \(table.qualifiedName) AS src ORDER BY \(keys) LIMIT \(SyncSnapshot.rowLimit + 1)"
            let result = try run(sql, limit: SyncSnapshot.rowLimit, byteLimit: SyncSnapshot.byteLimit)
            guard !result.truncated else { throw DatabaseError(message: ui("表超过 10,000 行，已停止比较。")) }
            return SyncSnapshot(engine: .postgres, table: table, columns: columns,
                                rows: result.rows.map { $0.map { $0.map { .text(Data($0.utf8)) } ?? .null } })
        }
    }

    func synchronize(_ plan: SyncPlan, selected: Set<Int>) throws -> Int {
        guard plan.engine == .postgres else { throw DatabaseError(message: ui("目标引擎与数据比较不一致。")) }
        return try withWriteTransaction {
            try configureSyncSession()
            _ = try run("LOCK TABLE ONLY \(plan.table.qualifiedName) IN SHARE ROW EXCLUSIVE MODE")
            guard try syncColumns(plan.table) == plan.columns else { throw DatabaseError(message: ui("目标表结构已变化，请重新比较。")) }
            let effects = try executeParameters("""
                SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = $1 AND c.relname = $2 AND (
                  EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t WHERE t.tgrelid = c.oid AND NOT t.tgisinternal AND t.tgenabled <> 'D')
                  OR EXISTS (SELECT 1 FROM pg_catalog.pg_rewrite r WHERE r.ev_class = c.oid AND r.ev_enabled <> 'D')
                  OR EXISTS (SELECT 1 FROM pg_catalog.pg_constraint f WHERE f.confrelid = c.oid AND f.contype = 'f'
                     AND (f.confupdtype IN ('c','n','d') OR f.confdeltype IN ('c','n','d'))))
                """, [plan.table.schema, plan.table.name])
            guard effects.rows.isEmpty else { throw DatabaseError(message: ui("目标表包含写入触发器、规则或被级联外键引用，无法保证只修改所选行。")) }
            return try plan.synchronize(selected) { sql, values in
                let parameters = try values.map { value -> String? in
                    if case .null = value { return nil }
                    guard case .text(let text) = value else { throw DatabaseError(message: ui("数据值类型与 PostgreSQL 不一致。")) }
                    return String(decoding: text, as: UTF8.self)
                }
                return try executeParameters(sql, parameters).changes
            }
        }
    }

    func withStructureSnapshot<T>(_ read: () throws -> T) throws -> T {
        guard PQtransactionStatus(handle) == PQTRANS_IDLE else { throw DatabaseError(message: ui("请先结束 PostgreSQL 编辑器中的事务。")) }
        _ = try run("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
        defer { _ = try? run("ROLLBACK") }
        _ = try run("SET LOCAL search_path = pg_catalog")
        return try read()
    }

    func tableDDL(_ object: DatabaseObject) throws -> String {
        let schema = object.schema ?? "public"
        if object.isView {
            let result = try executeParameters("SELECT pg_catalog.pg_get_viewdef(c.oid, true) FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relname = $2", [schema, object.name])
            guard let def = result.rows.first?[0] else { throw DatabaseError(message: (AppLanguage.english ? "View definition unavailable: \(object.label)" : "找不到视图 \(object.label) 的定义。")) }
            return "CREATE OR REPLACE VIEW \(object.qualifiedName) AS\n\(def)"
        }
        let snapshot = try structureSnapshot(schema: schema)
        guard let table = snapshot.tables.first(where: { $0.name == object.name }) else {
            throw DatabaseError(message: (AppLanguage.english ? "Table definition unavailable: \(object.label)" : "找不到表 \(object.label) 的定义。"))
        }
        var lines = table.columns.map { "    " + $0.definition() }
        if let pk = table.primaryKey {
            if let name = pk.name, let def = pk.definition {
                lines.append("    CONSTRAINT \(Database.identifier(name)) \(def)")
            } else {
                lines.append("    PRIMARY KEY (\(pk.columns.map(Database.identifier).joined(separator: ", ")))")
            }
        }
        for constraint in table.otherConstraints {
            lines.append("    CONSTRAINT \(constraint)")
        }
        var parts = ["CREATE TABLE \(object.qualifiedName) (\n\(lines.joined(separator: ",\n"))\n);"]
        for index in table.indexes where !index.constraintBacked {
            if let suffix = index.postgresSuffix {
                parts.append("CREATE \(index.unique ? "UNIQUE " : "")INDEX \(Database.identifier(index.name)) ON \(object.qualifiedName) \(suffix);")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    func columnNames(for object: DatabaseObject) throws -> [String] {
        let schema = object.schema ?? "public"
        return try executeParameters("""
            SELECT a.attname FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """, [schema, object.name], limit: 1000).rows.compactMap { $0[0] }
    }

    func columnComments(for object: DatabaseObject) throws -> [String: String] {
        let schema = object.schema ?? "public"
        let rows = try executeParameters("""
            SELECT a.attname, pg_catalog.col_description(c.oid, a.attnum)
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped
              AND pg_catalog.col_description(c.oid, a.attnum) IS NOT NULL
            ORDER BY a.attnum
            """, [schema, object.name], limit: 1000).rows
        var map: [String: String] = [:]
        for row in rows where row.count >= 2 {
            if let name = row[0], let raw = row[1]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                map[name.lowercased()] = raw
            }
        }
        return map
    }
}

extension Postgres: SQLDumpDriver {
    func streamInserts(_ object: DatabaseObject, emit: (String) throws -> Void) throws -> Int {
        let info = try executeParameters("""
            SELECT a.attname,a.attidentity FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = $1::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND a.attgenerated = '' ORDER BY a.attnum
            """, [object.qualifiedName], limit: 2048)
        let names = info.rows.compactMap { $0[0] }.map(Database.identifier)
        guard !info.truncated, !names.isEmpty else { throw DatabaseError(message: ui("无法读取可写列。")) }
        let override = info.rows.contains { $0[1] == "a" } ? " OVERRIDING SYSTEM VALUE" : ""
        let prefix = "INSERT INTO \(object.qualifiedName) (\(names.joined(separator: ", ")))\(override) VALUES ("
        let fields = names.map { "pg_catalog.quote_nullable(\($0))" }.joined(separator: ", ")
        let sql = "SELECT \(fields) FROM \(object.qualifiedName)"
        guard PQsendQuery(handle, sql) == 1 else { throw Self.error(PQerrorMessage(handle)) }
        defer { while let rest = PQgetResult(handle) { PQclear(rest) } }
        guard PQsetSingleRowMode(handle) == 1 else { throw DatabaseError(message: ui("无法启用流式读取。")) }
        var count = 0
        while let result = PQgetResult(handle) {
            defer { PQclear(result) }
            switch PQresultStatus(result) {
            case PGRES_SINGLE_TUPLE:
                let values = row(result, 0).compactMap { $0 }
                guard values.count == names.count else { throw DatabaseError(message: ui("转储列数不符。")) }
                try emit(prefix + values.joined(separator: ", ") + ")")
                count += 1
            case PGRES_TUPLES_OK:
                guard Int(String(cString: PQcmdTuples(result))) == count else { throw DatabaseError(message: ui("转储行数不符。")) }
                return count
            default: throw Self.error(PQresultErrorMessage(result))
            }
        }
        throw DatabaseError(message: ui("PostgreSQL 数据流提前结束。"))
    }
}
