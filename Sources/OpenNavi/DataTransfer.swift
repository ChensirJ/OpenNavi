import AppKit
import Foundation
import SwiftUI

enum DataTransferTargetKind: String, CaseIterable, Identifiable {
    case sqlite = "SQLite 文件"
    case postgres = "PostgreSQL"
    case mysql = "MySQL"
    var id: String { rawValue }
}

struct DataTransferOptions {
    var includeData = true
    var dropExisting = false
    var rowLimitPerTable = 50_000
}

struct DataTransferReport: Equatable {
    struct Item: Identifiable, Equatable {
        let id = UUID()
        let table: String
        let rowsTransferred: Int
        let error: String?
    }
    var items: [Item] = []
    var totalRows: Int { items.reduce(0) { $0 + $1.rowsTransferred } }
    var failedCount: Int { items.filter { $0.error != nil }.count }
}

enum DataTransferEngine {
    static func mapType(_ sourceType: String, to target: DataTransferTargetKind) -> String {
        let upper = sourceType.uppercased()
        switch target {
        case .sqlite:
            if upper.contains("INT") || upper.contains("SERIAL") || upper.contains("BOOL") { return "INTEGER" }
            if upper.contains("REAL") || upper.contains("DOUBLE") || upper.contains("FLOAT") || upper.contains("NUM") || upper.contains("DEC") { return "REAL" }
            if upper.contains("BLOB") || upper.contains("BYTEA") || upper.contains("BINARY") { return "BLOB" }
            return "TEXT"
        case .postgres:
            if upper.contains("BIGINT") || upper.contains("BIGSERIAL") { return "BIGINT" }
            if upper.contains("SMALLINT") { return "SMALLINT" }
            if upper.contains("INT") || upper.contains("SERIAL") { return "INTEGER" }
            if upper.contains("BOOL") { return "BOOLEAN" }
            if upper.contains("DEC") || upper.contains("NUM") { return "NUMERIC" }
            if upper.contains("DOUBLE") || upper.contains("FLOAT") || upper.contains("REAL") { return "DOUBLE PRECISION" }
            if upper.contains("JSON") { return "JSONB" }
            if upper.contains("BLOB") || upper.contains("BYTEA") { return "BYTEA" }
            if upper.contains("TIMESTAMP") || upper.contains("DATETIME") { return "TIMESTAMP" }
            if upper == "DATE" { return "DATE" }
            return "TEXT"
        case .mysql:
            if upper.contains("BIGINT") || upper.contains("BIGSERIAL") { return "BIGINT" }
            if upper.contains("SMALLINT") { return "SMALLINT" }
            if upper.contains("INT") || upper.contains("SERIAL") { return "INT" }
            if upper.contains("BOOL") { return "TINYINT(1)" }
            if upper.contains("DEC") || upper.contains("NUM") { return "DECIMAL(18,4)" }
            if upper.contains("DOUBLE") || upper.contains("FLOAT") || upper.contains("REAL") { return "DOUBLE" }
            if upper.contains("JSON") { return "JSON" }
            if upper.contains("BLOB") || upper.contains("BYTEA") { return "LONGBLOB" }
            if upper.contains("TIMESTAMP") || upper.contains("DATETIME") { return "DATETIME" }
            if upper == "DATE" { return "DATE" }
            if upper.contains("VARCHAR") { return sourceType }
            return "TEXT"
        }
    }

    static func createTableSQL(tableName: String, targetSchema: String?, columns: [TableDesignColumn], target: DataTransferTargetKind) -> String {
        let isMySQL = target == .mysql
        let quoteId: (String) -> String = isMySQL ? MySQL.identifier : Database.identifier
        let qualified: String
        if let schema = targetSchema?.trimmingCharacters(in: .whitespacesAndNewlines), !schema.isEmpty, target != .sqlite {
            qualified = "\(quoteId(schema)).\(quoteId(tableName))"
        } else {
            qualified = quoteId(tableName)
        }
        var lines: [String] = columns.map { col in
            var parts = [quoteId(col.name), mapType(col.dataType, to: target)]
            if col.notNull { parts.append("NOT NULL") }
            return "    " + parts.joined(separator: " ")
        }
        let pks = columns.filter(\.primaryKey).map { quoteId($0.name) }
        if !pks.isEmpty {
            lines.append("    PRIMARY KEY (\(pks.joined(separator: ", ")))")
        }
        let suffix = isMySQL ? " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;" : ";"
        return "CREATE TABLE \(qualified) (\n\(lines.joined(separator: ",\n"))\n)\(suffix)"
    }

