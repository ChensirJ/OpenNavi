import Foundation

final class QueryCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?

    func set(_ newAction: (() -> Void)?) {
        lock.lock()
        action = newAction
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let fn = action
        lock.unlock()
        fn?()
    }
}

actor Session {
    private enum Connection {
        case sqlite(Database)
        case postgres(Postgres)
        case mysql(MySQL)
    }
    private var connection: Connection?
    private var pendingSync: (plan: SyncPlan, target: Connection)?
    private var batchSource: BatchSource?
    private let validator = SQLValidator()
    nonisolated let canceller = QueryCanceller()

    nonisolated func cancelActiveQuery() {
        let canceller = self.canceller
        DispatchQueue.global(qos: .userInitiated).async {
            canceller.cancel()
        }
    }

    private func updateCanceller() {
        switch connection {
        case .postgres(let db): canceller.set { db.cancelActiveQuery() }
        case .mysql(let db): canceller.set { db.cancelActiveQuery() }
        case .sqlite, nil: canceller.set(nil)
        }
    }

    private enum BatchSource {
        case sqlite(URL), postgres(PostgresSettings), mysql(MySQLSettings)

        var destination: BatchDestination {
            switch self {
            case .sqlite(let url): return BatchDestination(sqlite: url)
            case .postgres(let settings): return BatchDestination(postgres: settings)
            case .mysql: return BatchDestination(postgres: PostgresSettings())
            }
        }

        func connect() throws -> BatchConnection {
            switch self {
            case .sqlite(let url): return .sqlite(try Database(url: url))
            case .postgres(let settings): return .postgres(try Postgres(settings: settings))
            case .mysql(let settings): return .mysql(try MySQL(settings: settings))
            }
        }
    }

    // Reuse the live connection settings, never the editable connection form.
    func openSibling(_ sibling: Session) async throws -> [DatabaseObject] {
        switch batchSource {
        case .sqlite(let url): return try await sibling.open(url, create: false)
        case .postgres(let settings): return try await sibling.open(settings)
        case .mysql(let settings): return try await sibling.open(settings)
        case nil: throw DatabaseError(message: ui("请先打开数据库。"))
        }
    }

    func open(_ url: URL, create: Bool) async throws -> [DatabaseObject] {
        let database = try Database(url: url, create: create)
        let objects = try database.objects()
        connection = .sqlite(database)
        updateCanceller()
        batchSource = .sqlite(url.standardizedFileURL.resolvingSymlinksInPath())
        await validator.reset()
        return objects
    }

    func open(_ settings: PostgresSettings) async throws -> [DatabaseObject] {
        let database = try Postgres(settings: settings)
        let objects = try database.objects()
        connection = .postgres(database)
        updateCanceller()
        batchSource = .postgres(settings)
        await validator.reset()
        return objects
    }

    func open(_ settings: MySQLSettings) async throws -> [DatabaseObject] {
        let database = try MySQL(settings: settings)
        let objects = try database.objects()
        connection = .mysql(database)
        updateCanceller()
        batchSource = .mysql(settings)
        await validator.reset()
        return objects
    }

    func testPostgresConnection(_ settings: PostgresSettings) throws -> String {
        let probe = try Postgres(settings: settings)
        let result = try probe.run("SELECT current_database(), current_user")
        guard let row = result.rows.first, let database = row[0], let user = row[1] else {
            throw DatabaseError(message: ui("无法读取 PostgreSQL 连接信息。"))
        }
        return "\(database) · \(user)"
    }

    func disconnect() async {
        connection = nil
        updateCanceller()
        pendingSync = nil
        batchSource = nil
        await validator.reset()
    }

    func listDatabases() -> [String] {
        (try? withReconnect {
            switch connection {
            case .postgres(let db): return try db.listDatabases()
            case .mysql(let db): return try db.listDatabases()
            case .sqlite, nil: return []
            }
        }) ?? []
    }

    func switchDatabase(_ databaseName: String) async throws -> (objects: [DatabaseObject], label: String) {
        switch batchSource {
        case .postgres(var settings):
            settings.database = databaseName
            let objects = try await open(settings)
            return (objects, settings.label)
        case .mysql(var settings):
            settings.database = databaseName
            let objects = try await open(settings)
            return (objects, settings.label)
        case .sqlite, nil:
            throw DatabaseError(message: ui("当前引擎不支持切换数据库。"))
        }
    }

    func matchesAutomationConnection(_ settings: PostgresSettings) -> Bool {
        guard case .postgres(let current) = batchSource else { return false }
        return current.connectionParameters == settings.connectionParameters
    }

    func validateSQL(_ statements: [String]) async throws -> Bool? {
        switch batchSource {
        case .sqlite(let url): return try await validator.validate(statements, source: .sqlite(url))
        case .postgres(let settings): return try await validator.validate(statements, source: .postgres(settings))
        case .mysql(let settings): return try await validator.validate(statements, source: .mysql(settings))
        case nil: return nil
        }
    }

    private var isConnectionAlive: Bool {
        switch connection {
        case .sqlite: return true
        case .postgres(let db): return db.isConnected
        case .mysql(let db): return db.isConnected
        case nil: return false
        }
    }

    private func reconnectLiveConnection() throws {
        guard let batchSource else { throw DatabaseError(message: ui("请先打开数据库。")) }
        switch batchSource {
        case .sqlite(let url): connection = .sqlite(try Database(url: url, create: false))
        case .postgres(let settings): connection = .postgres(try Postgres(settings: settings))
        case .mysql(let settings): connection = .mysql(try MySQL(settings: settings))
        }
        updateCanceller()
    }

    private func isDisconnectError(_ error: Error) -> Bool {
        if !isConnectionAlive { return true }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("server closed the connection") ||
            msg.contains("no connection to the server") ||
            msg.contains("terminating connection") ||
            msg.contains("gone away") ||
            msg.contains("lost connection") ||
            msg.contains("broken pipe") ||
            msg.contains("connection reset")
    }

    private func withReconnect<T>(_ work: () throws -> T) throws -> T {
        if connection != nil && !isConnectionAlive {
            try reconnectLiveConnection()
        }
        do {
            return try work()
        } catch {
            guard connection != nil, batchSource != nil, isDisconnectError(error) else { throw error }
            try reconnectLiveConnection()
            return try work()
        }
    }

    func tablePage(_ table: DatabaseObject, page: Int, size: Int, cursor: Postgres.PageCursor? = nil, filter: String = "", sort: [Postgres.PageSort] = [], columnFilter: Postgres.ColumnFilter = Postgres.ColumnFilter()) throws -> (result: QueryResult, paged: Bool, hasPrevious: Bool, gridColumns: [EditColumn]) {
        try withReconnect {
            guard let connection else { throw DatabaseError(message: ui("请先打开数据库。")) }
            let keys: [String]
            let read: (String, Int) throws -> QueryResult
            switch connection {
            case .sqlite(let db):
                let columns = try db.run("PRAGMA main.table_xinfo(\(Database.identifier(table.name)))")
                let primary = columns.rows.filter { (Int($0[5] ?? "0") ?? 0) > 0 }
                keys = primary.allSatisfy { $0[3] == "1" } ? primary.compactMap { row -> (Int, String)? in
                    guard let name = row[1], let rank = Int(row[5] ?? ""), rank > 0 else { return nil }
                    return (rank, name)
                }.sorted { $0.0 < $1.0 }.map(\.1) : []
                read = { try db.run($0, limit: $1) }
            case .postgres(let db):
                let payload = try db.tablePage(table, size: size, cursor: cursor, filter: filter, sort: sort, columnFilter: columnFilter)
                let columns = payload.paged ? (try? db.editColumns(table)) ?? [] : []
                return (payload.result, payload.paged, payload.hasPrevious, columns.map(\.name) == payload.result.columns ? columns : [])
            case .mysql(let db):
                let payload = try db.tablePage(table, size: size, cursor: cursor, filter: filter, sort: sort)
                let columns = payload.paged ? (try? db.editColumns(table)) ?? [] : []
                return (payload.result, payload.paged, payload.hasPrevious, columns.map(\.name) == payload.result.columns ? columns : [])
            }
            guard !table.isView, !keys.isEmpty else { return (try read(table.tablePreviewSQL, 1000), false, false, []) }
            let order = keys.map(Database.identifier).joined(separator: ", ")
            let sql = "SELECT * FROM \(table.qualifiedName) ORDER BY \(order) LIMIT \(size + 1) OFFSET \(page * size)"
            return (try read(sql, size), true, page > 0, [])
        }
    }

    func gridEditSnapshot(_ table: DatabaseObject, names: [String], row: [String?], column: Int) throws -> TableSnapshot {
        try withReconnect {
            if case .mysql(let db) = connection {
                let fields = try db.editColumns(table)
                guard fields.map(\.name) == names, row.count == fields.count, fields.indices.contains(column),
                      fields[column].editable, fields.contains(where: \.primary) else {
                    throw DatabaseError(message: ui("列定义已变化，请刷新表。"))
                }
                return TableSnapshot(object: table, columns: fields, rows: [row], sqliteTokens: nil, truncated: false)
            }
            guard case .postgres(let database) = connection else { throw DatabaseError(message: ui("请先连接 PostgreSQL。")) }
            return try database.gridEditSnapshot(table, names: names, row: row, column: column)
        }
    }

    func saveGridBatch(_ draft: GridEditDraft) throws -> Int {
        if case .mysql(let db) = connection {
            let updates = draft.transactionUpdates()
            let snapshot = updates?.0 ?? TableSnapshot(object: draft.table, columns: draft.columns, rows: [], sqliteTokens: nil, truncated: false)
            return try db.saveEdits(updates?.1 ?? [:], snapshot: snapshot, inserts: draft.inserts)
        }
        guard case .postgres(let database) = connection else { throw DatabaseError(message: ui("请先连接 PostgreSQL。")) }
        return try database.saveGridBatch(draft.table, updates: draft.transactionUpdates(), inserts: draft.inserts)
    }

    func run(_ sql: String) throws -> QueryResult {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.run(sql)
            case .postgres(let database): return try database.run(sql)
            case .mysql(let database): return try database.run(sql)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func testMySQLConnection(_ settings: MySQLSettings) throws -> String {
        let probe = try MySQL(settings: settings)
        let result = try probe.run("SELECT DATABASE(), CURRENT_USER()")
        return result.rows.first.map { "\($0[0] ?? "") · \($0[1] ?? "")" } ?? settings.label
    }

    func runQueryBatch(_ sql: String) throws -> QueryBatch {
        try withReconnect {
            if case .postgres(let database) = connection { return try database.runBatch(sql) }
            if case .mysql(let database) = connection { return try database.runBatch(sql) }
            let result = try run(sql)
            return QueryBatch(summary: result, results: result.columns.isEmpty ? [] : [result])
        }
    }

    func describe(_ object: DatabaseObject) throws -> QueryResult {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.run("PRAGMA main.table_xinfo(\(Database.identifier(object.name)));")
            case .postgres(let database): return try database.describe(object)
            case .mysql(let database): return try database.run("SHOW FULL COLUMNS FROM \(MySQL.qualified(object))")
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func editSnapshot(_ object: DatabaseObject) throws -> TableSnapshot {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.editSnapshot(object)
            case .postgres(let database): return try database.editSnapshot(object)
            case .mysql(let database): return try database.editSnapshot(object)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func saveEdits(_ changes: [Int: RowChange], snapshot: TableSnapshot, inserts: [[String: GridInsertValue]] = []) throws -> Int {
        switch connection {
        case .sqlite(let database): return try database.saveEdits(changes, snapshot: snapshot, inserts: inserts)
        case .postgres(let database): return try database.saveGridBatch(snapshot.object, updates: (snapshot, changes), inserts: inserts)
        case .mysql(let database): return try database.saveEdits(changes, snapshot: snapshot, inserts: inserts)
        case nil: throw DatabaseError(message: ui("请先打开数据库。"))
        }
    }

    func objects() throws -> [DatabaseObject] {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.objects()
            case .postgres(let database): return try database.objects()
            case .mysql(let database): return try database.objects()
            case nil: return []
            }
        }
    }

    func backupSQLite(to url: URL) throws {
        guard case .sqlite(let database) = connection else { throw DatabaseError(message: ui("请先打开 SQLite 数据库。")) }
        try database.backup(to: url)
    }

    func compareSQLite(target url: URL) throws -> [StructureChange] {
        guard case .sqlite(let source) = connection else { throw DatabaseError(message: ui("请先打开作为源的 SQLite 数据库。")) }
        let target = try Database(url: url, readOnly: true)
        return try StructureComparison.compare(source: source.structureSnapshot(), target: target.structureSnapshot())
    }

    func comparePostgres(sourceSchema: String, target settings: PostgresSettings, targetSchema: String) throws -> [StructureChange] {
        guard case .postgres(let source) = connection else { throw DatabaseError(message: ui("请先连接作为源的 PostgreSQL 数据库。")) }
        let target = try Postgres(settings: settings)
        return try StructureComparison.compare(source: source.structureSnapshot(schema: sourceSchema),
                                               target: target.structureSnapshot(schema: targetSchema))
    }

    func compareSQLiteData(sourceTable: DatabaseObject, target url: URL) throws -> SyncPlan {
        guard case .sqlite(let source) = connection else { throw DatabaseError(message: ui("请先打开源 SQLite 数据库。")) }
        pendingSync = nil
        let target = try Database(url: url)
        let plan = try SyncPlan.compare(source.dataSnapshot(sourceTable), target.dataSnapshot(sourceTable))
        pendingSync = (plan, .sqlite(target))
        return plan
    }

    func comparePostgresData(sourceTable: DatabaseObject, target settings: PostgresSettings, targetSchema: String, targetTable: String) throws -> SyncPlan {
        guard case .postgres(let source) = connection else { throw DatabaseError(message: ui("请先连接源 PostgreSQL 数据库。")) }
        pendingSync = nil
        let target = try Postgres(settings: settings)
        let destination = DatabaseObject(schema: targetSchema, name: targetTable, isView: false)
        let plan = try SyncPlan.compare(source.dataSnapshot(sourceTable), target.dataSnapshot(destination))
        pendingSync = (plan, .postgres(target))
        return plan
    }

    func applySync(_ id: UUID, selected: Set<Int>) throws -> Int {
        guard let pendingSync, pendingSync.plan.id == id else { throw DatabaseError(message: ui("数据比较已失效，请重新比较。")) }
        // Release the target on both commit and failure. A stale preview cannot be submitted again.
        defer { self.pendingSync = nil }
        switch pendingSync.target {
        case .sqlite(let target): return try target.synchronize(pendingSync.plan, selected: selected)
        case .postgres(let target): return try target.synchronize(pendingSync.plan, selected: selected)
        case .mysql(let target): return try target.synchronize(pendingSync.plan, selected: selected)
        }
    }

    func discardSync(_ id: UUID) {
        if pendingSync?.plan.id == id { pendingSync = nil }
    }

    func runBatch(_ id: UUID) throws -> BatchRun {
        guard let batchSource else { throw DatabaseError(message: ui("请打开作业绑定的数据库。")) }
        return try BatchRunner.run(id, on: batchSource.destination, store: .shared, connect: batchSource.connect)
    }

    func authorizeScheduledBatch(_ job: BatchJob) throws {
        guard case .postgres(let settings) = batchSource, BatchDestination(postgres: settings) == job.destination else {
            throw DatabaseError(message: ui("请先用密码打开此 PostgreSQL 作业绑定的连接。"))
        }
        try SchedulerKeychain().save(settings.password, for: job)
    }

    func importCSV(_ url: URL, into object: DatabaseObject) throws -> Int {
        let rows = try CSVInput(url: url)
        switch connection {
        case .sqlite(let database): return try database.importRows(rows, into: object.name)
        case .postgres(let database): return try database.importRows(rows, into: object)
        case .mysql(let database): return try database.importRows(rows, into: object)
        case nil: throw DatabaseError(message: ui("请先打开数据库。"))
        }
    }

    func tableDDL(_ object: DatabaseObject) throws -> String {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.tableDDL(object)
            case .postgres(let database): return try database.tableDDL(object)
            case .mysql(let database): return try database.tableDDL(object)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func erModel(title: String) throws -> ERModel {
        try withReconnect {
            switch connection {
            case .sqlite(let database): return try database.erModel(title: title)
            case .postgres(let database): return try database.erModel(title: title)
            case .mysql(let database): return try database.erModel(title: title)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func designColumns(for object: DatabaseObject) throws -> [TableDesignColumn] {
        try withReconnect {
            switch connection {
            case .sqlite(let database):
                let rows = try database.run("PRAGMA main.table_xinfo(\(Database.identifier(object.name)))", limit: 1000).rows
                return rows.compactMap { row in
                    guard let name = row[1] else { return nil }
                    return TableDesignColumn(originalName: name, name: name, dataType: (row[2] ?? "TEXT").isEmpty ? "TEXT" : (row[2] ?? "TEXT"),
                                             notNull: row[3] == "1", primaryKey: (Int(row[5] ?? "0") ?? 0) > 0, defaultValue: row[4] ?? "")
                }
            case .postgres(let database):
                let schema = object.schema ?? "public"
                let snapshot = try database.structureSnapshot(schema: schema)
                guard let table = snapshot.tables.first(where: { $0.name == object.name }) else {
                    throw DatabaseError(message: (AppLanguage.english ? "Cannot read schema: \(object.label)" : "无法读取表结构：\(object.label)"))
                }
                let pkSet = Set(table.primaryKey?.columns ?? [])
                let described = try? database.describe(object)
                var commentsByCol: [String: String] = [:]
                if let rows = described?.rows {
                    for row in rows where row.count > 4 {
                        if let colName = row[0], let comment = row[4] { commentsByCol[colName] = comment }
                    }
                }
                return table.columns.map { col in
                    TableDesignColumn(originalName: col.name, name: col.name, dataType: col.type,
                                      notNull: col.notNull, primaryKey: pkSet.contains(col.name),
                                      defaultValue: col.defaultSQL ?? "", comment: commentsByCol[col.name] ?? "")
                }
            case .mysql(let database):
                let schemaCond = object.schema.map { "TABLE_SCHEMA = '\($0.replacingOccurrences(of: "'", with: "''"))'" } ?? "TABLE_SCHEMA = DATABASE()"
                let tableName = object.name.replacingOccurrences(of: "'", with: "''")
                let rows = try database.run("SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_KEY, COLUMN_DEFAULT, EXTRA, COLUMN_COMMENT FROM information_schema.columns WHERE \(schemaCond) AND TABLE_NAME = '\(tableName)' ORDER BY ORDINAL_POSITION", limit: 1000).rows
                return rows.compactMap { row in
                    guard let name = row[0] else { return nil }
                    return TableDesignColumn(originalName: name, name: name, dataType: row[1] ?? "VARCHAR(255)",
                                             notNull: row[2] == "NO", primaryKey: row[3] == "PRI",
                                             autoIncrement: row[5]?.localizedCaseInsensitiveContains("auto_increment") == true,
                                             unique: row[3] == "UNI", defaultValue: row[4] ?? "",
                                             comment: row.count > 6 ? (row[6] ?? "") : "")
                }
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func explain(_ sql: String) throws -> QueryResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DatabaseError(message: ui("请输入要分析的 SQL。")) }
        let explainSQL: String
        switch connection {
        case .sqlite: explainSQL = "EXPLAIN QUERY PLAN \(trimmed)"
        case .postgres: explainSQL = "EXPLAIN (FORMAT TEXT) \(trimmed)"
        case .mysql: explainSQL = "EXPLAIN \(trimmed)"
        case nil: throw DatabaseError(message: ui("请先打开数据库。"))
        }
        return try run(explainSQL)
    }

    private func dumpDriver() throws -> any SQLDumpDriver {
        switch connection {
        case .sqlite(let db): return db
        case .postgres(let db): return db
        case .mysql(let db): return db
        case nil: throw DatabaseError(message: ui("请先打开数据库。"))
        }
    }

    func dumpSQL(objects: [DatabaseObject], includeData: Bool = true, to url: URL) throws -> Int {
        if case .sqlite(let source) = batchSource,
           source == url.standardizedFileURL.resolvingSymlinksInPath() {
            throw DatabaseError(message: ui("不能覆盖当前数据库。"))
        }
        return try SQLDump.write(try dumpDriver(), objects, includeData, to: url)
    }

    #if WORKBENCH_DATABASE_TEST
    func dumpSQL(objects: [DatabaseObject], includeData: Bool) throws -> String {
        var sql = ""
        _ = try SQLDump.emit(try dumpDriver(), objects, includeData) { sql += $0 }
        return sql
    }
    #endif

    func columnNames(for object: DatabaseObject) -> [String] {
        (try? withReconnect {
            switch connection {
            case .sqlite(let db): return try db.columnNames(for: object)
            case .postgres(let db): return try db.columnNames(for: object)
            case .mysql(let db): return try db.columnNames(for: object)
            case nil: return []
            }
        }) ?? []
    }

    func columnComments(for object: DatabaseObject) -> [String: String] {
        (try? withReconnect {
            switch connection {
            case .postgres(let db): return try db.columnComments(for: object)
            case .mysql(let db): return try db.columnComments(for: object)
            case .sqlite, nil: return [:]
            }
        }) ?? [:]
    }

    func completionWords(for objects: [DatabaseObject]) -> [String] {
        // Table columns are loaded on-demand per referenced table in SQL editor to keep connection instant.
        Array(Set(objects.map(\.name))).sorted()
    }

    func extraObjects() -> [ExtraDatabaseObject] {
        (try? withReconnect {
            switch connection {
            case .sqlite(let db): return try db.extraObjects()
            case .postgres(let db): return try db.extraObjects()
            case .mysql(let db): return try db.extraObjects()
            case nil: return []
            }
        }) ?? []
    }

    func serverMonitorSnapshot(title: String) throws -> ServerMonitorSnapshot {
        try withReconnect {
            switch connection {
            case .sqlite(let db): return try db.serverMonitorSnapshot(title: title)
            case .postgres(let db): return try db.serverMonitorSnapshot(title: title)
            case .mysql(let db): return try db.serverMonitorSnapshot(title: title)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }

    func killProcess(id: String, terminate: Bool) throws {
        switch connection {
        case .postgres(let db): try db.cancelBackend(pid: id, terminate: terminate)
        case .mysql(let db): try db.killProcess(id: id, queryOnly: !terminate)
        case .sqlite, nil: throw DatabaseError(message: ui("当前引擎不支持终止进程。"))
        }
    }

    func sqliteMaintain(_ sql: String) throws -> String {
        guard case .sqlite(let db) = connection else { throw DatabaseError(message: ui("仅支持 SQLite 维护操作。")) }
        let res = try db.run(sql)
        if let first = res.rows.first?[0] { return "\(sql)：\(first)" }
        return (AppLanguage.english ? "\(sql) completed." : "\(sql) 执行完成。")
    }

    func compareMySQL(sourceSchema: String, target settings: MySQLSettings, targetSchema: String) throws -> [StructureChange] {
        guard case .mysql(let source) = connection else { throw DatabaseError(message: ui("请先连接作为源的 MySQL 数据库。")) }
        let target = try MySQL(settings: settings)
        return try StructureComparison.compare(source: source.structureSnapshot(schema: sourceSchema),
                                               target: target.structureSnapshot(schema: targetSchema))
    }

    func compareMySQLData(sourceTable: DatabaseObject, target settings: MySQLSettings, targetSchema: String, targetTable: String) throws -> SyncPlan {
        guard case .mysql(let source) = connection else { throw DatabaseError(message: ui("请先连接源 MySQL 数据库。")) }
        pendingSync = nil
        let target = try MySQL(settings: settings)
        let destination = DatabaseObject(schema: targetSchema, name: targetTable, isView: false)
        let plan = try SyncPlan.compare(source.dataSnapshot(sourceTable), target.dataSnapshot(destination))
        pendingSync = (plan, .mysql(target))
        return plan
    }

    func listUsers() throws -> [DatabaseUserEntry] {
        try withReconnect {
            switch connection {
            case .postgres(let db): return try db.listUsers()
            case .mysql(let db): return try db.listUsers()
            case .sqlite, nil: return []
            }
        }
    }

    func readTableRows(_ table: DatabaseObject, limit: Int) throws -> QueryResult {
        try withReconnect {
            switch connection {
            case .sqlite(let db): return try db.run("SELECT * FROM \(table.qualifiedName) LIMIT \(limit + 1)", limit: limit, byteLimit: SyncSnapshot.byteLimit)
            case .postgres(let db): return try db.run("SELECT * FROM \(table.qualifiedName) LIMIT \(limit + 1)", limit: limit, byteLimit: SyncSnapshot.byteLimit)
            case .mysql(let db): return try db.run("SELECT * FROM \(MySQL.qualified(table)) LIMIT \(limit + 1)", limit: limit)
            case nil: throw DatabaseError(message: ui("请先打开数据库。"))
            }
        }
    }
}