    static func transfer(
        tables: [DatabaseObject],
        sourceEngine: WorkbenchState.ConnectionKind,
        readSchema: (DatabaseObject) async throws -> [TableDesignColumn],
        readRows: (DatabaseObject, Int) async throws -> QueryResult,
        targetKind: DataTransferTargetKind,
        sqliteURL: URL?,
        postgresTarget: PostgresSettings,
        mysqlTarget: MySQLSettings,
        targetSchema: String,
        options: DataTransferOptions
    ) async throws -> DataTransferReport {
        enum Dest {
            case sqlite(Database)
            case postgres(Postgres)
            case mysql(MySQL)

            func run(_ sql: String) throws {
                switch self {
                case .sqlite(let db): _ = try db.run(sql, limit: 0)
                case .postgres(let db): _ = try db.run(sql, limit: 0)
                case .mysql(let db): _ = try db.run(sql, limit: 0)
                }
            }
        }

        let destination: Dest
        switch targetKind {
        case .sqlite:
            guard let sqliteURL else { throw DatabaseError(message: ui("请选择目标 SQLite 文件。")) }
            destination = .sqlite(try Database(url: sqliteURL, create: true))
        case .postgres:
            destination = .postgres(try Postgres(settings: postgresTarget))
        case .mysql:
            destination = .mysql(try MySQL(settings: mysqlTarget))
        }

        let isMySQL = targetKind == .mysql
        let quoteId: (String) -> String = isMySQL ? MySQL.identifier : Database.identifier
        let cleanSchema = targetSchema.trimmingCharacters(in: .whitespacesAndNewlines)

        var report = DataTransferReport()
        for table in tables {
            do {
                let cols = try await readSchema(table)
                let data = options.includeData ? try await readRows(table, options.rowLimitPerTable) : QueryResult()
                guard !data.truncated, data.rows.count <= options.rowLimitPerTable else {
                    throw DatabaseError(message: ui("源数据超过传输上限，未修改目标表。"))
                }
                guard !cols.isEmpty, !options.includeData || (data.columns == cols.map(\.name) &&
                    data.rows.allSatisfy({ $0.count == cols.count })) else {
                    throw DatabaseError(message: ui("源表结构与数据不一致。"))
                }
                func qualified(_ name: String) -> String {
                    (cleanSchema.isEmpty || targetKind == .sqlite ? "" : quoteId(cleanSchema) + ".") + quoteId(name)
                }
                let target = qualified(table.name)
                let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                let stageName = isMySQL ? "_on_stage_" + suffix : table.name
                let stage = qualified(stageName)
                let createSQL = createTableSQL(tableName: stageName, targetSchema: cleanSchema, columns: cols, target: targetKind)
                var created = false
                var inTransaction = false
                do {
                    if !isMySQL {
                        try destination.run("BEGIN")
                        inTransaction = true
                        if options.dropExisting, case .sqlite(let db) = destination {
                            let name = ResultExporter.sqlLiteral(table.name)
                            let refs = try db.run("SELECT 1 FROM sqlite_schema AS s, pragma_foreign_key_list(s.name) AS f WHERE s.type='table' AND f.\"table\" = \(name) COLLATE NOCASE LIMIT 1")
                            guard refs.rows.isEmpty else { throw DatabaseError(message: ui("不能替换存在外键引用的表。")) }
                        }
                        if options.dropExisting { try destination.run("DROP TABLE IF EXISTS \(target)") }
                    }
                    try destination.run(createSQL)
                    created = true
                    if isMySQL {
                        try destination.run("START TRANSACTION")
                        inTransaction = true
                    }
                    let names = data.columns.map(quoteId).joined(separator: ", ")
                    let insert = "INSERT INTO \(stage) (\(names)) VALUES "
                    for start in stride(from: 0, to: data.rows.count, by: 100) {
                        try Task.checkCancellation()
                        let chunk = data.rows[start..<min(start + 100, data.rows.count)]
                        if case .mysql(let db) = destination {
                            let markers = "(" + Array(repeating: "?", count: cols.count).joined(separator: ",") + ")"
                            let sql = insert + Array(repeating: markers, count: chunk.count).joined(separator: ",")
                            guard try db.executePrepared(sql, chunk.flatMap { $0 }) == chunk.count else {
                                throw DatabaseError(message: ui("写入行数不符。"))
                            }
                        } else {
                            let tuples = chunk.map { "(" + $0.map(ResultExporter.sqlLiteral).joined(separator: ", ") + ")" }
                            try destination.run(insert + tuples.joined(separator: ", "))
                        }
                    }
                    let check = "SELECT COUNT(*) FROM \(stage)"
                    let count: QueryResult
                    switch destination {
                    case .sqlite(let db): count = try db.run(check)
                    case .postgres(let db): count = try db.run(check)
                    case .mysql(let db): count = try db.run(check)
                    }
                    guard count.rows == [[String(data.rows.count)]] else { throw DatabaseError(message: ui("目标行数校验失败。")) }
                    try Task.checkCancellation()
                    try destination.run("COMMIT")
                    inTransaction = false
                    if case .mysql(let db) = destination {
                        var rename = ""
                        if options.dropExisting {
                            func literal(_ text: String) -> String {
                                "CONVERT(X'" + text.utf8.map { String(format: "%02x", $0) }.joined() + "' USING utf8mb4)"
                            }
                            let schema = cleanSchema.isEmpty ? "DATABASE()" : literal(cleanSchema)
                            let filter = "TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(literal(table.name))"
                            let existing = try db.run("SELECT ENGINE FROM information_schema.TABLES WHERE \(filter)")
                            if !existing.rows.isEmpty {
                                let refs = try db.run("SELECT 1 FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA = \(schema) AND REFERENCED_TABLE_NAME = \(literal(table.name)) LIMIT 1")
                                guard existing.rows == [["InnoDB"]], refs.rows.isEmpty else {
                                    throw DatabaseError(message: ui("仅允许替换无外键引用的 InnoDB 表。"))
                                }
                                rename = "\(target) TO \(qualified("_on_backup_" + suffix)), "
                            }
                        }
                        try destination.run("RENAME TABLE \(rename)\(stage) TO \(target)")
                    }
                } catch {
                    if inTransaction { try? destination.run("ROLLBACK") }
                    if isMySQL && created { try? destination.run("DROP TABLE IF EXISTS \(stage)") }
                    throw error
                }
                let transferred = data.rows.count
                report.items.append(.init(table: table.label, rowsTransferred: transferred, error: nil))
            } catch {
                report.items.append(.init(table: table.label, rowsTransferred: 0, error: error.localizedDescription))
            }
        }
        return report
    }
}

final class DataTransferViewModel: ObservableObject {
    @Published var selectedTables: Set<DatabaseObject>
    @Published var targetKind: DataTransferTargetKind = .sqlite
    @Published var sqlitePath = ""
    @Published var postgresTarget = PostgresSettings()
    @Published var mysqlTarget = MySQLSettings()
    @Published var targetSchema = "public"
    @Published var includeData = true
    @Published var dropExisting = false
    @Published var running = false
    @Published var report: DataTransferReport?
    @Published var errorMessage: String?

    init(tables: [DatabaseObject]) {
        self.selectedTables = Set(tables)
    }
}

struct DataTransferView: View {
    @Environment(\.dismiss) private var dismiss
    let sourceLabel: String
    let sourceEngine: WorkbenchState.ConnectionKind
    let tables: [DatabaseObject]
    let runTransfer: @MainActor ([DatabaseObject], DataTransferTargetKind, URL?, PostgresSettings, MySQLSettings, String, DataTransferOptions) async throws -> DataTransferReport

    @StateObject private var vm: DataTransferViewModel

    init(sourceLabel: String, sourceEngine: WorkbenchState.ConnectionKind, tables: [DatabaseObject],
         runTransfer: @escaping @MainActor ([DatabaseObject], DataTransferTargetKind, URL?, PostgresSettings, MySQLSettings, String, DataTransferOptions) async throws -> DataTransferReport) {
        self.sourceLabel = sourceLabel
        self.sourceEngine = sourceEngine
        self.tables = tables
        self.runTransfer = runTransfer
        _vm = StateObject(wrappedValue: DataTransferViewModel(tables: tables))
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(ui("跨库数据传输"), systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard").font(.title3.weight(.semibold))
                Text((AppLanguage.english ? "Source: \(sourceEngine.rawValue) · \(sourceLabel)" : "源：\(sourceEngine.rawValue) · \(sourceLabel)")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()

            HSplitView {
                // Left: Source table checklist
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text((AppLanguage.english ? "Select tables (\(vm.selectedTables.count)/\(tables.count))" : "选择要迁移的表（\(vm.selectedTables.count)/\(tables.count)）")).font(.headline)
                        Spacer()
                        Button(ui("全选")) { vm.selectedTables = Set(tables) }.buttonStyle(.borderless)
                        Button(ui("全不选")) { vm.selectedTables = [] }.buttonStyle(.borderless)
                    }
                    List(tables, id: \.self) { table in
                        Toggle(isOn: Binding(
                            get: { vm.selectedTables.contains(table) },
                            set: { on in if on { vm.selectedTables.insert(table) } else { vm.selectedTables.remove(table) } }
                        )) {
                            Label(table.label, systemImage: "tablecells")
                        }
                    }
                }
                .padding(14)
                .frame(minWidth: 260, idealWidth: 300)

                // Right: Target config & report
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        WorkbenchSegments(ui("目标引擎"), selection: $vm.targetKind, items: DataTransferTargetKind.allCases) { ui($0.rawValue) }
                            .frame(width: 320)

                        GroupBox(ui("目标连接配置")) {
                            VStack(alignment: .leading, spacing: 10) {
                                switch vm.targetKind {
                                case .sqlite:
                                    HStack {
                                        TextField(ui("目标 SQLite 文件路径（不存在将自动新建）"), text: $vm.sqlitePath)
                                            .textFieldStyle(.roundedBorder)
                                        Button(ui("选择…")) { chooseSQLiteTarget() }
                                    }
                                case .postgres:
                                    Form {
                                        TextField(ui("主机"), text: $vm.postgresTarget.host)
                                        TextField(ui("端口"), text: $vm.postgresTarget.port)
                                        TextField(ui("数据库"), text: $vm.postgresTarget.database)
                                        TextField(ui("目标 Schema"), text: $vm.targetSchema)
                                        TextField(ui("用户名"), text: $vm.postgresTarget.user)
                                        SecureField(ui("密码"), text: $vm.postgresTarget.password)
                                        WorkbenchChoice("TLS", selection: $vm.postgresTarget.sslMode, display: { Text(PostgresSettings.sslModeTitle(vm.postgresTarget.sslMode)) }) {
                                            Text(ui("优先加密（不支持则明文）")).tag("prefer")
                                            Text(ui("不加密")).tag("disable")
                                            Text(ui("要求加密（不校验证书）")).tag("require")
                                            Text(ui("验证证书")).tag("verify-ca")
                                            Text(ui("验证证书和主机名")).tag("verify-full")
                                        }
                                    }
                                case .mysql:
                                    Form {
                                        TextField(ui("主机"), text: $vm.mysqlTarget.host)
                                        TextField(ui("端口"), text: $vm.mysqlTarget.port)
                                        TextField(ui("目标数据库"), text: $vm.mysqlTarget.database)
                                        TextField(ui("用户名"), text: $vm.mysqlTarget.user)
                                        SecureField(ui("密码"), text: $vm.mysqlTarget.password)
                                    }
                                }
                            }.padding(6)
                        }

                        GroupBox(ui("迁移选项")) {
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle(ui("同时迁移表数据（超过 50,000 行则跳过整表）"), isOn: $vm.includeData)
                                Toggle(ui("替换已有表（MySQL 保留旧表为 _on_backup_*）"), isOn: $vm.dropExisting)
                            }.padding(6)
                        }

                        if let err = vm.errorMessage {
                            Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                        }

                        if let report = vm.report {
                            GroupBox((AppLanguage.english ? "Transfer report · \(report.totalRows) rows written, \(report.failedCount) tables failed" : "迁移报告（共写入 \(report.totalRows) 行，失败 \(report.failedCount) 张表）")) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(report.items) { item in
                                        HStack {
                                            Image(systemName: item.error == nil ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                                .foregroundStyle(item.error == nil ? .green : .red)
                                            Text(item.table).font(.system(.caption, design: .monospaced))
                                            Spacer()
                                            if let err = item.error {
                                                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(1)
                                            } else {
                                                Text((AppLanguage.english ? "\(item.rowsTransferred) rows" : "\(item.rowsTransferred) 行")).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }.padding(6)
                            }
                        }
                    }.padding(16)
                }
            }
            Divider()
            HStack {
                Spacer()
                if vm.running { ProgressView().controlSize(.small) }
                Button(ui("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(ui("开始传输"), systemImage: "paperplane.fill") { startTransfer() }
                    .buttonStyle(WorkbenchButtonStyle(primary: true))
                    .disabled(vm.running || vm.selectedTables.isEmpty)
            }
            .padding(16).background(WorkbenchPalette.canvas)
        }
        .frame(width: 920, height: 640)
    }

    private func chooseSQLiteTarget() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "transferred.sqlite"
        if panel.runModal() == .OK, let url = panel.url {
            vm.sqlitePath = url.path
        }
    }

    private func startTransfer() {
        vm.running = true
        vm.errorMessage = nil
        vm.report = nil
        let picked = tables.filter { vm.selectedTables.contains($0) }
        let url = vm.sqlitePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : URL(fileURLWithPath: vm.sqlitePath)
        let schema = vm.targetKind == .mysql ? vm.mysqlTarget.database : vm.targetSchema
        let opts = DataTransferOptions(includeData: vm.includeData, dropExisting: vm.dropExisting)
        Task { @MainActor in
            defer { vm.running = false }
            do {
                vm.report = try await runTransfer(picked, vm.targetKind, url, vm.postgresTarget, vm.mysqlTarget, schema, opts)
            } catch {
                vm.errorMessage = error.localizedDescription
            }
        }
    }
}
