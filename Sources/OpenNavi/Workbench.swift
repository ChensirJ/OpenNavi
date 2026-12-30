import AppKit
import Security
import SwiftUI
import UniformTypeIdentifiers

#if !WORKBENCH_DATABASE_TEST
@main
enum WorkbenchEntry {
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == "--batch-scheduler" else {
            WorkbenchApp.main()
            return
        }
        guard (3...4).contains(arguments.count), arguments[2].hasPrefix("/") else {
            fputs("Usage: OpenNavi --batch-scheduler ABSOLUTE_STORE [ABSOLUTE_KEYCHAIN]\n", stderr)
            exit(64)
        }
        // The same executable runs headless; a locked keychain must never wait for a GUI prompt.
        SecKeychainSetUserInteractionAllowed(false)
        do {
            let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
            let customKeychain = arguments.count == 4 ? URL(fileURLWithPath: arguments[3]) : nil
            try ScheduledBatchWorker.tick(store: BatchStore(directory: directory), keychain: SchedulerKeychain(customURL: customKeychain))
        } catch {
            fputs("\(Date().ISO8601Format()) \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}

struct WorkbenchApp: App {
    var body: some Scene {
        WindowGroup { WorkbenchWindow().environment(\.locale, AppLanguage.locale) }
            .defaultSize(width: 1050, height: 720)
            .commands { WorkbenchCommands(); CommandGroup(after: .appSettings) { LanguageMenu() } }
    }
}

private struct WorkbenchWindow: View {
    @StateObject private var model = WorkbenchState()

    var body: some View {
        WorkbenchView(model: model).task { await OpenNaviAutomation.serveIfEnabled(model) }
    }
}

#endif

final class WorkbenchState: ObservableObject {
    private let profileDefaults: UserDefaults
    private(set) var session = Session()
    private struct TabConnection {
        let session: Session
        let label: String?
        let objects: [DatabaseObject]
        let selectedTable: DatabaseObject?
        let sqlite: Bool
        let engine: ConnectionKind
        let color: ConnectionColor?
        let destination: BatchDestination?
        let postgres: PostgresSettings
        let mysql: MySQLSettings
        let feedback: StatusFeedback
        let tableTab: TableTab
        let completionWords: [String]
        let tableColumnsCache: [String: [String]]
        let availableDatabases: [String]
        let extraObjects: [ExtraDatabaseObject]
    }
    private var inactiveConnections: [String: TabConnection] = [:]
    @Published var connectionLabel: String?
    @Published var objects: [DatabaseObject] = []
    @Published var selectedTable: DatabaseObject?
    @Published var sql = "SELECT 1;"
    @Published var queryTabs = [ui("查询 1")]
    @Published var activeQueryTab = ui("查询 1")
    @Published var tabToClose: String?
    private weak var focusBeforeTabClose: NSView?
    private var nextQueryNumber = 2
    private var querySQL = [ui("查询 1"): "SELECT 1;"]
    private struct QueryOutput {
        let batch: QueryBatch?
        let resultIndex: Int
        let result: QueryResult
        let filter: String
        let appliedFilter: String
        let sort: [Postgres.PageSort]
        let columnFilter: Postgres.ColumnFilter
        let page: Int
        let mode: ResultMode
        let formRow: Int
        let table: DatabaseObject?
        let hasPrevious: Bool
        let gridColumns: [EditColumn]
        let columnComments: [String: String]
    }
    private var queryOutputs: [String: QueryOutput] = [:]
    @Published var selection = NSRange(location: 0, length: 0)
    struct ResultCellCoord: Equatable { let row: Int; let column: Int }
    @Published var resultGeneration = 0
    @Published var selectedResultCell: ResultCellCoord?
    @Published var result = QueryResult() {
        didSet {
            resultGeneration &+= 1
            selectedResultCell = nil
        }
    }
    @Published private(set) var queryBatch: QueryBatch?
    @Published private(set) var queryResultIndex = 0
    @Published var busy = false
    struct StatusFeedback {
        enum Kind { case information, warning, error }
        let message: String
        var kind: Kind = .information
    }
    @Published private(set) var feedback = StatusFeedback(message: ui("选择要连接的数据库。"))
    var status: String {
        get { feedback.message }
        set { feedback = StatusFeedback(message: newValue) }
    }

    func reportStatus(_ message: String, kind: StatusFeedback.Kind) {
        feedback = StatusFeedback(message: message, kind: kind)
    }
    @Published var failure: String?
    @Published var showPostgres = false
    @Published var connectionKind = ConnectionKind.postgres
    @Published var showBackup = false
    struct SQLFeedback {
        let message: String
        let icon: String
        var error = false
        var errorLine: Int? = nil
    }
    @Published var sqlFeedback = SQLFeedback(message: ui("等待输入 SQL。"), icon: "text.badge.checkmark")
    @Published private(set) var backupError: String?
    @Published private(set) var sqliteFiles: [URL] = []
    enum ConnectionKind: String, CaseIterable { case postgres = "PostgreSQL", mysql = "MySQL", sqlite = "SQLite", redis = "Redis" }
    @Published var postgres = PostgresSettings()
    @Published var mysql = MySQLSettings()
    @Published var redis = RedisSettings()
    @Published var sqliteOpen = false
    @Published var activeEngine: ConnectionKind = .sqlite
    @Published var connectionColor: ConnectionColor?
    @Published private(set) var mysqlProfiles: [MySQLSettings] = []
    @Published private(set) var redisProfiles: [RedisSettings] = []
    @Published var redisAutoConnect = false
    @Published var tableDesigner: TableDesignerState?
    @Published var tableDDL: TableDDLPayload?
    @Published var erModel: ERModel?
    @Published var showQueryHistory = false
    @Published var showSnippets = false
    @Published var cellInspector: CellInspectorPayload?
    @Published var tablePendingDrop: DatabaseObject?
    @Published var tablePendingTruncate: DatabaseObject?
    @Published var lastDurationMs: Int?
    @Published var completionWords: [String] = []
    @Published var tableColumnsCache: [String: [String]] = [:]
    @Published var resultColumnComments: [String: String] = [:]
    private var tableColumnCommentsCache: [String: [String: String]] = [:]
    @Published var availableDatabases: [String] = []
    @Published var jumpToLineRequest: (id: Int, line: Int)?
    private var nextJumpID = 1
    @Published var extraObjects: [ExtraDatabaseObject] = []

    var canCancelActiveQuery: Bool { busy && activeEngine != .sqlite && connectionLabel != nil }

    func cancelActiveQuery() {
        guard canCancelActiveQuery else { return }
        status = ui("正在停止查询…")
        session.cancelActiveQuery()
    }

    func requestJumpToLine(_ line: Int) {
        jumpToLineRequest = (nextJumpID, line)
        nextJumpID += 1
    }

    var currentDatabaseName: String {
        switch activeEngine {
        case .postgres: return postgres.database
        case .mysql: return mysql.database
        case .sqlite, .redis: return ""
        }
    }

    func fetchColumnComments(for table: DatabaseObject) async -> [String: String] {
        let key = table.label.lowercased()
        if let cached = tableColumnCommentsCache[key] { return cached }
        let fetched = await session.columnComments(for: table)
        tableColumnCommentsCache[key] = fetched
        return fetched
    }

    func fetchColumnComments(forSQL sql: String) async -> [String: String] {
        let refs = SQLCompletionEngine.referencedTableNames(in: sql)
        guard !refs.isEmpty else { return [:] }
        var merged: [String: String] = [:]
        for ref in refs.prefix(5) {
            let lower = ref.lowercased()
            let bare = lower.split(separator: ".").last.map(String.init) ?? lower
            guard let target = objects.first(where: { $0.label.lowercased() == lower || $0.name.lowercased() == bare }) else { continue }
            let comments = await fetchColumnComments(for: target)
            for (k, v) in comments where merged[k] == nil {
                merged[k] = v
            }
        }
        return merged
    }

    @MainActor func switchDatabase(_ name: String) async {
        guard !busy, gridEdit == nil, !name.isEmpty, name != currentDatabaseName else { return }
        busy = true
        defer { busy = false }
        do {
            let switched = try await session.switchDatabase(name)
            if activeEngine == .postgres { postgres.database = name }
            else if activeEngine == .mysql { mysql.database = name }
            objects = switched.objects
            selectedTable = nil
            tableColumnsCache = [:]
            tableColumnCommentsCache = [:]
            resultColumnComments = [:]
            completionWords = await session.completionWords(for: switched.objects)
            extraObjects = await session.extraObjects()
            availableDatabases = await session.listDatabases()
            updateConnectionLabel(switched.label)
            status = (AppLanguage.english ? "Switched to \(name) · \(switched.objects.count) tables or views" : "已切换至 \(name) · \(switched.objects.count) 个表或视图")
        } catch {
            failure = error.localizedDescription
        }
    }
    enum ObjectCategoryFilter: String, CaseIterable {
        case tablesAndViews = "表/视图"
        case functions = "函数"
        case triggers = "触发器"
        case indexes = "索引"
        case sequences = "序列"
    }
    @Published var objectFilter: ObjectCategoryFilter = .tablesAndViews
    @Published var showServerMonitor = false
    @Published var dataGenerator: DataGeneratorPayload?
    @Published var showDataTransfer = false
    @Published var showRedis = false
    @Published var showUserManager = false
    @Published var showCompareMySQL = false
    @Published var compareMySQLTarget = MySQLSettings()
    @Published var savePasswordToKeychain = true
    @Published var columnWidths: [String: CGFloat] = [:]
    @Published var tableEditor: TableEditorState?

    func columnWidth(for column: String, index: Int) -> CGFloat {
        if let custom = columnWidths[column] { return custom }
        var maxLen = column.count
        for row in result.rows.prefix(20) {
            if index < row.count, let val = row[index] {
                maxLen = max(maxLen, min(val.count, 36))
            }
        }
        return min(300, max(108, CGFloat(maxLen) * 8.5 + 42))
    }
    @Published var structureReview: StructureReviewState?
    @Published var dataReview: DataReviewState?
    @Published var batchDestination: BatchDestination?
    @Published var showBatchJobs = false
    @Published var showDashboard = false
    @Published var showComparePostgres = false
    @Published var dataSourceTable: DatabaseObject?
    @Published var dataTargetTable = ""
    @Published var sourceSchema = "public"
    @Published var targetSchema = "public"
    @Published var compareTarget = PostgresSettings()
    @Published var rememberPostgres = false
    @Published var testingPostgres = false
    @Published var postgresTestMessage: String?
    @Published var postgresTestFailed = false
    @Published private(set) var postgresProfiles: [PostgresSettings] = []
    @Published var profileGroupFilter: ProfileGroupFilter = .all
    @Published var objectSearch = ""

    init(profileDefaults: UserDefaults = .standard) {
        self.profileDefaults = profileDefaults
    }
    @Published var resultMode = ResultMode.table
    @Published var chartKind = ResultChartView.ChartKind.bar
    @Published var tableTab: TableTab = .data
    @Published var resultFilter = ""
    @Published var appliedTableFilter = ""
    @Published var tableSort: [Postgres.PageSort] = []
    @Published var appendNextSort = false
    @Published var columnFilter = Postgres.ColumnFilter()
    @Published var columnFilterDraft: Postgres.ColumnFilter?
    @Published var columnFilterError: String?
    @Published private(set) var gridEdit: GridEditDraft?
    @Published private(set) var gridColumns: [EditColumn] = []
    var gridEditableColumns: Set<String> { Set(gridColumns.filter { $0.editable && !$0.primary }.map(\.name)) }
    var canAddGridRow: Bool { pagedTable != nil && gridColumns.contains(where: \.hasInsertPrivilege) }
    @Published var resultPage = 0
    @Published var pagedTable: DatabaseObject?
    @Published var hasPreviousTablePage = false
    let resultPageSize = 100

    enum ResultMode: String, CaseIterable { case table = "表格", chart = "图表", record = "单行表单" }
    @Published private(set) var formRow = 0
    enum TableTab { case data, structure }

    enum ProfileGroupFilter: Hashable {
        var title: String {
            switch self {
            case .all: return ui("全部连接")
            case .ungrouped: return ui("未分组")
            case .named(let name): return name
            }
        }
        case all
        case ungrouped
        case named(String)
    }

    private struct ProfileArchive: Codable {
        static let maximumBytes = 1024 * 1024
        let version: Int
        let profiles: [PostgresSettings]
    }

    var postgresProfileGroups: [String] {
        Set(postgresProfiles.compactMap(\.profileGroup)).sorted { left, right in
            left.localizedStandardCompare(right) == .orderedAscending
        }
    }

    var visiblePostgresProfiles: [PostgresSettings] {
        switch profileGroupFilter {
        case .all: return postgresProfiles
        case .ungrouped: return postgresProfiles.filter { $0.profileGroup == nil }
        case .named(let group): return postgresProfiles.filter { $0.profileGroup == group }
        }
    }

    func loadProfiles() {
        let data = profileDefaults.data(forKey: "postgresProfiles")
        let profiles = data.flatMap { try? JSONDecoder().decode([PostgresSettings].self, from: $0) } ?? []
        postgresProfiles = profiles.map { profile in
            var upgraded = profile
            if upgraded.profileIdentifier == nil { upgraded.profileIdentifier = UUID() }
            return upgraded
        }
        if profiles != postgresProfiles { persistProfiles() }
        resetMissingProfileGroup()
        loadMySQLProfiles()
        loadRedisProfiles()
    }

    func loadRedisProfiles() {
        let data = profileDefaults.data(forKey: "redisProfiles")
        let profiles = data.flatMap { try? JSONDecoder().decode([RedisSettings].self, from: $0) } ?? []
        redisProfiles = profiles.map { profile in
            var upgraded = profile
            if upgraded.profileIdentifier == nil { upgraded.profileIdentifier = UUID() }
            return upgraded
        }
    }

    func saveRedisDraft() {
        guard !busy, !testingPostgres else { return }
        guard let port = UInt16(redis.port), port > 0, !redis.host.isEmpty else {
            postgresTestFailed = true
            postgresTestMessage = ui("请填写有效的 Redis 主机和端口。")
            return
        }
        loadRedisProfiles()
        var stored = redis
        stored.password = ""
        stored.profileName = stored.profileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if stored.profileName?.isEmpty == true { stored.profileName = nil }
        if stored.profileIdentifier == nil { stored.profileIdentifier = UUID() }
        let id = stored.profileIdentifier!
        redisProfiles.removeAll { $0.profileIdentifier == id }
        redisProfiles.insert(stored, at: 0)
        if let encoded = try? JSONEncoder().encode(redisProfiles) {
            profileDefaults.set(encoded, forKey: "redisProfiles")
        }
        if savePasswordToKeychain {
            try? ConnectionKeychain.save(password: redis.password, engine: "redis", profileID: id.uuidString)
        }
        redis.profileIdentifier = id
        redis.profileName = stored.profileName
        postgresTestFailed = false
        postgresTestMessage = (AppLanguage.english ? "Saved Redis profile: \(stored.profileName ?? stored.label)" : "已保存 Redis 配置：\(stored.profileName ?? stored.label)")
    }

    func removeRedisProfile(_ settings: RedisSettings) {
        loadRedisProfiles()
        if let id = settings.profileIdentifier {
            ConnectionKeychain.delete(engine: "redis", profileID: id.uuidString)
            redisProfiles.removeAll { $0.profileIdentifier == id }
        }
        if let encoded = try? JSONEncoder().encode(redisProfiles) {
            profileDefaults.set(encoded, forKey: "redisProfiles")
        }
    }

    func loadMySQLProfiles() {
        let data = profileDefaults.data(forKey: "mysqlProfiles")
        let profiles = data.flatMap { try? JSONDecoder().decode([MySQLSettings].self, from: $0) } ?? []
        mysqlProfiles = profiles.map { profile in
            var upgraded = profile
            if upgraded.profileIdentifier == nil { upgraded.profileIdentifier = UUID() }
            return upgraded
        }
    }

    func saveMySQLDraft() {
        guard !busy, !testingPostgres else { return }
        do {
            try mysql.validateConnectionParameters()
            loadMySQLProfiles()
            var stored = mysql
            stored.password = ""
            stored.profileName = stored.profileName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if stored.profileName?.isEmpty == true { stored.profileName = nil }
            stored.profileGroup = stored.profileGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
            if stored.profileGroup?.isEmpty == true { stored.profileGroup = nil }
            if stored.profileIdentifier == nil { stored.profileIdentifier = UUID() }
            mysqlProfiles.removeAll { $0.profileID == stored.profileID }
            mysqlProfiles.insert(stored, at: 0)
            if let encoded = try? JSONEncoder().encode(mysqlProfiles) {
                profileDefaults.set(encoded, forKey: "mysqlProfiles")
            }
            if savePasswordToKeychain, let id = stored.profileIdentifier {
                try? ConnectionKeychain.save(password: mysql.password, engine: "mysql", profileID: id.uuidString)
            }
            mysql.profileIdentifier = stored.profileIdentifier
            mysql.profileName = stored.profileName
            mysql.profileGroup = stored.profileGroup
            postgresTestFailed = false
            postgresTestMessage = (AppLanguage.english ? "Saved MySQL profile: \(stored.profileDisplayName)" : "已保存 MySQL 配置：\(stored.profileDisplayName)")
        } catch {
            postgresTestFailed = true
            postgresTestMessage = error.localizedDescription
        }
    }

    func removeMySQLProfile(_ settings: MySQLSettings) {
        loadMySQLProfiles()
        if let id = settings.profileIdentifier {
            ConnectionKeychain.delete(engine: "mysql", profileID: id.uuidString)
        }
        mysqlProfiles.removeAll { $0.profileID == settings.profileID }
        if let encoded = try? JSONEncoder().encode(mysqlProfiles) {
            profileDefaults.set(encoded, forKey: "mysqlProfiles")
        }
    }

    func showConnectionManager(_ kind: ConnectionKind) {
        connectionKind = kind
        loadProfiles()
        loadSQLiteFiles()
        postgresTestMessage = nil
        showPostgres = true
    }

    func reloadSaved() { loadProfiles(); loadSQLiteFiles() }

    private func loadSQLiteFiles() {
        sqliteFiles = (profileDefaults.stringArray(forKey: "sqliteConnections") ?? []).map { URL(fileURLWithPath: $0) }
    }

    func forgetSQLiteFile(_ url: URL) {
        loadSQLiteFiles()
        sqliteFiles.removeAll { $0 == url }
        profileDefaults.set(sqliteFiles.map(\.path), forKey: "sqliteConnections")
    }

    @MainActor func connectSQLiteFile(_ input: URL, create: Bool = false, direct: Bool = false) async {
        guard !busy, gridEdit == nil, (direct || showPostgres), connectionKind == .sqlite else { return }
        let url = input.standardizedFileURL.resolvingSymlinksInPath()
        busy = true
        postgresTestMessage = nil
        defer { busy = false }
        do {
            objects = try await session.open(url, create: create)
            updateConnectionLabel(url.lastPathComponent)
            sqliteOpen = true
            activeEngine = .sqlite
            connectionColor = nil
            selectedTable = nil
            batchDestination = BatchDestination(sqlite: url)
            completionWords = await session.completionWords(for: objects)
            tableColumnsCache = [:]
            availableDatabases = []
            extraObjects = await session.extraObjects()
            loadSQLiteFiles()
            sqliteFiles.removeAll { $0 == url }
            sqliteFiles.insert(url, at: 0)
            profileDefaults.set(sqliteFiles.map(\.path), forKey: "sqliteConnections")
            status = (AppLanguage.english ? "Opened \(url.lastPathComponent) · \(objects.count) tables or views" : "已打开 \(url.lastPathComponent) · \(objects.count) 个表或视图")
            showPostgres = false
        } catch {
            if direct { showPostgres = true }
            postgresTestFailed = true
            postgresTestMessage = error.localizedDescription
        }
    }

    @MainActor func connectMySQLDraft(direct: Bool = false) async {
        guard !busy, gridEdit == nil, (direct || showPostgres), connectionKind == .mysql else { return }
        busy = true; postgresTestMessage = nil
        defer { busy = false }
        do {
            objects = try await session.open(mysql)
            updateConnectionLabel(mysql.profileDisplayName)
            sqliteOpen = false
            activeEngine = .mysql
            connectionColor = mysql.profileColor
            selectedTable = nil
            batchDestination = nil
            completionWords = await session.completionWords(for: objects)
            tableColumnsCache = [:]
            availableDatabases = await session.listDatabases()
            extraObjects = await session.extraObjects()
            status = (AppLanguage.english ? "Connected to MySQL · \(objects.count) tables or views" : "已连接 MySQL · \(objects.count) 个表或视图")
            showPostgres = false
        } catch {
            if direct { showPostgres = true }
            postgresTestFailed = true; postgresTestMessage = error.localizedDescription
        }
    }

    func openBackupCenter() {
        backupError = nil
        showBackup = true
    }

    @MainActor func saveSQLiteBackup(to url: URL) async {
        guard showBackup, !busy, sqliteOpen, connectionLabel != nil else { return }
        busy = true
        backupError = nil
        defer { busy = false }
        do {
            try await session.backupSQLite(to: url)
            status = (AppLanguage.english ? "Backup saved to \(url.lastPathComponent)." : "已备份到 \(url.lastPathComponent)。")
            showBackup = false
        } catch { backupError = error.localizedDescription }
    }

    @discardableResult func saveProfile(_ settings: PostgresSettings) throws -> PostgresSettings {
        loadProfiles()
        var stored = try normalizedProfile(settings)
        if stored.profileIdentifier == nil {
            let unnamedMatch = stored.profileName == nil ? postgresProfiles.first {
                $0.endpointID == stored.endpointID && $0.profileName == nil && $0.profileGroup == stored.profileGroup
            } : nil
            stored.profileIdentifier = unnamedMatch?.profileIdentifier ?? UUID()
        }
        postgresProfiles.removeAll { $0.profileID == stored.profileID }
        postgresProfiles.insert(stored, at: 0)
        persistProfiles()
        resetMissingProfileGroup()
        return stored
    }

    private func normalizedProfile(_ settings: PostgresSettings) throws -> PostgresSettings {
        var stored = settings
        stored.password = ""
        try stored.validateConnectionParameters()
        let name = stored.profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        stored.profileName = name.isEmpty ? nil : name
        let group = stored.profileGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        stored.profileGroup = group.isEmpty ? nil : group
        return stored
    }

    func exportProfiles(to url: URL) throws -> Int {
        loadProfiles()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(ProfileArchive(version: 1, profiles: postgresProfiles))
        guard data.count <= ProfileArchive.maximumBytes else {
            throw DatabaseError(message: ui("连接配置文件不能超过 1 MiB。"))
        }
        try data.write(to: url, options: .atomic)
        return postgresProfiles.count
    }

    func importProfiles(from url: URL) throws -> (added: Int, skipped: Int) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: ProfileArchive.maximumBytes + 1) ?? Data()
        guard data.count <= ProfileArchive.maximumBytes else {
            throw DatabaseError(message: ui("连接配置文件不能超过 1 MiB。"))
        }
        let decoder = JSONDecoder()
        let imported: [PostgresSettings]
        if let archive = try? decoder.decode(ProfileArchive.self, from: data) {
            guard archive.version == 1 else { throw DatabaseError(message: ui("不支持此连接配置文件版本。")) }
            imported = archive.profiles
        } else if let legacy = try? decoder.decode([PostgresSettings].self, from: data) {
            imported = legacy
        } else {
            throw DatabaseError(message: ui("无法读取 OpenNavi 连接配置 JSON。"))
        }
        let validated = try imported.enumerated().map { index, profile in
            do { return try normalizedProfile(profile) }
            catch { throw DatabaseError(message: (AppLanguage.english ? "Invalid profile \(index + 1): \(error.localizedDescription)" : "第 \(index + 1) 项配置无效：\(error.localizedDescription)")) }
        }
        loadProfiles()
        var identifiers = Set(postgresProfiles.compactMap(\.profileIdentifier))
        var known = Set(postgresProfiles.map(profileContent))
        var added: [PostgresSettings] = []
        for var profile in validated {
            let content = profileContent(profile)
            if let id = profile.profileIdentifier {
                guard identifiers.insert(id).inserted else { continue }
            } else {
                guard !known.contains(content) else { continue }
                let id = UUID()
                profile.profileIdentifier = id
                identifiers.insert(id)
            }
            known.insert(content)
            added.append(profile)
        }
        if !added.isEmpty {
            postgresProfiles.append(contentsOf: added)
            persistProfiles()
        }
        return (added.count, imported.count - added.count)
    }

    private func profileContent(_ profile: PostgresSettings) -> PostgresSettings {
        var content = profile
        content.profileIdentifier = nil
        return content
    }

    func removeProfile(_ settings: PostgresSettings) {
        loadProfiles()
        if let id = settings.profileIdentifier {
            ConnectionKeychain.delete(engine: "postgres", profileID: id.uuidString)
        }
        postgresProfiles.removeAll { $0.profileID == settings.profileID }
        persistProfiles()
        resetMissingProfileGroup()
    }

    private func resetMissingProfileGroup() {
        if case .named(let group) = profileGroupFilter, !postgresProfileGroups.contains(group) {
            profileGroupFilter = .all
        }
    }

    func savePostgresDraft() {
        guard !busy, !testingPostgres else { return }
        do {
            let saved = try saveProfile(postgres)
            if savePasswordToKeychain, let id = saved.profileIdentifier {
                try? ConnectionKeychain.save(password: postgres.password, engine: "postgres", profileID: id.uuidString)
            }
            postgres.profileIdentifier = saved.profileIdentifier
            postgres.profileName = saved.profileName
            postgres.profileGroup = saved.profileGroup
            postgresTestFailed = false
            postgresTestMessage = (AppLanguage.english ? "Saved profile: \(saved.profileDisplayName)" : "已保存配置：\(saved.profileDisplayName)")
        } catch {
            postgresTestFailed = true
            postgresTestMessage = error.localizedDescription
        }
    }

    @MainActor func connectPostgresDraft(direct: Bool = false) async {
        guard !busy, !testingPostgres, gridEdit == nil, direct || showPostgres else { return }
        let settings = postgres
        let remember = rememberPostgres
        busy = true
        postgresTestMessage = nil
        defer { busy = false }
        do {
            let catalog = try await session.open(settings)
            if remember {
                let saved = try saveProfile(settings)
                if savePasswordToKeychain, let id = saved.profileIdentifier, !settings.password.isEmpty {
                    try? ConnectionKeychain.save(password: settings.password, engine: "postgres", profileID: id.uuidString)
                }
                postgres = saved
            } else {
                postgres = settings
            }
            postgres.password = ""
            objects = catalog
            selectedTable = nil
            sqliteOpen = false
            activeEngine = .postgres
            connectionColor = settings.profileColor
            batchDestination = BatchDestination(postgres: settings)
            completionWords = await session.completionWords(for: catalog)
            tableColumnsCache = [:]
            availableDatabases = await session.listDatabases()
            extraObjects = await session.extraObjects()
            updateConnectionLabel(settings.label)
            status = (AppLanguage.english ? "Opened \(settings.label) · \(catalog.count) tables or views" : "已打开 \(settings.label) · \(catalog.count) 个表或视图")
            showPostgres = false
        } catch {
            if direct { showPostgres = true }
            postgresTestFailed = true
            postgresTestMessage = (AppLanguage.english ? "Connection failed: \(error.localizedDescription)" : "连接失败：\(error.localizedDescription)")
        }
    }

    @MainActor func newQueryTab() async {
        guard !busy, tabToClose == nil, columnFilterDraft == nil, gridEdit == nil else { return }
        guard let label = connectionLabel else { newBlankQueryTab(); return }
        busy = true
        let sibling = Session()
        do {
            let catalog = try await session.openSibling(sibling)
            let words = await sibling.completionWords(for: catalog)
            let extras = await sibling.extraObjects()
            let dbs = await sibling.listDatabases()
            busy = false
            appendQueryTab(TabConnection(session: sibling, label: label, objects: catalog,
                selectedTable: nil, sqlite: sqliteOpen, engine: activeEngine,
                color: connectionColor, destination: batchDestination, postgres: postgres,
                mysql: mysql, feedback: StatusFeedback(message: label), tableTab: .data,
                completionWords: words, tableColumnsCache: tableColumnsCache,
                availableDatabases: dbs, extraObjects: extras))
        } catch {
            busy = false
            failure = error.localizedDescription
        }
    }

    func newBlankQueryTab() { appendQueryTab(nil) }

    private func appendQueryTab(_ connection: TabConnection?) {
        guard !busy, tabToClose == nil, columnFilterDraft == nil, gridEdit == nil else { return }
        let name = ui("查询") + " \(nextQueryNumber)"
        nextQueryNumber += 1
        inactiveConnections[name] = connection
        queryTabs.append(name)
        selectQueryTab(name)
    }

    func connectionName(for tab: String) -> String? {
        tab == activeQueryTab ? connectionLabel : inactiveConnections[tab]?.label
    }

    func connectionColor(for tab: String) -> ConnectionColor? {
        tab == activeQueryTab ? connectionColor : inactiveConnections[tab]?.color
    }

    func rememberTabCloseFocus(in window: NSWindow?) {
        let responder = window?.firstResponder
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            focusBeforeTabClose = editor.delegate as? NSView
        } else {
            focusBeforeTabClose = responder as? NSView
        }
        window?.makeFirstResponder(nil)
    }

    func dismissTabClose(restoreFocus: Bool) {
        tabToClose = nil
        let prior = focusBeforeTabClose
        focusBeforeTabClose = nil
        if restoreFocus, let prior {
            DispatchQueue.main.async { [weak self, weak prior] in
                guard let self, self.tabToClose == nil, let prior else { return }
                prior.window?.makeFirstResponder(prior)
            }
        }
    }

    func closeQueryTab(_ tab: String) async {
        guard !busy, gridEdit == nil, let index = queryTabs.firstIndex(of: tab) else { return }
        if tab == activeQueryTab {
            if queryTabs.count == 1 {
                newBlankQueryTab()
            } else {
                selectQueryTab(queryTabs[index == queryTabs.count - 1 ? index - 1 : index + 1])
            }
        }
        let closing = inactiveConnections.removeValue(forKey: tab)
        queryTabs.remove(at: index)
        querySQL.removeValue(forKey: tab)
        queryOutputs.removeValue(forKey: tab)
        busy = true
        defer { busy = false }
        await closing?.session.disconnect()
    }

    func selectQueryTab(_ name: String) {
        guard !busy, tabToClose == nil, columnFilterDraft == nil, gridEdit == nil, name != activeQueryTab, queryTabs.contains(name) else { return }
        inactiveConnections[activeQueryTab] = TabConnection(session: session, label: connectionLabel, objects: objects,
                                                           selectedTable: selectedTable, sqlite: sqliteOpen, engine: activeEngine,
                                                            color: connectionColor, destination: batchDestination,
                                                            postgres: postgres, mysql: mysql, feedback: feedback, tableTab: tableTab,
                                                            completionWords: completionWords, tableColumnsCache: tableColumnsCache,
                                                            availableDatabases: availableDatabases, extraObjects: extraObjects)
        querySQL[activeQueryTab] = sql
        queryOutputs[activeQueryTab] = QueryOutput(batch: queryBatch, resultIndex: queryResultIndex, result: result, filter: resultFilter, appliedFilter: appliedTableFilter, sort: tableSort, columnFilter: columnFilter, page: resultPage, mode: resultMode, formRow: formRow, table: pagedTable, hasPrevious: hasPreviousTablePage, gridColumns: gridColumns, columnComments: resultColumnComments)
        activeQueryTab = name
        let connection = inactiveConnections.removeValue(forKey: name)
        session = connection?.session ?? Session()
        connectionLabel = connection?.label
        objects = connection?.objects ?? []
        selectedTable = connection?.selectedTable
        sqliteOpen = connection?.sqlite ?? false
        activeEngine = connection?.engine ?? .sqlite
        connectionColor = connection?.color
        batchDestination = connection?.destination
        postgres = connection?.postgres ?? PostgresSettings()
        mysql = connection?.mysql ?? MySQLSettings()
        feedback = connection?.feedback ?? StatusFeedback(message: ui("打开 SQLite 或连接 PostgreSQL / MySQL。"))
        tableTab = connection?.tableTab ?? .data
        completionWords = connection?.completionWords ?? []
        tableColumnsCache = connection?.tableColumnsCache ?? [:]
        availableDatabases = connection?.availableDatabases ?? []
        extraObjects = connection?.extraObjects ?? []
        objectSearch = ""
        sql = querySQL[name] ?? "SELECT 1;"
        selection = NSRange(location: 0, length: 0)
        let output = queryOutputs[name]
        result = output?.result ?? QueryResult()
        queryBatch = output?.batch
        queryResultIndex = output?.resultIndex ?? 0
        resultFilter = output?.filter ?? ""
        appliedTableFilter = output?.appliedFilter ?? ""
        tableSort = output?.sort ?? []
        appendNextSort = false
        columnFilter = output?.columnFilter ?? Postgres.ColumnFilter()
        resultPage = output?.page ?? 0
        resultMode = output?.mode ?? .table
        formRow = output?.formRow ?? 0
        pagedTable = output?.table
        hasPreviousTablePage = output?.hasPrevious ?? false
        gridColumns = output?.gridColumns ?? []
        resultColumnComments = output?.columnComments ?? [:]
    }

    func updateConnectionLabel(_ label: String?) {
        connectionLabel = label
        result = QueryResult()
        clearQueryBatch()
        resultFilter = ""
        appliedTableFilter = ""
        tableSort = []
        appendNextSort = false
        columnFilter = Postgres.ColumnFilter()
        columnFilterDraft = nil
        resultPage = 0
        resultMode = .table
        formRow = 0
        pagedTable = nil
        gridEdit = nil
        gridColumns = []
        hasPreviousTablePage = false
    }

    func disconnectActiveConnection() async {
        await session.disconnect()
        objects = []
        selectedTable = nil
        updateConnectionLabel(nil)
        batchDestination = nil
        sqliteOpen = false
        activeEngine = .sqlite
        connectionColor = nil
        completionWords = []
        tableColumnsCache = [:]
        tableColumnCommentsCache = [:]
        resultColumnComments = [:]
        availableDatabases = []
        extraObjects = []
        status = ui("已断开连接。")
    }

    func clearQueryBatch() {
        queryBatch = nil
        queryResultIndex = 0
    }

    func showQueryBatch(_ batch: QueryBatch) {
        queryBatch = batch
        queryResultIndex = 0
        result = batch.results.first ?? batch.summary
        updateQueryBatchStatus()
    }

    func selectQueryResult(_ index: Int) {
        guard !busy, tabToClose == nil, let batch = queryBatch, batch.results.indices.contains(index),
              index != queryResultIndex else { return }
        queryResultIndex = index
        result = batch.results[index]
        resultPage = 0
        resultFilter = ""
        updateQueryBatchStatus()
    }

    private func updateQueryBatchStatus() {
        guard let batch = queryBatch else { return }
        var details = AppLanguage.english ? "\(batch.summary.statements) statements · \(batch.summary.changes) changes" : "执行 \(batch.summary.statements) 条语句 · 数据库报告变更 \(batch.summary.changes) 行"
        if !batch.results.isEmpty {
            details += AppLanguage.english ? " · Result \(queryResultIndex + 1)/\(batch.results.count) · \(result.rows.count) rows" : " · 结果 \(queryResultIndex + 1)/\(batch.results.count) · \(result.rows.count) 行"
            if result.truncated { details += ui("（已达预览上限）") }
        }
        if batch.omittedResults { details += ui(" · 仅显示前 20 个结果集") }
        status = details
    }

    var exportableResult: QueryResult? {
        guard !busy, tabToClose == nil, columnFilterDraft == nil, gridEdit == nil, connectionLabel != nil, !result.columns.isEmpty else { return nil }
        return result
    }

    func canPerform(_ command: WorkbenchCommand) -> Bool {
        guard !busy, tabToClose == nil, columnFilterDraft == nil, gridEdit == nil, !showPostgres, !showComparePostgres,
              tableEditor == nil, dataReview == nil, structureReview == nil, !showBatchJobs, !showDashboard, !showBackup else { return false }
        switch command {
        case .openSQLite, .connect, .backup: return true
        case .disconnect, .run: return connectionLabel != nil
        case .export: return exportableResult != nil
        case .nextTab: return queryTabs.count > 1
        }
    }

    func turnTablePage(_ table: DatabaseObject, backwards: Bool) async throws {
        if let draft = gridEdit, draft.saving || resultMode == .record || draft.table != table || pagedTable != table { return }
        let page = max(0, resultPage + (backwards ? -1 : 1))
        let cursor: Postgres.PageCursor = backwards ? .before(result) : .after(result)
        try await loadTablePage(table, page: page, cursor: cursor, filter: appliedTableFilter, sort: tableSort, columnFilter: columnFilter)
        gridEdit?.endCellEditing()
    }

    func toggleTableSort(_ column: String, adding: Bool = false) async throws {
        guard result.columns.contains(column) else { return }
        let existing = tableSort.firstIndex { $0.column == column }
        if adding, let existing {
            var sort = tableSort
            sort[existing] = .init(column: column, ascending: !sort[existing].ascending)
            try await applyTableSort(sort)
        } else {
            let term = Postgres.PageSort(column: column, ascending: existing.map { !tableSort[$0].ascending } ?? true)
            try await applyTableSort(adding ? tableSort + [term] : [term])
        }
    }

    func applyTableSort(_ sort: [Postgres.PageSort]) async throws {
        guard !sqliteOpen, gridEdit == nil, let table = pagedTable else { return }
        let draft = resultFilter
        try await loadTablePage(table, filter: appliedTableFilter, sort: sort, columnFilter: columnFilter)
        resultFilter = draft
    }

    func applyColumnFilter(_ filter: Postgres.ColumnFilter) async throws {
        guard !sqliteOpen, let table = pagedTable else { return }
        guard filter.allConditions.allSatisfy({ result.columns.contains($0.column) }) else {
            throw DatabaseError(message: ui("筛选列已变更，请重新打开表。"))
        }
        let textDraft = resultFilter
        try await loadTablePage(table, filter: appliedTableFilter, sort: tableSort, columnFilter: filter)
        resultFilter = textDraft
    }

    @MainActor func saveTableEdits(_ changes: [Int: RowChange], snapshot: TableSnapshot, inserts: [[String: GridInsertValue]] = []) async throws {
        let count = try await session.saveEdits(changes, snapshot: snapshot, inserts: inserts)
        await refreshAfterTableWrite(snapshot.object, count: count)
        tableEditor = nil
    }

    @MainActor private func refreshAfterTableWrite(_ table: DatabaseObject, count: Int) async {
        do {
            let preserveView = pagedTable == table
            try await loadTablePage(table, filter: preserveView ? appliedTableFilter : "", sort: preserveView ? tableSort : [],
                                    columnFilter: preserveView ? columnFilter : Postgres.ColumnFilter())
            status = (AppLanguage.english ? "Committed \(count) changes and refreshed data." : "已提交 \(count) 行变更并刷新数据。")
        } catch {
            selectedTable = table
            tableTab = .data
            resultMode = .table
            resultFilter = ""
            appliedTableFilter = ""
            tableSort = []
            columnFilter = Postgres.ColumnFilter()
            resultPage = 0
            pagedTable = nil
            gridColumns = []
            hasPreviousTablePage = false
            result = QueryResult()
            reportStatus((AppLanguage.english ? "Committed \(count) changes but refresh failed." : "已提交 \(count) 行变更，但刷新失败。"), kind: .warning)
            failure = (AppLanguage.english ? "Saved. Reopen the table.\n\(error.localizedDescription)" : "变更已保存。请重新打开表数据。\n\(error.localizedDescription)")
        }
    }

    @MainActor func moveGridEditColumn(delta: Int) {
        guard let draft = gridEdit, let active = draft.active, !draft.saving else { return }
        if let insertIdx = active.insertIndex {
            let insertableCols = draft.columns.indices.filter { draft.columns[$0].insertable }
            guard let pos = insertableCols.firstIndex(of: active.column) else { return }
            let nextPos = pos + delta
            if insertableCols.indices.contains(nextPos) {
                selectNewGridCell(.init(row: .insert(insertIdx), column: insertableCols[nextPos]))
            }
        } else {
            let editableCols = result.columns.indices.filter { gridEditableColumns.contains(result.columns[$0]) }
            guard let pos = editableCols.firstIndex(of: active.column) else { return }
            let nextPos = pos + delta
            if editableCols.indices.contains(nextPos) {
                let targetCol = editableCols[nextPos]
                if let rowIdx = result.rows.indices.first(where: { gridCell(row: $0, column: active.column)?.row == active.row }) {
                    Task { await beginGridEdit(row: rowIdx, column: targetCol) }
                }
            }
        }
    }

    @MainActor func beginGridEdit(row: Int, column: Int) async {
        guard !busy, gridEdit?.saving != true, let table = pagedTable, result.rows.indices.contains(row), result.columns.indices.contains(column),
              gridEditableColumns.contains(result.columns[column]), let cell = gridCell(row: row, column: column) else { return }
        if gridEdit?.select(cell) == true { return }
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await session.gridEditSnapshot(table, names: result.columns, row: result.rows[row], column: column)
            if gridEdit != nil {
                try gridEdit?.add(cell, snapshot: snapshot)
            } else {
                gridEdit = GridEditDraft(cell: cell, snapshot: snapshot)
            }
        } catch {
            if gridEdit != nil { gridEdit?.error = error.localizedDescription }
            else { failure = error.localizedDescription }
        }
    }

    func gridCell(row: Int, column: Int) -> GridEditDraft.Cell? {
        guard result.rows.indices.contains(row),
              let key = GridEditDraft.RowKey(columns: gridColumns, values: result.rows[row]) else { return nil }
        return .init(row: .existing(key), column: column)
    }

    var canShowRecordForm: Bool { pagedTable != nil && !sqliteOpen }

    func selectFormRow(_ index: Int) {
        guard !busy, gridEdit == nil, canShowRecordForm, result.rows.indices.contains(index) else { return }
        formRow = index
    }

    @MainActor func beginFormEdit() async {
        guard resultMode == .record, gridEdit == nil,
              let column = gridColumns.firstIndex(where: { $0.editable && !$0.primary }) else { return }
        await beginGridEdit(row: formRow, column: column)
    }

    func setFormValue(_ value: String?, column: Int) {
        guard !busy, resultMode == .record, gridEdit?.saving == false,
              let cell = gridCell(row: formRow, column: column), gridEdit?.select(cell) == true else { return }
        gridEdit?.setActiveValue(value)
    }

    @MainActor func saveGridEdit() async {
        guard !busy, let draft = gridEdit, !draft.saving, draft.hasChanges else { return }
        gridEdit?.saving = true
        gridEdit?.error = nil
        defer { gridEdit?.saving = false }
        do {
            let count = try await session.saveGridBatch(draft)
            let record = resultMode == .record ? draft.active?.row : nil
            await refreshAfterTableWrite(draft.table, count: count)
            gridEdit = nil
            if let record, let refreshed = result.rows.indices.first(where: { gridCell(row: $0, column: 0)?.row == record }) {
                formRow = refreshed
            }
        } catch {
            gridEdit?.error = (AppLanguage.english ? "Commit failed. All drafts retained.\n\(error.localizedDescription)" : "未能提交，全部草稿仍保留。\n\(error.localizedDescription)")
            reportStatus(ui("操作失败：未能提交，草稿仍保留。"), kind: .error)
        }
    }

    func addGridRow() {
        guard !busy, gridEdit?.saving != true, canAddGridRow, let table = pagedTable else { return }
        if gridEdit != nil { gridEdit?.appendInsert() }
        else { gridEdit = GridEditDraft(table: table, columns: gridColumns) }
    }

    func selectNewGridCell(_ cell: GridEditDraft.Cell) {
        guard !busy, gridEdit?.saving != true else { return }
        _ = gridEdit?.select(cell)
    }

    func setGridDefault() {
        guard !busy else { return }
        gridEdit?.setActiveDefault()
    }

    func setGridValue(_ value: String?) {
        guard !busy else { return }
        gridEdit?.setActiveValue(value)
    }

    func setGridValue(_ value: String, in cell: GridEditDraft.Cell) {
        guard gridEdit?.active == cell else { return }
        setGridValue(value)
    }

    func discardGridEdit() {
        guard !busy, let draft = gridEdit, !draft.saving else { return }
        gridEdit = nil
        if draft.hasChanges { status = ui("已取消编辑，未提交草稿。") }
    }

    func loadTablePage(_ table: DatabaseObject, page: Int = 0, cursor: Postgres.PageCursor? = nil, filter: String = "", sort: [Postgres.PageSort] = [], columnFilter: Postgres.ColumnFilter = Postgres.ColumnFilter()) async throws {
        let keepRecordForm = resultMode == .record && pagedTable == table && !sqliteOpen
        let payload = try await session.tablePage(table, page: page, size: resultPageSize, cursor: cursor, filter: filter, sort: sort, columnFilter: columnFilter)
        if cursor != nil && payload.result.rows.isEmpty {
            throw DatabaseError(message: ui("此方向已无可浏览的数据。请重新打开表以刷新。"))
        }
        if cursor != nil, let draft = gridEdit, payload.gridColumns != draft.columns {
            throw DatabaseError(message: ui("表结构或编辑权限已变化，无法翻页。当前草稿仍保留。"))
        }
        if cursor == nil { resultFilter = filter }
        clearQueryBatch()
        appliedTableFilter = filter
        tableSort = sort
        appendNextSort = false
        self.columnFilter = columnFilter
        selectedTable = table
        resultColumnComments = await fetchColumnComments(for: table)
        tableTab = .data
        resultMode = keepRecordForm && payload.paged ? .record : .table
        formRow = 0
        result = payload.result
        pagedTable = payload.paged ? table : nil
        hasPreviousTablePage = payload.hasPrevious
        gridColumns = payload.gridColumns
        resultPage = payload.hasPrevious ? max(1, page) : 0
        status = AppLanguage.english ? "\(table.label) · \(result.rows.count) rows" : "\(table.label) · 当前页 \(result.rows.count) 行"
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(postgresProfiles) {
            profileDefaults.set(data, forKey: "postgresProfiles")
        }
    }
}

struct WorkbenchView: View {
    fileprivate static let contentInset: CGFloat = 14
    @ObservedObject var model: WorkbenchState
    @State private var collapsedSchemas: Set<String> = []
    @State private var showDatabasePicker = false
    @State private var showToolbox = false
    var exportDestination: ((QueryResult, Bool) -> URL?)? = nil

    private struct ValidationRequest: Equatable {
        let sql: String
        let tab: String
        let connection: String?
        let sqlite: Bool
        let busy: Bool
    }

    static func demoSQLiteURL(arguments: [String]) -> URL? {
        guard let flag = arguments.firstIndex(of: "--demo-sqlite"), arguments.indices.contains(flag + 1),
              arguments[flag + 1].hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: arguments[flag + 1])
    }

    var queryMenu: WorkbenchMenuButton {
        WorkbenchMenuButton(label: ui("查询"), icon: "terminal", commands: WorkbenchCommands.query, context: commandContext)
    }

    var connectionMenu: WorkbenchMenuButton {
        WorkbenchMenuButton(label: ui("连接"), icon: "plus.circle", commands: WorkbenchCommands.connection, context: commandContext)
    }

    private func topBarActionButton(_ title: String, icon: String, prominent: Bool = false, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 15, height: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .foregroundStyle(prominent ? Color.white : (disabled ? Color.secondary.opacity(0.5) : Color.primary))
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(prominent ? Color.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    var toolbarActions: some View {
        let editing = model.busy || model.gridEdit != nil
        let connected = model.connectionLabel != nil
        return HStack(spacing: 8) {
            topBarActionButton(ui("新建连接"), icon: "plus", prominent: true, disabled: !model.canPerform(.connect)) {
                commandContext.perform(.connect)
            }

            Divider().frame(height: 18).padding(.horizontal, 2)

            topBarActionButton(ui("新建表"), icon: "tablecells", disabled: !connected || editing, action: openNewTableDesigner)
            topBarActionButton(ui("ER 图"), icon: "point.3.connected.trianglepath.dotted", disabled: !connected || editing, action: openERDiagram)
            topBarActionButton(ui("仪表板"), icon: "chart.bar.xaxis", disabled: editing) {
                model.showDashboard = true
            }

            Button { showToolbox.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 15, height: 15)
                    Text(ui("工具箱"))
                        .font(.system(size: 12.5, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .foregroundStyle(editing ? Color.secondary.opacity(0.5) : Color.primary)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(editing)
            .popover(isPresented: $showToolbox, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    toolboxSection(ui("比较与迁移"))
                    toolboxRow(ui("结构比较…"), icon: "rectangle.2.swap", disabled: !connected) { compareStructure() }
                    toolboxRow(ui("数据比较与同步…"), icon: "arrow.left.arrow.right", disabled: model.selectedTable?.isView != false) { compareData() }
                    toolboxRow(ui("跨库数据传输…"), icon: "arrow.triangle.2.circlepath.doc.on.clipboard", disabled: !connected) { model.showDataTransfer = true }
                    Divider().padding(.vertical, 4)
                    toolboxSection(ui("运维与管理"))
                    toolboxRow(ui("服务器监控…"), icon: "waveform.path.ecg", disabled: !connected) { model.showServerMonitor = true }
                    toolboxRow(ui("用户与权限管理…"), icon: "person.badge.key", disabled: !connected || model.activeEngine == .sqlite) { model.showUserManager = true }
                    toolboxRow(ui("Redis 工作台…"), icon: "bolt.horizontal.circle", disabled: false) { model.showRedis = true }
                    Divider().padding(.vertical, 4)
                    toolboxSection(ui("脚本与备份"))
                    toolboxRow(ui("运行 SQL 文件…"), icon: "doc.badge.gearshape", disabled: !connected) { executeSQLFile() }
                    toolboxRow(ui("转储数据库 SQL…"), icon: "arrow.down.doc", disabled: !connected) {
                        if let name = model.connectionLabel { dumpDatabaseSQL(objects: model.objects, name: name) }
                    }
                    toolboxRow(ui("批作业与定时计划…"), icon: "clock.arrow.circlepath", disabled: false) { model.showBatchJobs = true }
                    toolboxRow(ui("备份中心…"), icon: "externaldrive", disabled: !model.canPerform(.backup)) { commandContext.perform(.backup) }
                }
                .padding(8)
                .frame(width: 224)
                .background(WorkbenchPalette.canvas)
            }

            Spacer()

            if let connection = model.connectionLabel {
                let shortConnection = connection.count > 38 ? "\(connection.prefix(18))…\(connection.suffix(18))" : connection
                let canSwitchDB = model.availableDatabases.count > 1 && !editing
                HStack(spacing: 8) {
                    Button {
                        if canSwitchDB { showDatabasePicker.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(model.connectionColor?.swiftUIColor ?? Color.green)
                                .frame(width: 7, height: 7)
                            Text(model.activeEngine.rawValue)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(shortConnection)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if canSwitchDB {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Color.primary.opacity(0.05), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(canSwitchDB ? "\(connection)\n\(ui("点击切换同实例下的其他数据库"))" : connection)
                    .popover(isPresented: $showDatabasePicker, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ui("切换数据库"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 4)
                            Divider()
                            ScrollView {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(model.availableDatabases, id: \.self) { dbName in
                                        let isCurrent = dbName == model.currentDatabaseName
                                        Button {
                                            showDatabasePicker = false
                                            Task { await model.switchDatabase(dbName) }
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: isCurrent ? "checkmark.circle.fill" : "cylinder")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                                                Text(dbName)
                                                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Spacer(minLength: 12)
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(isCurrent ? Color.accentColor.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(6)
                            }
                            .frame(maxHeight: 260)
                        }
                        .frame(minWidth: 220, maxWidth: 320)
                    }

                    Button(action: refreshConnection) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help(ui("刷新数据库对象"))
                    .disabled(editing)

                    Button { commandContext.perform(.disconnect) } label: {
                        Image(systemName: "power")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help(ui("断开当前连接"))
                    .disabled(!model.canPerform(.disconnect))
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(WorkbenchPalette.canvas)
    }

    private func toolboxSection(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 2)
    }

    private func toolboxRow(_ title: String, icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            showToolbox = false
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(disabled ? .tertiary : .secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(disabled ? .tertiary : .primary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    var commandContext: WorkbenchCommandContext {
        WorkbenchCommandContext(enabled: model.canPerform) { command in
            guard model.canPerform(command) else { return }
            switch command {
            case .openSQLite: model.showConnectionManager(.sqlite)
            case .connect: model.showConnectionManager(model.sqliteOpen ? .sqlite : .postgres)
            case .disconnect: disconnect()
            case .backup: model.openBackupCenter()
            case .run: execute(selectedSQL)
            case .export: exportCSV()
            case .nextTab:
                if let index = model.queryTabs.firstIndex(of: model.activeQueryTab) {
                    model.selectQueryTab(model.queryTabs[(index + 1) % model.queryTabs.count])
                }
            }
        }
    }

    #if WORKBENCH_DATABASE_TEST
    var resultsSnapshot: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()
            resultBar
            Divider()
            results.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            statusBar
        }.workbenchTheme()
            .disabled(model.tabToClose != nil || model.columnFilterDraft != nil)
            .accessibilityHidden(model.tabToClose != nil || model.columnFilterDraft != nil)
            .overlay { closeTabConfirmation }
            .overlay { columnFilterOverlay }
    }
    #endif

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            toolbarActions
            Divider()
            HSplitView {
                sidebarPane
                    .frame(minWidth: 230, idealWidth: 245, maxWidth: 285)
                detailPane
                    .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(WorkbenchPalette.canvas)
        .sheet(isPresented: $model.showPostgres) { connectionManager.workbenchTheme() }
        .sheet(isPresented: $model.showBackup) { backupCenter.workbenchTheme() }
        .sheet(isPresented: $model.showComparePostgres) { postgresCompareForm.workbenchTheme() }
        .sheet(isPresented: $model.showCompareMySQL) { mysqlCompareForm.workbenchTheme() }
        .sheet(isPresented: $model.showDataTransfer) {
            DataTransferView(
                sourceLabel: model.connectionLabel ?? ui("数据库"),
                sourceEngine: model.activeEngine,
                tables: model.objects.filter { !$0.isView }
            ) { picked, targetKind, sqliteURL, pgTarget, myTarget, targetSchema, options in
                try await DataTransferEngine.transfer(
                    tables: picked,
                    sourceEngine: model.activeEngine,
                    readSchema: { try await model.session.designColumns(for: $0) },
                    readRows: { try await model.session.readTableRows($0, limit: $1) },
                    targetKind: targetKind,
                    sqliteURL: sqliteURL,
                    postgresTarget: pgTarget,
                    mysqlTarget: myTarget,
                    targetSchema: targetSchema,
                    options: options
                )
            }
        }
        .sheet(isPresented: $model.showRedis) {
            RedisWorkbenchView(initialSettings: model.redis, autoConnect: model.redisAutoConnect)
        }
        .sheet(isPresented: $model.showUserManager) {
            UserManagerView(
                engine: model.activeEngine,
                loadUsers: { try await model.session.listUsers() },
                runSQL: { _ = try await model.session.run($0) }
            )
        }
        .sheet(item: $model.structureReview) { review in StructureReviewView(model: review) }
        .sheet(item: $model.dataReview) { review in
            DataReviewView(model: review, save: { selected in
                let count = try await model.session.applySync(review.plan.id, selected: selected)
                model.status = (AppLanguage.english ? "Synced \(count) rows to target." : "目标库已同步 \(count) 行。")
                return count
            }).onDisappear {
                Task { await model.session.discardSync(review.plan.id) }
            }
        }
        .sheet(isPresented: $model.showBatchJobs) {
            BatchJobsView(destination: model.batchDestination, authorize: { job in
                try await model.session.authorizeScheduledBatch(job)
            }, run: { id in
                let run = try await model.session.runBatch(id)
                if let objects = try? await model.session.objects() { refreshObjects(objects) }
                model.status = (AppLanguage.english ? "Job “\(run.jobName)”: \(run.status.title)" : "作业「\(run.jobName)」\(run.status.title)")
                return run
            })
        }
        .sheet(isPresented: $model.showDashboard) {
            DashboardView(objects: model.objects, mysql: model.activeEngine == .mysql, run: { sql in try await model.session.run(sql) })
        }
        .sheet(item: $model.tableEditor) { editor in
            TableEditorView(model: editor, save: { changes in
                try await model.saveTableEdits(changes, snapshot: editor.snapshot, inserts: editor.inserts)
            })
        }
        .sheet(item: $model.tableDesigner) { designer in
            TableDesignerView(draft: designer) { ddl in
                _ = try await model.session.run(ddl)
                let refreshed = try await model.session.objects()
                refreshObjects(refreshed)
                model.completionWords = await model.session.completionWords(for: refreshed)
                model.status = designer.isCreateMode ? (AppLanguage.english ? "Created table \(designer.tableName)." : "已创建表 \(designer.tableName)。") : (AppLanguage.english ? "Updated schema for \(designer.tableName)." : "已更新表 \(designer.tableName) 结构。")
            }
        }
        .sheet(item: $model.tableDDL) { payload in
            TableDDLView(payload: payload) { ddl in
                model.sql = ddl
                model.selection = NSRange(location: 0, length: 0)
            }
        }
        .sheet(item: $model.erModel) { erModel in
            ERDiagramView(model: erModel, focusTable: model.selectedTable) { object in
                model.selectedTable = object
                browse(object)
            }
        }
        .sheet(isPresented: $model.showQueryHistory) {
            QueryHistoryView { sql in
                model.sql = sql
                model.selection = NSRange(location: 0, length: 0)
            }
        }
        .sheet(isPresented: $model.showSnippets) {
            SQLSnippetsView { snippetSQL in
                if model.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.sql == "SELECT 1;" {
                    model.sql = snippetSQL
                } else {
                    model.sql += "\n\n" + snippetSQL
                }
            }
        }
        .sheet(item: $model.cellInspector) { payload in
            CellInspectorView(payload: payload)
        }
        .sheet(isPresented: $model.showServerMonitor) {
            ServerMonitorView(
                loadSnapshot: { try await model.session.serverMonitorSnapshot(title: model.connectionLabel ?? ui("数据库")) },
                killProcess: { id, terminate in try await model.session.killProcess(id: id, terminate: terminate) },
                sqliteMaintain: { sql in try await model.session.sqliteMaintain(sql) }
            )
        }
        .sheet(item: $model.dataGenerator) { payload in
            DataGeneratorView(payload: payload) { sql, count in
                _ = try await model.session.run(sql)
                model.status = (AppLanguage.english ? "\(payload.table.label): inserted \(count) test rows." : "已向 \(payload.table.label) 生成并写入 \(count) 行测试数据。")
                if model.pagedTable == payload.table {
                    try? await model.loadTablePage(payload.table)
                }
            }
        }
        .confirmationDialog((AppLanguage.english ? "Drop table \(model.tablePendingDrop?.label ?? "")?" : "删除表 \(model.tablePendingDrop?.label ?? "")？"),
                            isPresented: Binding(get: { model.tablePendingDrop != nil }, set: { if !$0 { model.tablePendingDrop = nil } }),
                            titleVisibility: .visible) {
            Button(ui("永久删除"), role: .destructive) {
                if let target = model.tablePendingDrop {
                    model.tablePendingDrop = nil
                    dropObject(target)
                }
            }
            Button(ui("取消"), role: .cancel) { model.tablePendingDrop = nil }
        } message: {
            Text(ui("此操作会永久删除该表及其全部数据，无法撤销。"))
        }
        .confirmationDialog((AppLanguage.english ? "Truncate table \(model.tablePendingTruncate?.label ?? "")?" : "清空表 \(model.tablePendingTruncate?.label ?? "")？"),
                            isPresented: Binding(get: { model.tablePendingTruncate != nil }, set: { if !$0 { model.tablePendingTruncate = nil } }),
                            titleVisibility: .visible) {
            Button(ui("清空全部数据"), role: .destructive) {
                if let target = model.tablePendingTruncate {
                    model.tablePendingTruncate = nil
                    truncateObject(target)
                }
            }
            Button(ui("取消"), role: .cancel) { model.tablePendingTruncate = nil }
        } message: {
            Text(ui("此操作会清空表中所有记录，保留表结构。"))
        }
        .alert(ui("操作失败"), isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button(ui("好"), role: .cancel) {}
        } message: { Text(model.failure ?? "") }
        .disabled(model.tabToClose != nil || model.columnFilterDraft != nil)
        .accessibilityHidden(model.tabToClose != nil || model.columnFilterDraft != nil)
        .overlay { closeTabConfirmation }
        .overlay { columnFilterOverlay }
        .frame(minWidth: 730, minHeight: 480)
        .focusedSceneValue(\.workbenchCommands, commandContext)
        .task {
            let arguments = CommandLine.arguments
            guard let url = Self.demoSQLiteURL(arguments: arguments), model.connectionLabel == nil, !model.busy else { return }
            model.busy = true
            defer { model.busy = false }
            do {
                model.objects = try await model.session.open(url, create: false)
                model.connectionLabel = url.lastPathComponent
                model.sqliteOpen = true
                model.batchDestination = BatchDestination(sqlite: url)
                model.status = (AppLanguage.english ? "Demo database connected · \(model.objects.count) objects" : "已连接示例数据库 · \(model.objects.count) 个对象")
                if arguments.contains("--demo-dashboard") { model.showDashboard = true }
            } catch { model.failure = error.localizedDescription }
        }
    }

    private var sidebarPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let color = model.connectionColor, model.connectionLabel != nil {
                Rectangle().fill(color.swiftUIColor).frame(height: 3)
            }
            SavedConnections(model: model)
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
                TextField(ui("搜索对象…"), text: $model.objectSearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                if !model.objectSearch.isEmpty {
                    Button(ui("清除"), systemImage: "xmark.circle.fill") { model.objectSearch = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.08)))
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)

            HStack(spacing: 6) {
                WorkbenchChoice(ui("对象类型"), selection: $model.objectFilter, showTitle: false, display: { Text(ui(model.objectFilter.rawValue)) }) {
                    ForEach(WorkbenchState.ObjectCategoryFilter.allCases, id: \.self) { kind in
                        Text(ui(kind.rawValue)).tag(kind)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: AppLanguage.english ? 138 : 112, alignment: .leading)
                Spacer(minLength: 4)
                Text("\(model.objectFilter == .tablesAndViews ? filteredObjects.count : filteredExtraObjects.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            .padding(.horizontal, 12).padding(.bottom, 6)

            Divider()

            if model.connectionLabel == nil {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "tray")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(ui("尚未连接数据库"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(ui("在右侧选择引擎卡片，或点击左上角「新建连接」"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.objectFilter == .tablesAndViews {
                objectList
                    .disabled(model.gridEdit != nil)
            } else {
                extraObjectList
            }
        }
        .background(Color.primary.opacity(0.028))
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            if model.connectionLabel == nil && model.result.columns.isEmpty {
                welcomeHome
            } else {
                workspaceHeader
                Divider()
                VSplitView {
                    editorPane
                        .frame(minHeight: 150, idealHeight: 255)
                        .clipped()
                    VStack(spacing: 0) {
                        resultBar
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                        results.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .background(WorkbenchPalette.canvas)
                    .frame(minHeight: 165)
                    .clipped()
                }
            }
            Divider()
            statusBar
        }
        .overlay {
            if model.busy {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.large)
                    Text(ui("正在处理…")).font(.callout.weight(.medium))
                    Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if model.canCancelActiveQuery {
                        Button(ui("停止查询"), systemImage: "stop.fill", role: .destructive) {
                            model.cancelActiveQuery()
                        }
                        .controlSize(.small)
                        .buttonStyle(WorkbenchButtonStyle(primary: true))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
            }
        }
    }

    private var welcomeHome: some View {
        VStack(spacing: 26) {
            VStack(spacing: 8) {
                Image(systemName: "cylinder.split.1x2.fill")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 64, height: 64)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                Text(ui("欢迎使用 OpenNavi")).font(.title2.weight(.semibold))
                Text(ui("选择一个数据库引擎，一键开始建表、查询、建模与数据同步")).font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                quickConnectCard(title: "PostgreSQL", subtitle: ui("关系型 · 多结果集"), icon: "server.rack", color: .blue) {
                    model.showConnectionManager(.postgres)
                }
                quickConnectCard(title: "MySQL", subtitle: ui("MySQL 8.x / 兼容协议"), icon: "cylinder.split.1x2", color: .orange) {
                    model.showConnectionManager(.mysql)
                }
                quickConnectCard(title: "SQLite", subtitle: ui("打开或新建本地文件"), icon: "cylinder", color: .green) {
                    model.showConnectionManager(.sqlite)
                }
                quickConnectCard(title: "Redis", subtitle: ui("键值存储 · CLI"), icon: "bolt.horizontal.circle", color: .red) {
                    model.showConnectionManager(.redis)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
        .background(WorkbenchPalette.canvas)
    }

    var editorPane: some View {
        VStack(spacing: 0) {
            editorBar.fixedSize(horizontal: false, vertical: true)
            Divider()
            SQLEditor(
                text: $model.sql,
                selection: $model.selection,
                tabID: model.activeQueryTab,
                postgres: model.activeEngine == .postgres,
                completionCatalog: SQLCompletionCatalog(
                    tables: model.objects,
                    columnsByTable: model.tableColumnsCache,
                    fallbackColumns: model.completionWords
                ),
                syntaxErrorLine: model.sqlFeedback.error ? model.sqlFeedback.errorLine : nil,
                jumpToLineRequest: model.jumpToLineRequest
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            sqlValidationBar.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sqlValidationBar: some View {
        let request = ValidationRequest(sql: selectedSQL, tab: model.activeQueryTab, connection: model.connectionLabel,
                                        sqlite: model.sqliteOpen, busy: model.busy)
        let errorLine = model.sqlFeedback.error ? model.sqlFeedback.errorLine : nil
        return HStack(spacing: 5) {
            Image(systemName: model.sqlFeedback.icon)
            Text(model.sqlFeedback.message)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let errorLine {
                Text(AppLanguage.english ? "Line \(errorLine) ↗" : "第 \(errorLine) 行 ↗")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.red.opacity(0.12), in: Capsule())
            }
        }
        .font(.caption).foregroundStyle(model.sqlFeedback.error ? Color.red : Color.secondary)
        .help(errorLine != nil ? "\(model.sqlFeedback.message)\n\(ui("点击跳转到报错行"))" : model.sqlFeedback.message)
        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
        .padding(.horizontal, Self.contentInset)
        .background(WorkbenchPalette.canvas)
        .contentShape(Rectangle())
        .onTapGesture {
            if let errorLine { model.requestJumpToLine(errorLine) }
        }
        .task(id: request) { await validateEditorSQL(request) }
    }

    @MainActor private func validateEditorSQL(_ request: ValidationRequest) async {
        guard !request.busy else { return }
        model.sqlFeedback = .init(message: ui("等待校验…"), icon: "ellipsis.circle")
        do {
            try await Task.sleep(for: .milliseconds(350))
            guard request.sql.utf8.count <= SQLSyntax.validationBytes else {
                model.sqlFeedback = .init(message: ui("SQL 超过 256 KiB；可选中一段进行校验。"), icon: "info.circle")
                return
            }
            let scanWork = Task.detached { SQLSyntax.scan(request.sql, postgres: !request.sqlite) }
            let scan = await withTaskCancellationHandler { await scanWork.value } onCancel: { scanWork.cancel() }
            try Task.checkCancellation()
            if let diagnostic = scan.diagnostic { throw DatabaseError(message: diagnostic) }
            guard !scan.statements.isEmpty else {
                model.sqlFeedback = .init(message: ui("等待输入 SQL。"), icon: "text.badge.checkmark")
                return
            }
            guard scan.statements.count <= 100 else {
                model.sqlFeedback = .init(message: ui("语句超过 100 条；可选中一段进行校验。"), icon: "info.circle")
                return
            }
            guard let checked = try await model.session.validateSQL(scan.statements) else {
                try Task.checkCancellation()
                model.sqlFeedback = .init(message: ui("未连接 · 仅检查引号、注释和括号。"), icon: "info.circle")
                return
            }
            try Task.checkCancellation()
            model.sqlFeedback = .init(message: checked ? ui("语法检查通过 · 未执行 SQL") : ui("部分 SQLite 命令仅做本地检查 · 未执行 SQL"),
                                      icon: checked ? "checkmark.circle" : "info.circle")
        } catch {
            guard !Task.isCancelled else { return }
            let analyzed = SQLCompletionEngine.syntaxHint(sql: request.sql, errorMessage: error.localizedDescription)
            model.sqlFeedback = .init(message: analyzed.summary,
                                      icon: "exclamationmark.triangle.fill", error: true, errorLine: analyzed.line)
        }
        await preloadReferencedTableColumns(in: request.sql)
    }

    @MainActor private func preloadReferencedTableColumns(in sql: String) async {
        guard model.connectionLabel != nil, !model.objects.isEmpty else { return }
        let refs = SQLCompletionEngine.referencedTableNames(in: sql)
        for ref in refs.prefix(5) {
            let lower = ref.lowercased()
            let bare = lower.split(separator: ".").last.map(String.init) ?? lower
            if model.tableColumnsCache[lower] != nil || model.tableColumnsCache[bare] != nil { continue }
            guard let target = model.objects.first(where: { $0.label.lowercased() == lower || $0.name.lowercased() == bare }) else { continue }
            let cols = await model.session.columnNames(for: target)
            if !cols.isEmpty {
                model.tableColumnsCache[target.name.lowercased()] = cols
                model.tableColumnsCache[target.label.lowercased()] = cols
            }
        }
    }

    private func formatEditorSQL() {
        let original = model.sql
        let tab = model.activeQueryTab
        let postgres = !model.sqliteOpen
        guard original.utf8.count <= SQLSyntax.editorBytes else {
            model.reportStatus(ui("SQL 超过 4 MiB，未格式化。"), kind: .warning)
            return
        }
        Task { @MainActor in
            let formatted = await Task.detached { SQLSyntax.format(original, postgres: postgres) }.value
            guard model.sql == original, model.activeQueryTab == tab, !model.busy else { return }
            model.sql = formatted
            if formatted != original { model.selection = NSRange(location: 0, length: 0) }
            model.status = formatted == original ? ui("格式无需调整或 SQL 尚未完整") : ui("已格式化 SQL")
        }
    }

    @ViewBuilder private var closeTabConfirmation: some View {
        if let tab = model.tabToClose {
            ZStack {
                Color.black.opacity(0.16).contentShape(Rectangle())
                VStack(alignment: .leading, spacing: 12) {
                    Label((AppLanguage.english ? "Close \(tab)?" : "关闭 \(tab)？"), systemImage: "xmark.circle").font(.headline)
                    Text(ui("此标签的 SQL 草稿和结果将丢失，数据库会话将断开。"))
                        .foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        WorkbenchActionButton(id: "query.close.cancel", title: ui("取消"), cancelAction: true) { model.dismissTabClose(restoreFocus: true) }
                        WorkbenchActionButton(id: "query.close.confirm", title: ui("关闭标签")) {
                            model.dismissTabClose(restoreFocus: false)
                            Task { await model.closeQueryTab(tab) }
                        }
                    }
                }
                .padding(16)
                .frame(width: 350)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .shadow(radius: 12)
                .accessibilityAddTraits(.isModal)
            }
        }
    }

    @ViewBuilder private var columnFilterOverlay: some View {
        if model.columnFilterDraft != nil {
            ZStack {
                Color.black.opacity(0.16).contentShape(Rectangle())
                ColumnFilterPanel(draft: Binding(get: { model.columnFilterDraft ?? Postgres.ColumnFilter() }, set: { model.columnFilterDraft = $0 }),
                                  columns: model.result.columns, busy: model.busy, error: model.columnFilterError,
                                  cancel: { model.columnFilterDraft = nil }, apply: submitColumnFilter)
            }
        }
    }

    private func submitColumnFilter() {
        guard !model.busy, let draft = model.columnFilterDraft else { return }
        model.busy = true
        model.columnFilterError = nil
        Task { @MainActor in
            defer { model.busy = false }
            do {
                try await model.applyColumnFilter(draft)
                model.columnFilterDraft = nil
                let count = draft.allConditions.count
                model.status = count == 0 ? ui("已清除列条件。") : (AppLanguage.english ? "Applied \(count) column filters." : "已应用 \(count) 项列条件。")
            } catch {
                model.columnFilterError = error.localizedDescription
            }
        }
    }

    private func engineSymbol(_ engine: WorkbenchState.ConnectionKind) -> String {
        switch engine {
        case .sqlite: "cylinder"
        case .postgres: "server.rack"
        case .mysql: "cylinder.split.1x2"
        case .redis: "bolt.horizontal.circle"
        }
    }

    private var connectionHeader: some View {
        let accent = model.connectionColor?.swiftUIColor ?? Color.accentColor
        return VStack(spacing: 0) {
            if let color = model.connectionColor, model.connectionLabel != nil {
                Rectangle().fill(color.swiftUIColor).frame(height: 3)
            }
            HStack(spacing: 10) {
                Image(systemName: model.connectionLabel == nil ? "cylinder.split.1x2" : engineSymbol(model.activeEngine))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(model.connectionLabel == nil ? .secondary : accent)
                    .frame(width: 30, height: 30)
                    .background(accent.opacity(model.connectionLabel == nil ? 0.08 : 0.14), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.connectionLabel ?? ui("数据库对象")).font(.callout.weight(.semibold)).lineLimit(1)
                    Text(model.connectionLabel == nil ? ui("点击右上角「连接」开始") : (AppLanguage.english ? "\(model.activeEngine.rawValue) · \(model.objects.count) objects" : "\(model.activeEngine.rawValue) · \(model.objects.count) 个对象"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if model.connectionLabel != nil {
                    Button(ui("刷新"), systemImage: "arrow.clockwise", action: refreshConnection)
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                        .help(ui("刷新数据库对象"))
                        .disabled(model.busy || model.gridEdit != nil)
                }
            }.padding(.horizontal, 12).padding(.vertical, 10)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            statusIndicator.frame(width: 16, height: 16)
            Text(model.status)
                .lineLimit(1).truncationMode(.tail).textSelection(.enabled).help(model.status)
            Spacer(minLength: 6)
            if let ms = model.lastDurationMs {
                Label("\(ms) ms", systemImage: "timer")
                    .monospacedDigit().fixedSize()
            }
            if let draft = model.gridEdit, draft.hasChanges {
                let count = draft.changes.count + draft.inserts.count
                Label((AppLanguage.english ? "\(count) pending rows" : "\(count) 行待提交"), systemImage: "pencil.circle")
                    .foregroundStyle(Color.orange).fixedSize()
            }
            if !model.result.columns.isEmpty {
                let summary = AppLanguage.english ? (model.pagedTable == nil ? "\(model.result.rows.count) rows" : "Page \(model.resultPage + 1) · \(model.result.rows.count) rows") : model.pagedTable == nil ? "\(model.result.rows.count) 行结果" : "第 \(model.resultPage + 1) 页 · \(model.result.rows.count) 行"
                Label(summary, systemImage: "tablecells")
                    .monospacedDigit().fixedSize()
            }
            Divider().frame(height: 13)
            connectionStatus
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, Self.contentInset).frame(height: 29)
        .background(WorkbenchPalette.canvas)
    }

    private var connectionStatus: some View {
        let database = model.activeEngine.rawValue
        let symbol = engineSymbol(model.activeEngine)
        return HStack(spacing: 5) {
            if let connection = model.connectionLabel {
                Image(systemName: symbol).foregroundStyle(model.connectionColor?.swiftUIColor ?? Color.green)
                Text(database).fontWeight(.medium).fixedSize()
                Text(connection).lineLimit(1).frame(maxWidth: 165)
            } else {
                Label(ui("未连接"), systemImage: "circle.dotted").fixedSize()
            }
        }
        .help(model.connectionLabel.map { (AppLanguage.english ? "\(database) · \($0) · \(model.objects.count) objects" : "\(database) · \($0) · \(model.objects.count) 个对象") } ?? ui("未连接数据库"))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var statusIndicator: some View {
        if model.busy {
            ProgressView().controlSize(.small)
        } else {
            switch model.feedback.kind {
            case .information:
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
            case .error:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.red)
            }
        }
    }

    private var workspaceHeader: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(model.queryTabs, id: \.self) { queryTab($0) }
                    Button(ui("新建查询"), systemImage: "plus") { Task { await model.newQueryTab() } }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .help(AppLanguage.english ? "New query in current database" : "在当前数据库中新建查询")
                        .disabled(model.busy)
                }
            }.scrollIndicators(.hidden)
            Spacer(minLength: 8)
            if let table = model.selectedTable {
                HStack(spacing: 2) {
                    tableTabButton(ui("数据"), icon: "tablecells", selected: model.tableTab == .data) { browse(table) }
                    tableTabButton(ui("结构"), icon: "list.bullet.rectangle", selected: model.tableTab == .structure) { describe(table) }
                }
            }
            if model.busy {
                ProgressView().controlSize(.small)
                Text(ui("执行中")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Self.contentInset)
        .frame(height: 36)
        .background(WorkbenchPalette.canvas)
        .disabled(model.gridEdit != nil)
    }

    private func queryTab(_ tab: String) -> some View {
        let connection = model.connectionName(for: tab)
        let tabColor = model.connectionColor(for: tab)?.swiftUIColor ?? Color.green
        let selected = tab == model.activeQueryTab
        return HStack(spacing: 7) {
            Button { model.selectQueryTab(tab) } label: {
                HStack(spacing: 5) {
                    Image(systemName: connection == nil ? "circle.dotted" : "cylinder.fill")
                        .foregroundStyle(connection == nil ? Color.secondary : tabColor)
                    Text(tab).fontWeight(selected ? .semibold : .regular)
                    Text(connection ?? ui("未连接")).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 155)
                }
            }.help(connection ?? ui("此标签未连接"))
            WorkbenchActionButton(id: "query.close.\(tab)", title: (AppLanguage.english ? "Close \(tab)" : "关闭 \(tab)"), icon: "xmark",
                                  willPress: model.rememberTabCloseFocus(in:)) { model.tabToClose = tab }
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func tableTabButton(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    private var objectList: some View {
        List(selection: $model.selectedTable) {
            ForEach(schemaNames, id: \.self) { schema in
                let schemaObjects = filteredObjects.filter { $0.schema == schema }
                let isCollapsed = collapsedSchemas.contains(schema) && model.objectSearch.isEmpty
                Section {
                    if !isCollapsed {
                        ForEach(schemaObjects, id: \.self) { object in
                            VStack(alignment: .leading, spacing: 2) {
                                Label(object.name, systemImage: object.isView ? "eye" : "tablecells")
                                    .lineLimit(1)
                                if let comment = object.comment {
                                    Text(comment)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .padding(.leading, 22)
                                }
                            }
                            .help(object.comment.map { "\(object.label)\n\($0)" } ?? object.label)
                                .tag(object)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { browse(object) }
                                .contextMenu {
                                    Button(ui("浏览数据")) { browse(object) }
                                    Button(ui("查看列结构")) { describe(object) }
                                    Button(ui("编辑数据…")) { editTable(object) }.disabled(object.isView)
                                    Divider()
                                    Button(ui("设计表…")) { openTableDesigner(for: object) }.disabled(object.isView)
                                    Button(ui("查看 DDL…")) { inspectDDL(for: object) }
                                    Button(ui("生成测试数据…")) { openDataGenerator(for: object) }.disabled(object.isView)
                                    Button(ui("生成 SELECT 查询")) {
                                        let target = model.activeEngine == .mysql ? MySQL.qualified(object) : object.qualifiedName
                                        model.sql = "SELECT *\nFROM \(target)\nLIMIT 100;"
                                    }
                                    Button(ui("复制对象名")) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(object.label, forType: .string)
                                    }
                                    Divider()
                                    Button(ui("转储 SQL 文件…")) { dumpDatabaseSQL(objects: [object], name: object.name) }
                                    if !object.isView {
                                        Button(ui("清空表数据…"), role: .destructive) { model.tablePendingTruncate = object }
                                        Button(ui("删除表…"), role: .destructive) { model.tablePendingDrop = object }
                                    }
                                }
                        }
                    }
                } header: {
                    Button {
                        if collapsedSchemas.contains(schema) { collapsedSchemas.remove(schema) }
                        else { collapsedSchemas.insert(schema) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 10)
                            Image(systemName: "folder.fill")
                                .font(.system(size: 11))
                            Text(schema)
                                .lineLimit(1)
                            Spacer()
                            Text("\(schemaObjects.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
    }

    private var filteredObjects: [DatabaseObject] {
        guard !model.objectSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return model.objects }
        return model.objects.filter {
            $0.name.localizedCaseInsensitiveContains(model.objectSearch) ||
            ($0.comment?.localizedCaseInsensitiveContains(model.objectSearch) == true)
        }
    }

    private var filteredExtraObjects: [ExtraDatabaseObject] {
        let kind: ExtraObjectKind?
        switch model.objectFilter {
        case .tablesAndViews: kind = nil
        case .functions: kind = .function
        case .triggers: kind = .trigger
        case .indexes: kind = .index
        case .sequences: kind = .sequence
        }
        let search = model.objectSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.extraObjects.filter { obj in
            (kind == nil || obj.kind == kind) && (search.isEmpty || obj.name.localizedCaseInsensitiveContains(search))
        }
    }

    private var extraObjectList: some View {
        List(filteredExtraObjects) { obj in
            VStack(alignment: .leading, spacing: 2) {
                Label(obj.name, systemImage: obj.kind.icon).lineLimit(1)
                if let subtitle = [obj.schema, obj.tableName.map { (AppLanguage.english ? "Table: \($0)" : "表: \($0)") }].compactMap({ $0 }).joined(separator: " · ") as String?, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if let def = obj.definition {
                    model.tableDDL = TableDDLPayload(object: DatabaseObject(schema: obj.schema, name: obj.name, isView: false), ddl: def)
                }
            }
            .contextMenu {
                if let def = obj.definition {
                    Button(ui("查看定义 DDL…")) {
                        model.tableDDL = TableDDLPayload(object: DatabaseObject(schema: obj.schema, name: obj.name, isView: false), ddl: def)
                    }
                    Button(ui("发送到 SQL 编辑器")) {
                        model.sql = def
                    }
                }
                Button(ui("复制名称")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(obj.label, forType: .string)
                }
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
    }

    private var editorBar: some View {
        HStack(spacing: 7) {
            Label("SQL", systemImage: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
            if let table = model.selectedTable {
                Text(table.label).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
            Button(ui("格式化"), systemImage: "text.alignleft", action: formatEditorSQL)
                .controlSize(.small)
                .disabled(model.busy || model.sql.isEmpty)
            Button(ui("执行计划"), systemImage: "list.bullet.indent", action: runExplain)
                .controlSize(.small)
                .help(ui("分析当前 SQL 的执行计划 (EXPLAIN)"))
                .disabled(!model.canPerform(.run))
            WorkbenchPopoverMenu(width: 170, items: [
                WorkbenchPopoverItem(ui("查询历史…"), icon: "clock") { model.showQueryHistory = true },
                WorkbenchPopoverItem(ui("SQL 代码片段…"), icon: "text.badge.star") { model.showSnippets = true }
            ]) {
                Label(ui("历史与片段"), systemImage: "clock")
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(model.busy)
            Button(model.selection.length > 0 ? ui("运行选区") : ui("运行 SQL"), systemImage: "play.fill") { commandContext.perform(.run) }
                .buttonStyle(WorkbenchButtonStyle(primary: true))
                .controlSize(.small)
                .help(ui("⌘↩︎ 运行 SQL"))
                .disabled(!model.canPerform(.run))
        }
        .padding(.horizontal, Self.contentInset)
        .frame(height: 40)
        .background(WorkbenchPalette.canvas)
    }

    private var resultBar: some View {
        GeometryReader { geo in
        ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
            Label(ui("结果"), systemImage: "tablecells").font(.headline).fixedSize()
            if geo.size.width > 800 && !model.result.columns.isEmpty {
                Text("\(filteredResultRows.count)/\(model.result.rows.count)" + (AppLanguage.english ? " rows" : " 行") + (model.pagedTable != nil ? ui(" · 当前页") : model.result.truncated ? ui(" · 预览") : ""))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if model.resultMode != .chart {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
                TextField(serverTableFilter ? ui("筛选整表") : model.pagedTable == nil ? ui("筛选结果") : ui("筛选当前页"), text: $model.resultFilter)
                    .accessibilityIdentifier("results.filter.input")
                    .textFieldStyle(.plain)
                    .frame(width: geo.size.width < 800 ? 90 : 130)
                    .onSubmit { if serverTableFilter { applyTableFilter(model.resultFilter) } }
                if serverTableFilter {
                    WorkbenchActionButton(id: "results.filter", title: ui("应用整表筛选"), icon: "magnifyingglass",
                                          enabled: !model.busy && model.resultFilter != model.appliedTableFilter) {
                        applyTableFilter(model.resultFilter)
                    }
                }
                if !model.resultFilter.isEmpty || (serverTableFilter && !model.appliedTableFilter.isEmpty) {
                    Button(ui("清除筛选"), systemImage: "xmark.circle.fill") {
                        if serverTableFilter { applyTableFilter("") } else { model.resultFilter = "" }
                    }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.tertiary)
                        .disabled(model.busy)
                }
            }
            .disabled(model.busy || model.gridEdit != nil)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            if serverTableFilter {
                let count = model.columnFilter.allConditions.count
                WorkbenchActionButton(id: "column-filter.open", title: count == 0 ? ui("按列筛选") : (AppLanguage.english ? "\(count) column filters applied" : "已应用 \(count) 项列条件"),
                                      icon: count == 0 ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill",
                                      enabled: !model.busy && model.gridEdit == nil) {
                    model.columnFilterError = nil
                    model.columnFilterDraft = model.columnFilter
                }
                if !model.tableSort.isEmpty {
                    WorkbenchActionButton(id: "results.sort.append", title: model.appendNextSort ? ui("取消追加排序列") : ui("追加排序列，然后选择列标题"),
                                          icon: model.appendNextSort ? "plus.circle.fill" : "plus.circle", enabled: !model.busy && model.gridEdit == nil) {
                        model.appendNextSort.toggle()
                    }
                    WorkbenchActionButton(id: "results.sort.clear", title: ui("清除排序（按住 Shift 点击列标题可追加排序列）"),
                                          icon: "arrow.up.arrow.down.circle", enabled: !model.busy && model.gridEdit == nil) {
                        perform { try await model.applyTableSort([]) }
                    }
                }
            }
            if let table = model.pagedTable {
                HStack(spacing: 5) {
                    WorkbenchActionButton(id: "results.previous", title: ui("上一页"), icon: "chevron.left",
                                           enabled: canTurnResultPage && model.hasPreviousTablePage) {
                        turnTablePage(table, backwards: true)
                    }
                    Text(AppLanguage.english ? "Page \(model.resultPage + 1)" : "第 \(model.resultPage + 1) 页").font(.caption.monospacedDigit())
                    WorkbenchActionButton(id: "results.next", title: ui("下一页"), icon: "chevron.right",
                                          enabled: canTurnResultPage && model.result.truncated) {
                        turnTablePage(table, backwards: false)
                    }
                }.labelStyle(.iconOnly).buttonStyle(.borderless)
            } else if resultPageCount > 1 {
                HStack(spacing: 5) {
                    Button(ui("上一页"), systemImage: "chevron.left") { model.resultPage -= 1 }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(model.resultPage == 0)
                    Text((AppLanguage.english ? "Page \(model.resultPage + 1) of \(resultPageCount)" : "第 \(model.resultPage + 1) / \(resultPageCount) 页"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button(ui("下一页"), systemImage: "chevron.right") { model.resultPage += 1 }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .disabled(model.resultPage + 1 >= resultPageCount)
                }
            }
            }
            if ResultChartView.canChart(model.result) && !ExplainPlanParser.isExplainResult(model.result) && model.tableTab != .structure {
                WorkbenchSegments(ui("结果视图"), selection: $model.resultMode, items: [.table, .chart], id: "results.mode") { ui($0.rawValue) }
                    .frame(width: 112)
                    .disabled(model.gridEdit != nil || model.busy)
            }
            if let table = model.selectedTable, !table.isView, model.resultMode == .table {
                if model.tableTab == .structure {
                    Button(ui("编辑结构"), systemImage: "square.and.pencil") { openTableDesigner(for: table) }.fixedSize().disabled(model.busy || model.gridEdit != nil)
                } else if model.pagedTable == table {
                    if model.canAddGridRow && model.gridEdit == nil {
                        Button(ui("新增行"), systemImage: "plus") { model.addGridRow() }
                            .accessibilityIdentifier("grid.insert.add")
                            .fixedSize()
                            .disabled(model.busy)
                    }
                    Button(ui("编辑数据"), systemImage: "square.and.pencil") { editTable(table) }.fixedSize()
                    .disabled(model.busy || model.gridEdit != nil)
                }
            }
            WorkbenchPopoverMenu(width: 185, items: [
                WorkbenchPopoverItem(ui("导出为 CSV…"), icon: "tablecells") { commandContext.perform(.export) },
                WorkbenchPopoverItem(ui("导出为 JSON…"), icon: "curlybraces") { exportResult(format: .json) },
                WorkbenchPopoverItem(ui("导出为 SQL INSERT…"), icon: "chevron.left.forwardslash.chevron.right") { exportResult(format: .sqlInsert) },
                WorkbenchPopoverItem(ui("导出为 TSV…"), icon: "doc.text") { exportResult(format: .tsv) },
                WorkbenchPopoverItem(ui("导出为 Markdown…"), icon: "text.alignleft") { exportResult(format: .markdown) }
            ]) {
                Label(ui("导出"), systemImage: "square.and.arrow.up")
            }
            .fixedSize()
            .disabled(!model.canPerform(.export))
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: max(0, geo.size.width - 24), minHeight: 44, alignment: .leading)
        .padding(.horizontal, 12)
        }
        }
        .frame(height: 44)
        .background(WorkbenchPalette.canvas)
    }

    private var schemaNames: [String] { Set(filteredObjects.compactMap(\.schema)).sorted() }

    private var filteredResultRows: [[String?]] {
        guard !serverTableFilter, !model.resultFilter.isEmpty else { return model.result.rows }
        return model.result.rows.filter { row in
            row.contains { ($0 ?? "NULL").localizedCaseInsensitiveContains(model.resultFilter) }
        }
    }

    private var serverTableFilter: Bool { model.pagedTable != nil && !model.sqliteOpen }

    private var canTurnResultPage: Bool {
        !model.busy && model.gridEdit?.saving != true && (model.resultMode != .record || model.gridEdit == nil)
    }

    private var resultPageCount: Int {
        max(1, Int(ceil(Double(filteredResultRows.count) / Double(model.resultPageSize))))
    }

    private var visibleResultRows: [[String?]] {
        if model.pagedTable != nil { return filteredResultRows }
        let page = min(model.resultPage, resultPageCount - 1)
        let start = page * model.resultPageSize
        return Array(filteredResultRows.dropFirst(start).prefix(model.resultPageSize))
    }

    var connectionManager: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(ui("连接管理"), systemImage: "person.2.badge.gearshape").font(.title2.weight(.semibold))
            WorkbenchSegments(ui("数据库类型"), selection: $model.connectionKind, items: WorkbenchState.ConnectionKind.allCases) { $0.rawValue }
                .frame(width: 390).disabled(model.busy || model.testingPostgres)
                .onChange(of: model.connectionKind) { _, _ in model.postgresTestMessage = nil }
            switch model.connectionKind {
            case .postgres: postgresForm
            case .mysql: mysqlForm
            case .sqlite: sqliteConnections
            case .redis: redisForm
            }
        }.padding(22).frame(width: 680).interactiveDismissDisabled()
    }

    private var sqliteConnections: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("打开已有文件；文件列表不会影响正在使用的连接。"))
                .font(.caption).foregroundStyle(.secondary)
            if !model.sqliteFiles.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.sqliteFiles, id: \.self) { url in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label(url.lastPathComponent, systemImage: "cylinder")
                                    Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }.help(url.path)
                                Spacer()
                                Button(ui("打开")) { Task { await model.connectSQLiteFile(url) } }
                                Button(ui("从列表移除"), systemImage: "minus.circle") { model.forgetSQLiteFile(url) }
                                    .labelStyle(.iconOnly).help(ui("从列表移除，不删除文件"))
                            }
                        }
                    }.padding(2)
                }.frame(height: CGFloat(min(model.sqliteFiles.count, 4)) * 43)
            }
            if let message = model.postgresTestMessage {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(ui("取消")) { model.showPostgres = false }.keyboardShortcut(.cancelAction)
                Button(ui("新建数据库…"), systemImage: "plus.circle") { createSQLiteFile() }
                Button(ui("选择文件…"), systemImage: "folder") { chooseSQLiteFile() }
            }
        }.disabled(model.busy)
    }

    private var redisForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("连接 Redis 6/7 服务（纯 Swift RESP2 协议）。支持保存配置、SSH 隧道与钥匙串密码。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if !model.redisProfiles.isEmpty {
                    Menu((AppLanguage.english ? "Saved Redis" : "已保存的 Redis") + " (\(model.redisProfiles.count))", systemImage: "externaldrive.badge.person.crop") {
                        ForEach(model.redisProfiles, id: \.profileIdentifier) { profile in
                            Menu(profile.profileName ?? profile.label) {
                                Button(ui("载入以编辑")) {
                                    var loaded = profile
                                    if let id = profile.profileIdentifier, let pwd = ConnectionKeychain.load(engine: "redis", profileID: id.uuidString) {
                                        loaded.password = pwd
                                    }
                                    model.savePasswordToKeychain = true
                                    model.redis = loaded
                                    model.postgresTestMessage = nil
                                }
                                Button(ui("移除"), role: .destructive) { model.removeRedisProfile(profile) }
                            }
                        }
                    }
                }
                Spacer()
                Button(ui("新建配置"), systemImage: "plus") {
                    model.redis = RedisSettings()
                    model.postgresTestMessage = nil
                }
            }
            Form {
                WorkbenchField(ui("配置名称"), text: Binding(get: { model.redis.profileName ?? "" }, set: { model.redis.profileName = $0 }), prompt: ui("留空则显示连接地址"))
                WorkbenchChoice(ui("连接颜色"), selection: $model.redis.profileColor, display: { HStack { if let color = model.redis.profileColor { Image(systemName: "circle.fill").foregroundStyle(color.swiftUIColor) }; Text(model.redis.profileColor?.title ?? ui("无")) } }) {
                    Text(ui("无")).tag(ConnectionColor?.none)
                    ForEach(ConnectionColor.allCases, id: \.self) { color in
                        Label(color.title, systemImage: "circle.fill").foregroundStyle(color.swiftUIColor).tag(ConnectionColor?.some(color))
                    }
                }
                WorkbenchField(ui("主机"), text: $model.redis.host)
                WorkbenchField(ui("端口"), text: $model.redis.port)
                WorkbenchSecureField(ui("密码（可选）"), text: $model.redis.password)
                WorkbenchChoice(ui("数据库编号"), selection: $model.redis.database, display: { Text("DB \(model.redis.database)") }) {
                    ForEach(0..<16, id: \.self) { db in Text("DB \(db)").tag(db) }
                }
                SSHTunnelFields(tunnel: Binding(get: { model.redis.sshTunnel ?? SSHTunnelSettings() }, set: { model.redis.sshTunnel = $0.enabled ? $0 : nil }))
                Toggle(ui("将密码安全保存到 macOS 钥匙串"), isOn: $model.savePasswordToKeychain)
            }
            if let message = model.postgresTestMessage {
                Label(message, systemImage: model.postgresTestFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.postgresTestFailed ? .red : .green)
            }
            HStack {
                Button(ui("测试连接"), systemImage: "checkmark.circle") { testRedisConnection() }
                Button(ui("保存配置"), systemImage: "square.and.arrow.down") { model.saveRedisDraft() }
                Spacer()
                Button(ui("取消")) { model.showPostgres = false }.keyboardShortcut(.cancelAction)
                Button(ui("连接并打开 Redis 工作台"), systemImage: "bolt.fill") {
                    model.redisAutoConnect = true
                    model.showPostgres = false
                    model.showRedis = true
                }.buttonStyle(WorkbenchButtonStyle(primary: true))
            }
        }.disabled(model.busy || model.testingPostgres)
    }

    private func testRedisConnection() {
        let settings = model.redis
        model.testingPostgres = true
        model.postgresTestMessage = nil
        Task { @MainActor in
            defer { model.testingPostgres = false }
            do {
                let info = try await Task.detached { () throws -> String in
                    let client = try RedisClient(settings: settings)
                    defer { client.close() }
                    let pong = try client.ping()
                    let count = try client.dbSize()
                    return (AppLanguage.english ? "\(pong) · DB \(settings.database) · \(count) keys" : "\(pong) · DB \(settings.database) 共 \(count) 个 Key")
                }.value
                model.postgresTestFailed = false
                model.postgresTestMessage = (AppLanguage.english ? "Connected: \(info)" : "连接成功：\(info)")
            } catch {
                model.postgresTestFailed = true
                model.postgresTestMessage = error.localizedDescription
            }
        }
    }

    private var mysqlForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("连接 MySQL 8.x / 兼容协议服务。密码不会保存到配置。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if !model.mysqlProfiles.isEmpty {
                    Menu((AppLanguage.english ? "Saved MySQL" : "已保存的 MySQL") + " (\(model.mysqlProfiles.count))", systemImage: "externaldrive.badge.person.crop") {
                        ForEach(model.mysqlProfiles, id: \.profileID) { profile in
                            Menu(profile.profileDisplayName) {
                                Button(ui("载入以编辑")) {
                                    var loaded = profile
                                    if let id = profile.profileIdentifier, let savedPwd = ConnectionKeychain.load(engine: "mysql", profileID: id.uuidString) {
                                        loaded.password = savedPwd
                                    }
                                    model.savePasswordToKeychain = true
                                    model.mysql = loaded
                                    model.postgresTestMessage = nil
                                }
                                Button(ui("移除"), role: .destructive) { model.removeMySQLProfile(profile) }
                            }
                        }
                    }
                }
                Spacer()
                Button(ui("新建配置"), systemImage: "plus") {
                    model.mysql = MySQLSettings()
                    model.postgresTestMessage = nil
                }
            }
            Form {
                WorkbenchField(ui("配置名称"), text: Binding(get: { model.mysql.profileName ?? "" }, set: { model.mysql.profileName = $0 }), prompt: ui("留空则显示连接地址"))
                WorkbenchChoice(ui("连接颜色"), selection: $model.mysql.profileColor, display: { HStack { if let color = model.mysql.profileColor { Image(systemName: "circle.fill").foregroundStyle(color.swiftUIColor) }; Text(model.mysql.profileColor?.title ?? ui("无")) } }) {
                    Text(ui("无")).tag(ConnectionColor?.none)
                    ForEach(ConnectionColor.allCases, id: \.self) { color in
                        Label(color.title, systemImage: "circle.fill").foregroundStyle(color.swiftUIColor).tag(ConnectionColor?.some(color))
                    }
                }
                MySQLConnectionFields(settings: $model.mysql)
                SSHTunnelFields(tunnel: Binding(get: { model.mysql.sshTunnel ?? SSHTunnelSettings() }, set: { model.mysql.sshTunnel = $0.enabled ? $0 : nil }))
                Toggle(ui("将密码安全保存到 macOS 钥匙串"), isOn: $model.savePasswordToKeychain)
            }
            if let message = model.postgresTestMessage {
                Label(message, systemImage: model.postgresTestFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.postgresTestFailed ? .red : .green)
            }
            HStack {
                Button(ui("测试连接"), systemImage: "checkmark.circle") { testMySQLConnection() }
                Button(ui("保存配置"), systemImage: "square.and.arrow.down") { model.saveMySQLDraft() }
                Spacer()
                Button(ui("取消")) { model.showPostgres = false }.keyboardShortcut(.cancelAction)
                Button(ui("连接"), systemImage: "bolt.fill") { Task { await model.connectMySQLDraft() } }
            }
        }.disabled(model.busy || model.testingPostgres)
    }

    private func testMySQLConnection() {
        let settings = model.mysql
        model.testingPostgres = true; model.postgresTestMessage = nil
        Task { @MainActor in
            defer { model.testingPostgres = false }
            do {
                let endpoint = try await model.session.testMySQLConnection(settings)
                model.postgresTestMessage = AppLanguage.english ? "Connected: \(endpoint)" : "连接成功：\(endpoint)"
                model.postgresTestFailed = false
            } catch { model.postgresTestFailed = true; model.postgresTestMessage = error.localizedDescription }
        }
    }

    private var postgresForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(ui("保存配置可命名或改组；只有点「连接」才会替换当前会话。密码不会保存到配置。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if !model.postgresProfiles.isEmpty {
                    WorkbenchChoice(ui("分组"), selection: $model.profileGroupFilter, showTitle: false, display: { Text(model.profileGroupFilter.title) }) {
                        Label(ui("全部连接"), systemImage: "tray.full").tag(WorkbenchState.ProfileGroupFilter.all)
                        Label(ui("未分组"), systemImage: "tray").tag(WorkbenchState.ProfileGroupFilter.ungrouped)
                        ForEach(model.postgresProfileGroups, id: \.self) { group in
                            Label(group, systemImage: "folder").tag(WorkbenchState.ProfileGroupFilter.named(group))
                        }
                    }.labelsHidden().frame(width: 160)
                    Menu((AppLanguage.english ? "Saved Connections" : "已保存的连接") + " (\(model.visiblePostgresProfiles.count))", systemImage: "externaldrive.badge.person.crop") {
                        ForEach(model.visiblePostgresProfiles, id: \.profileID) { profile in
                            Menu(profile.profileName == nil ? "\(profile.user) · \(profile.label)" : "\(profile.profileDisplayName) — \(profile.user) · \(profile.label)") {
                                Button(ui("载入以编辑")) {
                                    var loaded = profile
                                    if let id = profile.profileIdentifier, let savedPwd = ConnectionKeychain.load(engine: "postgres", profileID: id.uuidString) {
                                        loaded.password = savedPwd
                                    }
                                    model.savePasswordToKeychain = true
                                    model.postgres = loaded
                                    model.rememberPostgres = true
                                    model.postgresTestMessage = nil
                                }
                                Button(ui("移除"), role: .destructive) { model.removeProfile(profile) }
                            }
                        }
                    }.disabled(model.visiblePostgresProfiles.isEmpty)
                }
                Spacer()
                Button(ui("新建配置"), systemImage: "plus") {
                    model.postgres = PostgresSettings()
                    if case .named(let group) = model.profileGroupFilter { model.postgres.profileGroup = group }
                    model.rememberPostgres = false
                    model.postgresTestMessage = nil
                }
            }.disabled(model.testingPostgres || model.busy)
            Form {
                WorkbenchField(ui("配置名称"), text: Binding(get: { model.postgres.profileName ?? "" }, set: { model.postgres.profileName = $0 }), prompt: ui("留空则显示连接地址"))
                LabeledContent(ui("连接分组")) {
                    TextField(ui("连接分组"), text: Binding(get: { model.postgres.profileGroup ?? "" }, set: { model.postgres.profileGroup = $0 }),
                              prompt: Text(ui("留空则未分组"))).labelsHidden()
                    if !model.postgresProfileGroups.isEmpty {
                        WorkbenchPopoverMenu(width: 160, showChevron: false, items: model.postgresProfileGroups.map { group in
                            WorkbenchPopoverItem(group, icon: "folder") { model.postgres.profileGroup = group }
                        }) {
                            Image(systemName: "folder")
                        }
                        .fixedSize()
                        .help(ui("选择已有分组"))
                    }
                }
                PostgresConnectionFields(settings: $model.postgres)
                SSHTunnelFields(tunnel: Binding(get: { model.postgres.sshTunnel ?? SSHTunnelSettings() }, set: { model.postgres.sshTunnel = $0.enabled ? $0 : nil }))
                WorkbenchChoice(ui("连接颜色"), selection: $model.postgres.profileColor, display: { HStack { if let color = model.postgres.profileColor { Image(systemName: "circle.fill").foregroundStyle(color.swiftUIColor) }; Text(model.postgres.profileColor?.title ?? ui("无")) } }) {
                    Text(ui("无")).tag(ConnectionColor?.none)
                    ForEach(ConnectionColor.allCases, id: \.self) { color in
                        Label(color.title, systemImage: "circle.fill").foregroundStyle(color.swiftUIColor).tag(ConnectionColor?.some(color))
                    }
                }
                Toggle(ui("连接成功后也保存配置"), isOn: $model.rememberPostgres)
                Toggle(ui("将密码安全保存到 macOS 钥匙串"), isOn: $model.savePasswordToKeychain)
            }.disabled(model.testingPostgres || model.busy)
            if let message = model.postgresTestMessage {
                Label(message, systemImage: model.postgresTestFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.postgresTestFailed ? Color.red : Color.green)
                    .font(.callout).textSelection(.enabled)
            }
            HStack {
                Button(ui("测试连接"), systemImage: "checkmark.circle") { testPostgresConnection() }
                Button(ui("保存配置"), systemImage: "square.and.arrow.down") { model.savePostgresDraft() }
                WorkbenchPopoverMenu(width: 175, items: [
                    WorkbenchPopoverItem(ui("导入配置…"), icon: "square.and.arrow.down") { importConnectionProfiles() },
                    WorkbenchPopoverItem(ui("导出全部配置…"), icon: "square.and.arrow.up", disabled: model.postgresProfiles.isEmpty) { exportConnectionProfiles() }
                ]) {
                    Label(ui("配置文件"), systemImage: "doc.badge.gearshape")
                }
                if model.testingPostgres || model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(ui("取消")) { model.postgres.password = ""; model.showPostgres = false }
                    .keyboardShortcut(.cancelAction)
                Button(ui("连接")) { Task { await model.connectPostgresDraft() } }.keyboardShortcut(.defaultAction)
            }.disabled(model.testingPostgres || model.busy)
        }
        .onChange(of: model.postgres.connectionParameters) { _, _ in model.postgresTestMessage = nil }
    }

    private func importConnectionProfiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try model.importProfiles(from: url)
            model.postgresTestFailed = false
            model.postgresTestMessage = (AppLanguage.english ? "Imported \(result.added) profiles, skipped \(result.skipped) duplicates." : "已导入 \(result.added) 项配置，跳过 \(result.skipped) 项重复配置。")
        } catch {
            model.postgresTestFailed = true
            model.postgresTestMessage = error.localizedDescription
        }
    }

    private func exportConnectionProfiles() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "OpenNavi-connections.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let count = try model.exportProfiles(to: url)
            model.postgresTestFailed = false
            model.postgresTestMessage = (AppLanguage.english ? "Exported \(count) profiles without passwords." : "已导出 \(count) 项配置，不包含密码。")
        } catch {
            model.postgresTestFailed = true
            model.postgresTestMessage = error.localizedDescription
        }
    }

    private func testPostgresConnection() {
        let settings = model.postgres
        model.testingPostgres = true
        model.postgresTestMessage = nil
        Task { @MainActor in
            defer { model.testingPostgres = false }
            do {
                let endpoint = try await model.session.testPostgresConnection(settings)
                model.postgresTestFailed = false
                model.postgresTestMessage = (AppLanguage.english ? "Connected: \(endpoint)" : "连接成功：\(endpoint)")
            } catch {
                model.postgresTestFailed = true
                model.postgresTestMessage = error.localizedDescription
            }
        }
    }

    private func compareStructure() {
        if model.sqliteOpen {
            let panel = NSOpenPanel()
            panel.message = ui("选择作为目标的 SQLite 数据库。仅比较结构，不会写入目标。")
            panel.prompt = ui("比较")
            panel.canChooseDirectories = false
            guard panel.runModal() == .OK, let url = panel.url, let source = model.connectionLabel else { return }
            perform {
                let changes = try await model.session.compareSQLite(target: url)
                model.structureReview = StructureReviewState(source: source, target: url.path, changes: changes)
            }
        } else if model.activeEngine == .mysql {
            model.dataSourceTable = nil
            model.sourceSchema = model.selectedTable?.schema ?? model.mysql.database
            model.targetSchema = model.sourceSchema
            model.compareMySQLTarget = model.mysql
            model.showCompareMySQL = true
        } else {
            model.dataSourceTable = nil
            model.sourceSchema = model.selectedTable?.schema ?? schemaNames.first ?? "public"
            model.targetSchema = model.sourceSchema
            model.compareTarget = model.postgres
            model.showComparePostgres = true
        }
    }

    private func compareData() {
        guard let table = model.selectedTable, !table.isView, let source = model.connectionLabel else { return }
        if model.sqliteOpen {
            let panel = NSOpenPanel()
            panel.message = (AppLanguage.english ? "Choose a SQLite file containing “\(table.name)”. Comparison is read-only until you apply selected changes." : "选择含有同名表「\(table.name)」的目标 SQLite 文件。比较不会写入；提交时才同步所选差异。")
            panel.prompt = ui("比较")
            panel.canChooseDirectories = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            perform {
                let plan = try await model.session.compareSQLiteData(sourceTable: table, target: url)
                model.dataReview = DataReviewState(plan: plan, source: "\(source) / \(table.name)", target: "\(url.path) / \(table.name)")
            }
        } else if model.activeEngine == .mysql {
            model.dataSourceTable = table
            model.targetSchema = table.schema ?? model.mysql.database
            model.dataTargetTable = table.name
            model.compareMySQLTarget = model.mysql
            model.showCompareMySQL = true
        } else {
            model.dataSourceTable = table
            model.targetSchema = table.schema ?? "public"
            model.dataTargetTable = table.name
            model.compareTarget = model.postgres
            model.showComparePostgres = true
        }
    }

    private var mysqlCompareForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.dataSourceTable == nil ? ui("比较 MySQL 结构") : ui("比较 MySQL 数据")).font(.headline)
            Text(model.dataSourceTable.map { (AppLanguage.english ? "Source: \($0.label). Writes only after review and confirmation." : "源表：\($0.label)。预览和确认后才写入目标。") } ?? ui("当前连接是源。下方目标连接只用于读取结构。"))
                .foregroundStyle(.secondary)
            Form {
                if model.dataSourceTable == nil { WorkbenchField(ui("源数据库 (Schema)"), text: $model.sourceSchema) }
                Divider()
                MySQLConnectionFields(settings: $model.compareMySQLTarget)
                WorkbenchField(ui("目标数据库 (Schema)"), text: $model.targetSchema)
                if model.dataSourceTable != nil { WorkbenchField(ui("目标表"), text: $model.dataTargetTable) }
            }
            HStack {
                Spacer()
                Button(ui("取消")) { model.compareMySQLTarget.password = ""; model.showCompareMySQL = false }
                    .keyboardShortcut(.cancelAction)
                Button(ui("比较")) { compareMySQL() }.keyboardShortcut(.defaultAction)
                    .disabled(model.targetSchema.isEmpty || (model.dataSourceTable == nil ? model.sourceSchema.isEmpty : model.dataTargetTable.isEmpty))
            }
        }.padding(22).frame(width: 465).interactiveDismissDisabled()
    }

    private func compareMySQL() {
        let settings = model.compareMySQLTarget
        let sourceSchema = model.sourceSchema
        let targetSchema = model.targetSchema
        let sourceTable = model.dataSourceTable
        let targetTable = model.dataTargetTable
        let sourceLabel = model.connectionLabel ?? "MySQL"
        model.compareMySQLTarget.password = ""
        model.showCompareMySQL = false
        perform {
            if let sourceTable {
                let plan = try await model.session.compareMySQLData(sourceTable: sourceTable, target: settings, targetSchema: targetSchema, targetTable: targetTable)
                model.dataReview = DataReviewState(plan: plan, source: "\(sourceLabel) / \(sourceTable.label)",
                                                   target: "\(settings.label) / \(targetSchema).\(targetTable)")
            } else {
                let changes = try await model.session.compareMySQL(sourceSchema: sourceSchema, target: settings, targetSchema: targetSchema)
                model.structureReview = StructureReviewState(source: "\(sourceLabel) / \(sourceSchema)",
                                                            target: "\(settings.label) / \(targetSchema)", changes: changes)
            }
        }
    }

    private var postgresCompareForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.dataSourceTable == nil ? ui("比较 PostgreSQL 结构") : ui("比较 PostgreSQL 数据")).font(.headline)
            Text(model.dataSourceTable.map { (AppLanguage.english ? "Source: \($0.label). Writes only after review and confirmation." : "源表：\($0.label)。预览和确认后才写入目标。") } ?? ui("当前连接是源。下方目标连接只用于读取结构。"))
                .foregroundStyle(.secondary)
            Form {
                if model.dataSourceTable == nil { WorkbenchField(ui("源 Schema"), text: $model.sourceSchema) }
                Divider()
                PostgresConnectionFields(settings: $model.compareTarget)
                WorkbenchField(ui("目标 Schema"), text: $model.targetSchema)
                if model.dataSourceTable != nil { WorkbenchField(ui("目标表"), text: $model.dataTargetTable) }
            }
            HStack {
                Spacer()
                Button(ui("取消")) { model.compareTarget.password = ""; model.showComparePostgres = false }
                    .keyboardShortcut(.cancelAction)
                Button(ui("比较")) { comparePostgres() }.keyboardShortcut(.defaultAction)
                    .disabled(model.targetSchema.isEmpty || (model.dataSourceTable == nil ? model.sourceSchema.isEmpty : model.dataTargetTable.isEmpty))
            }
        }.padding(22).frame(width: 465).interactiveDismissDisabled()
    }

    private func comparePostgres() {
        let settings = model.compareTarget
        let sourceSchema = model.sourceSchema
        let targetSchema = model.targetSchema
        let sourceTable = model.dataSourceTable
        let targetTable = model.dataTargetTable
        let sourceLabel = model.connectionLabel ?? "PostgreSQL"
        model.compareTarget.password = ""
        model.showComparePostgres = false
        perform {
            if let sourceTable {
                let plan = try await model.session.comparePostgresData(sourceTable: sourceTable, target: settings, targetSchema: targetSchema, targetTable: targetTable)
                model.dataReview = DataReviewState(plan: plan, source: "\(sourceLabel) / \(sourceTable.label)",
                                                   target: "\(settings.label) / \(targetSchema).\(targetTable)")
            } else {
                let changes = try await model.session.comparePostgres(sourceSchema: sourceSchema, target: settings, targetSchema: targetSchema)
                model.structureReview = StructureReviewState(source: "\(sourceLabel) / \(sourceSchema)",
                                                            target: "\(settings.label) / \(targetSchema)", changes: changes)
            }
        }
    }

    private var selectedSQL: String {
        let sql = model.sql
        let selection = model.selection
        guard selection.length > 0, let range = Range(selection, in: sql) else { return sql }
        return String(sql[range])
    }

    @ViewBuilder private var results: some View {
        VStack(spacing: 0) {
            if let batch = model.queryBatch, batch.results.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.stack").foregroundStyle(.secondary).accessibilityHidden(true)
                        ForEach(batch.results.indices, id: \.self) { index in
                            let selected = index == model.queryResultIndex
                            WorkbenchActionButton(id: "query.result.\(index)",
                                                  title: (AppLanguage.english ? "\(selected ? "✓ " : "")Result \(index + 1)" : "\(selected ? "✓ " : "")结果 \(index + 1)"), enabled: !model.busy) {
                                model.selectQueryResult(index)
                            }
                        }
                    }.padding(6)
                }.fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            resultContent
        }
    }

    @ViewBuilder private var resultContent: some View {
        let result = model.result
        if ExplainPlanParser.isExplainResult(result) {
            ExplainPlanView(result: result)
        } else if model.resultMode == .chart && ResultChartView.canChart(result) {
            ResultChartView(result: result, chartKind: $model.chartKind)
        } else if model.connectionLabel == nil && result.columns.isEmpty {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Text(ui("快速连接数据库")).font(.title3.weight(.semibold))
                    Text(ui("选择一个引擎开始管理表结构、查询数据或可视化建模")).font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    quickConnectCard(title: "PostgreSQL", subtitle: ui("关系型 · 多结果集"), icon: "server.rack", color: .blue) {
                        model.showConnectionManager(.postgres)
                    }
                    quickConnectCard(title: "MySQL", subtitle: ui("MySQL 8.x / 协议兼容"), icon: "cylinder.split.1x2", color: .orange) {
                        model.showConnectionManager(.mysql)
                    }
                    quickConnectCard(title: "SQLite", subtitle: ui("本地数据库文件"), icon: "cylinder", color: .green) {
                        model.showConnectionManager(.sqlite)
                    }
                    quickConnectCard(title: "Redis", subtitle: ui("键值存储 · CLI"), icon: "bolt.horizontal.circle", color: .red) {
                        model.showRedis = true
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if result.columns.isEmpty {
            ContentUnavailableView(ui("暂无结果"), systemImage: "tablecells", description: Text(ui("运行查询，或从表操作中浏览数据。")))
        } else if model.resultMode == .record {
            recordForm
        } else {
            VStack(spacing: 0) {
                if let draft = model.gridEdit {
                    GridEditBar(draft: draft, setNull: { model.setGridValue(nil) }, setDefault: model.setGridDefault,
                                addRow: model.canAddGridRow ? model.addGridRow : nil,
                                save: { Task { await model.saveGridEdit() } }, discard: model.discardGridEdit)
                        .disabled(model.busy)
                    Divider()
                }
                GeometryReader { viewport in
                let widths = fittedWidths(result.columns, viewport.size.width)
                ScrollViewReader { reader in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if let draft = model.gridEdit {
                                ForEach(draft.inserts.indices, id: \.self) { index in
                                    newResultRow(draft, row: index, widths: widths).id("insert-\(index)")
                                }
                            }
                            ForEach(visibleResultRows.indices, id: \.self) { index in
                                resultRow(visibleResultRows[index], row: index, widths: widths)
                                    .background(Color(nsColor: .alternatingContentBackgroundColors[index % 2]))
                            }
                        } header: {
                            resultHeader(result.columns, widths: widths).fontWeight(.semibold)
                                .background(WorkbenchPalette.canvas)
                                .id("result-top")
                        }
                    }
                }
                .id("result-scroll-\(model.resultGeneration)-\(model.resultPage)-\(model.resultFilter)")
                .onChange(of: model.resultFilter) { _, _ in
                    model.resultPage = 0
                }
                .onChange(of: model.gridEdit?.inserts.count ?? 0) { old, count in
                    if count > old { reader.scrollTo("insert-\(count-1)", anchor: .leading) }
                }
                }
                }
            }
        }
    }

    @ViewBuilder private var recordForm: some View {
        let row = model.formRow
        if model.result.rows.indices.contains(row) {
            let displayed = model.result.rows[row]
            let draft = model.gridEdit
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Label((AppLanguage.english ? "Record \(row + 1) of \(model.result.rows.count)" : "单行表单 · 第 \(row + 1) / \(model.result.rows.count) 条"), systemImage: "list.bullet.rectangle")
                    WorkbenchActionButton(id: "record.previous", title: ui("上一条记录"), icon: "chevron.left",
                                          enabled: !model.busy && draft == nil && row > 0) { model.selectFormRow(row - 1) }
                    WorkbenchActionButton(id: "record.next", title: ui("下一条记录"), icon: "chevron.right",
                                          enabled: !model.busy && draft == nil && row + 1 < model.result.rows.count) { model.selectFormRow(row + 1) }
                    Spacer()
                    if let draft {
                        Text((AppLanguage.english ? "\(draft.changedCellCount) pending fields" : "\(draft.changedCellCount) 个字段待提交")).foregroundStyle(.secondary)
                        WorkbenchActionButton(id: "record.discard", title: ui("取消编辑"), enabled: !draft.saving,
                                              cancelAction: true, action: model.discardGridEdit)
                        WorkbenchActionButton(id: "record.commit", title: ui("保存此行"), enabled: !draft.saving && draft.hasChanges) {
                            Task { await model.saveGridEdit() }
                        }
                    } else {
                        WorkbenchActionButton(id: "record.edit", title: ui("编辑此行"), enabled: !model.busy && !model.gridEditableColumns.isEmpty) {
                            Task { await model.beginFormEdit() }
                        }
                    }
                }.padding(8)
                if let error = draft?.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        .textSelection(.enabled).padding(.horizontal, 8).padding(.bottom, 8)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(model.result.columns.indices, id: \.self) { column in
                            let name = model.result.columns[column]
                            let cell = model.gridCell(row: row, column: column)
                            let editable = cell != nil && draft != nil && model.gridEditableColumns.contains(name)
                            RecordField(name: name, primary: model.gridColumns.indices.contains(column) && model.gridColumns[column].primary,
                                        editable: editable, initialValue: cell.flatMap { draft?.originalValue(at: $0) },
                                        value: Binding(get: {
                                            if editable, let cell { return model.gridEdit?.value(at: cell) }
                                            return displayed[column]
                                        }, set: { model.setFormValue($0, column: column) }))
                        }
                    }.padding(12)
                }.disabled(draft?.saving == true || model.busy)
            }
        } else {
            ContentUnavailableView(ui("没有符合条件的记录"), systemImage: "list.bullet.rectangle")
        }
    }

    private func quickConnectCard(title: String, subtitle: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(color)
                    .frame(width: 40, height: 40)
                    .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 138, height: 112)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func fittedWidths(_ columns: [String], _ width: CGFloat) -> [CGFloat] {
        let base = columns.enumerated().map { model.columnWidth(for: $0.element, index: $0.offset) }
        let extra = max(0, width - CGFloat(base.count) * 4 - base.reduce(0,+))
        let flexible = columns.indices.filter { model.columnWidths[columns[$0]] == nil }
        let share = extra / CGFloat(max(1, flexible.count))
        var result = base
        for i in flexible { result[i] += share }
        if flexible.isEmpty && !result.isEmpty { result[result.count-1] += extra }
        return result
    }

    private func resultHeader(_ columns: [String], widths: [CGFloat]) -> some View {
        let hasAnyComment = columns.contains { model.resultColumnComments[$0.lowercased()] != nil }
        let headerHeight: CGFloat = hasAnyComment ? 40 : 30
        return HStack(spacing: 0) {
            ForEach(columns.indices, id: \.self) { index in
                let column = columns[index]
                let comment = model.resultColumnComments[column.lowercased()]
                let priority = model.tableSort.firstIndex { $0.column == column }
                let sort = priority.map { model.tableSort[$0] }
                HStack(spacing: 4) {
                    if let comment {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(comment)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(column)
                                .font(.system(size: 10, design: .monospaced))
                                .fontWeight(.regular)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .help("\(comment)\n\(column)")
                    } else {
                        Text(column).lineLimit(1).help(column)
                    }
                    Spacer(minLength: 0)
                    if serverTableFilter {
                        let direction = sort.map { $0.ascending ? ui("当前升序，改为降序") : ui("当前降序，改为升序") } ?? ui("升序")
                        if let priority, model.tableSort.count > 1 {
                            Text("\(priority + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        let order = priority.map { (AppLanguage.english ? "Sort key \($0 + 1), " : "第 \($0 + 1) 排序列，") } ?? ""
                        WorkbenchActionButton(id: "results.sort.\(index)", title: (AppLanguage.english ? "\(column): \(order)\(direction). Hold Shift to preserve other sort keys." : "\(column)：\(order)\(direction)；按住 Shift 保留其他排序列"),
                                              icon: sort.map { $0.ascending ? "arrow.up" : "arrow.down" } ?? "arrow.up.arrow.down",
                                              enabled: !model.busy && model.gridEdit == nil) {
                            let adding = model.appendNextSort || NSEvent.modifierFlags.contains(.shift)
                            perform { try await model.toggleTableSort(column, adding: adding) }
                        }
                    }
                }.padding(.horizontal, 9).frame(width: widths[index], height: headerHeight, alignment: .leading)
                Rectangle()
                    .fill(Color.secondary.opacity(0.25))
                    .frame(width: 1, height: headerHeight).frame(width: 4)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let base = model.columnWidth(for: column, index: index)
                                model.columnWidths[column] = max(72, min(600, base + value.translation.width * 0.25))
                            }
                    )
                    .help(ui("拖动调整列宽"))
            }
        }.font(.system(.body, design: .monospaced))
    }

    private func newResultRow(_ draft: GridEditDraft, row: Int, widths: [CGFloat]) -> some View {
        HStack(spacing: 0) {
            ForEach(draft.columns.indices, id: \.self) { index in
                let column = draft.columns[index]
                let cell = GridEditDraft.Cell(row: .insert(row), column: index)
                let value = draft.insertValue(row: row, column: index)
                let label = value.map { $0.parameter ?? "NULL" } ?? ui("默认值")
                HStack(spacing: 4) {
                    if draft.active == cell && column.insertable {
                        GridCellInput(value: Binding(get: { model.gridEdit?.value(at: cell) ?? "" }, set: { model.setGridValue($0, in: cell) }),
                                      columnName: column.name, saving: draft.saving || model.busy, placeholder: label,
                                      onTab: { model.moveGridEditColumn(delta: $0) })
                    } else {
                        Text(label).lineLimit(1).foregroundStyle(value == nil ? Color.secondary : Color.primary)
                        Spacer(minLength: 0)
                        if column.insertable {
                            WorkbenchActionButton(id: "grid.insert.edit.\(row).\(index)", title: (AppLanguage.english ? "Enter \(column.name)" : "输入 \(column.name)"), icon: "pencil", enabled: !draft.saving && !model.busy) {
                                model.selectNewGridCell(cell)
                            }
                        }
                    }
                }.padding(.horizontal, 9).frame(width: widths[index], height: 30, alignment: .leading)
                    .contentShape(Rectangle())
                    .highPriorityGesture(TapGesture(count: 2).onEnded {
                        guard column.insertable, draft.active != cell, !draft.saving, !model.busy else { return }
                        model.selectNewGridCell(cell)
                    }, including: draft.active == cell ? .subviews : .all)
                Divider().frame(width: 4)
            }
        }.background(Color.accentColor.opacity(0.12))
            .accessibilityLabel((AppLanguage.english ? "Pending insert \(row + 1)" : "待新增第 \(row + 1) 行"))
    }

    private func resultRow(_ cells: [String?], row: Int, widths: [CGFloat]) -> some View {
        HStack(spacing: 0) {
            ForEach(cells.indices, id: \.self) { index in
                let colName = index < model.result.columns.count ? model.result.columns[index] : "col_\(index + 1)"
                let cell = model.gridCell(row: row, column: index)
                let changed = cell.map { model.gridEdit?.isChanged($0) == true } ?? false
                let displayed = changed ? cell.flatMap { model.gridEdit?.value(at: $0) } : cells[index]
                let isSelectedCell = model.selectedResultCell == .init(row: row, column: index)
                let isEditingCell = cell != nil && model.gridEdit?.active == cell
                HStack(spacing: 4) {
                    if let cell, let draft = model.gridEdit, draft.active == cell {
                        GridCellInput(value: Binding(get: { model.gridEdit?.value(at: cell) ?? "" }, set: { model.setGridValue($0, in: cell) }),
                                      columnName: model.result.columns[index], saving: draft.saving || model.busy,
                                      onTab: { model.moveGridEditColumn(delta: $0) })
                    } else {
                        if let textVal = displayed {
                            Text(textVal).lineLimit(1)
                                .foregroundStyle(Color.primary)
                                .textSelection(.enabled)
                                .help(textVal)
                        } else {
                            Text("NULL")
                                .font(.system(.caption, design: .monospaced).italic())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                .help("NULL")
                        }
                        Spacer(minLength: 0)
                        if serverTableFilter, model.gridEditableColumns.contains(model.result.columns[index]) {
                            WorkbenchActionButton(id: "grid.edit.\(row).\(index)", title: (AppLanguage.english ? "Edit \(model.result.columns[index])" : "编辑 \(model.result.columns[index])"), icon: "pencil", enabled: !model.busy && model.gridEdit?.saving != true) {
                                Task { await model.beginGridEdit(row: row, column: index) }
                            }
                        }
                    }
                }.padding(.horizontal, 9).frame(width: widths[index], height: 30, alignment: .leading)
                    .background(isEditingCell ? Color.primary.opacity(0.06) : (changed ? Color.accentColor.opacity(0.10) : (isSelectedCell ? Color.primary.opacity(0.045) : Color.clear)))
                    .overlay(
                        Rectangle()
                            .stroke(isEditingCell ? Color.primary.opacity(0.22) : (isSelectedCell ? Color.primary.opacity(0.16) : Color.clear), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.selectedResultCell = .init(row: row, column: index)
                    }
                    .onCopyCommand {
                        let copyValue = displayed ?? "NULL"
                        model.status = ui("已复制单元格值")
                        return [NSItemProvider(object: copyValue as NSString)]
                    }
                    .highPriorityGesture(TapGesture(count: 2).onEnded {
                        if serverTableFilter && model.gridEdit?.active != cell {
                            Task { await model.beginGridEdit(row: row, column: index) }
                        }
                    })
                    .contextMenu {
                        Button(ui("查看完整内容 / 格式化 JSON…"), systemImage: "doc.text.magnifyingglass") {
                            model.cellInspector = CellInspectorPayload(column: colName, rowNumber: row + 1, value: displayed)
                        }
                        Divider()
                        Button(ui("复制单元格值"), systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(displayed ?? "NULL", forType: .string)
                            model.status = ui("已复制单元格值")
                        }
                        Button(ui("复制列名")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(colName, forType: .string)
                            model.status = ui("已复制列名")
                        }
                        Button(ui("复制为 WHERE 条件")) {
                            let id = model.activeEngine == .mysql ? MySQL.identifier(colName) : Database.identifier(colName)
                            let cond = displayed == nil ? "\(id) IS NULL" : "\(id) = \(ResultExporter.sqlLiteral(displayed))"
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cond, forType: .string)
                            model.status = ui("已复制 WHERE 条件")
                        }
                        Divider()
                        Button(ui("复制整行 (TSV)")) {
                            let tsv = cells.map { $0 ?? "NULL" }.joined(separator: "\t")
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(tsv, forType: .string)
                            model.status = ui("已复制整行 (TSV)")
                        }
                        Button(ui("复制整行为 SQL INSERT")) {
                            let tbl = model.selectedTable?.name ?? "exported_table"
                            let sql = ResultExporter.rowAsInsert(tableName: tbl, columns: model.result.columns, row: cells, mysql: model.activeEngine == .mysql)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sql, forType: .string)
                            model.status = ui("已复制整行为 SQL INSERT")
                        }
                        Button(ui("复制整行为 JSON")) {
                            let json = ResultExporter.rowAsJSON(columns: model.result.columns, row: cells)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(json, forType: .string)
                            model.status = ui("已复制整行为 JSON")
                        }
                    }
                Divider().frame(width: 4)
            }
        }.font(.system(.body, design: .monospaced))
    }

    private func perform(allowGridDraft: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !model.busy, model.tabToClose == nil, model.gridEdit == nil || (allowGridDraft && model.gridEdit?.saving == false) else { return }
        model.busy = true
        Task { @MainActor in
            defer { model.busy = false }
            do { try await operation() }
            catch {
                model.reportStatus((AppLanguage.english ? "Operation failed: \(error.localizedDescription)" : "操作失败：\(error.localizedDescription)"), kind: .error)
                model.failure = error.localizedDescription
            }
        }
    }

    private func chooseSQLiteFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.connectSQLiteFile(url, create: false) }
    }

    private func createSQLiteFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "new-database.sqlite"
        panel.message = ui("选择新 SQLite 数据库文件的保存位置。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.connectSQLiteFile(url, create: true) }
    }

    private func openNewTableDesigner() {
        let defaultSchema = model.selectedTable?.schema ?? (model.activeEngine == .postgres ? "public" : nil)
        model.tableDesigner = TableDesignerState.newTable(engine: model.activeEngine, defaultSchema: defaultSchema)
    }

    private func openTableDesigner(for object: DatabaseObject) {
        perform {
            let columns = try await model.session.designColumns(for: object)
            model.tableDesigner = TableDesignerState.editTable(engine: model.activeEngine, object: object, columns: columns)
        }
    }

    private func openDataGenerator(for object: DatabaseObject) {
        perform {
            let columns = try await model.session.designColumns(for: object)
            let configs = columns.map(ColumnGeneratorConfig.smartDefault(for:))
            model.dataGenerator = DataGeneratorPayload(engine: model.activeEngine, table: object, configs: configs)
        }
    }

    private func inspectDDL(for object: DatabaseObject) {
        perform {
            let ddl = try await model.session.tableDDL(object)
            model.tableDDL = TableDDLPayload(object: object, ddl: ddl)
        }
    }

    private func openERDiagram() {
        perform {
            model.status = ui("正在生成 ER 关系图…")
            let title = model.connectionLabel ?? ui("数据库")
            model.erModel = try await model.session.erModel(title: title)
            model.status = ui("已生成 ER 关系图。")
        }
    }

    private func runExplain() {
        let query = selectedSQL
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        perform {
            let start = Date()
            let plan = try await model.session.explain(query)
            model.lastDurationMs = max(1, Int(Date().timeIntervalSince(start) * 1000))
            model.clearQueryBatch()
            model.pagedTable = nil
            model.result = plan
            model.resultPage = 0
            model.resultMode = .table
            model.status = (AppLanguage.english ? "Plan ready · \(plan.rows.count) rows" : "执行计划分析完成 · \(plan.rows.count) 行")
        }
    }

    private func dropObject(_ object: DatabaseObject) {
        perform {
            let target = model.activeEngine == .mysql ? MySQL.qualified(object) : object.qualifiedName
            _ = try await model.session.run("DROP \(object.isView ? "VIEW" : "TABLE") \(target);")
            let refreshed = try await model.session.objects()
            refreshObjects(refreshed)
            model.completionWords = await model.session.completionWords(for: refreshed)
            model.status = (AppLanguage.english ? "Dropped \(object.label)." : "已删除 \(object.label)。")
        }
    }

    private func truncateObject(_ object: DatabaseObject) {
        perform {
            let target = model.activeEngine == .mysql ? MySQL.qualified(object) : object.qualifiedName
            let sql = model.activeEngine == .sqlite ? "DELETE FROM \(target);" : "TRUNCATE TABLE \(target);"
            _ = try await model.session.run(sql)
            model.status = (AppLanguage.english ? "Removed all rows from \(object.label)." : "已清空表 \(object.label) 的全部数据。")
        }
    }

    private func executeSQLFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.message = ui("选择要在当前连接执行的 .sql 脚本文件。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            execute(content)
        } catch {
            model.failure = error.localizedDescription
        }
    }

    private func dumpDatabaseSQL(objects: [DatabaseObject], name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(name.replacingOccurrences(of: " ", with: "_"))_dump.sql"
        panel.message = ui("导出表结构（DDL）与数据（INSERT 语句）为 SQL 脚本。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            model.status = ui("正在转储 SQL…")
            let count = try await model.session.dumpSQL(objects: objects, to: url)
            model.status = (AppLanguage.english ? "Dumped \(count) rows to \(url.lastPathComponent)." : "已转储 \(count) 行到 \(url.lastPathComponent)。")
        }
    }

    private func exportResult(format: ExportFormat) {
        guard let result = model.exportableResult else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        let baseName = model.selectedTable?.name ?? "results"
        panel.nameFieldStringValue = "\(baseName).\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoded = ResultExporter.encode(result, format: format, tableName: baseName, mysql: model.activeEngine == .mysql)
            try encoded.write(to: url, atomically: true, encoding: .utf8)
            model.status = (AppLanguage.english ? "Exported \(result.rows.count) rows (\(format.rawValue)) to \(url.lastPathComponent)." : "已导出 \(result.rows.count) 行（\(format.rawValue)）到 \(url.lastPathComponent)。")
        } catch {
            model.failure = error.localizedDescription
        }
    }

    private func refreshConnection() {
        perform {
            model.status = ui("正在刷新数据库对象…")
            let objects = try await model.session.objects()
            refreshObjects(objects)
            model.extraObjects = await model.session.extraObjects()
            model.completionWords = await model.session.completionWords(for: objects)
            model.status = (AppLanguage.english ? "Refreshed · \(objects.count) tables or views · \(model.extraObjects.count) other objects" : "对象已刷新 · \(objects.count) 个表或视图 · \(model.extraObjects.count) 个扩展对象")
        }
    }

    private func disconnect() {
        perform {
            await model.disconnectActiveConnection()
        }
    }

    var backupCenter: some View {
        let source = model.sqliteOpen ? model.connectionLabel : nil
        return VStack(alignment: .leading, spacing: 14) {
            Label(ui("备份中心"), systemImage: "externaldrive").font(.title2.weight(.semibold))
            Label(source.map { (AppLanguage.english ? "Source: \($0)" : "来源：\($0)") } ?? ui("当前会话没有打开 SQLite 文件"), systemImage: "cylinder")
            Text(ui("目前支持把当前 SQLite 数据库保存为独立文件，不关闭当前连接。"))
                .font(.caption).foregroundStyle(.secondary)
            if let error = model.backupError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(ui("关闭")) { model.showBackup = false }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button(ui("保存备份…"), systemImage: "square.and.arrow.down") { chooseSQLiteBackupTarget() }
                    .disabled(source == nil || model.busy)
            }
        }.padding(22).frame(width: 440).interactiveDismissDisabled(model.busy)
    }

    private func chooseSQLiteBackupTarget() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "backup.sqlite"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.saveSQLiteBackup(to: url) }
    }

    private func browse(_ table: DatabaseObject) {
        perform {
            try await model.loadTablePage(table)
        }
    }

    private func turnTablePage(_ table: DatabaseObject, backwards: Bool) {
        perform(allowGridDraft: true) { try await model.turnTablePage(table, backwards: backwards) }
    }

    private func applyTableFilter(_ filter: String) {
        guard serverTableFilter, let table = model.pagedTable else { return }
        perform {
            try await model.loadTablePage(table, filter: filter, sort: model.tableSort, columnFilter: model.columnFilter)
            model.status = filter.isEmpty ? ui("已清除筛选。") : (AppLanguage.english ? "Filter applied · \(model.result.rows.count) rows on this page" : "已应用整表筛选 · 当前页 \(model.result.rows.count) 行")
        }
    }

    private func describe(_ table: DatabaseObject) {
        perform {
            model.resultColumnComments = [:]
            model.result = try await model.session.describe(table)
            model.selectedTable = table
            model.tableTab = .structure
            model.clearQueryBatch()
            model.pagedTable = nil
            if model.resultMode == .record { model.resultMode = .table }
            model.appliedTableFilter = ""
            model.tableSort = []
            model.columnFilter = Postgres.ColumnFilter()
            model.resultPage = 0
            model.resultFilter = ""
            model.status = (AppLanguage.english ? "\(table.label) · \(model.result.rows.count) columns" : "\(table.label) · \(model.result.rows.count) 个字段")
        }
    }

    private func editTable(_ object: DatabaseObject? = nil) {
        guard let table = object ?? model.selectedTable else { return }
        perform {
            model.tableEditor = TableEditorState(snapshot: try await model.session.editSnapshot(table))
        }
    }

    private func execute(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let review = QueryReview(query, postgres: model.activeEngine == .postgres)
        if !review.warnings.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = (AppLanguage.english ? "Run on “\(model.connectionLabel ?? model.activeEngine.rawValue)”?" : "确认在「\(model.connectionLabel ?? model.activeEngine.rawValue)」执行？")
            var lines = Array(review.warnings.prefix(5))
            if review.warnings.count > 5 { lines.append((AppLanguage.english ? "\(review.warnings.count - 5) additional warnings." : "另有 \(review.warnings.count - 5) 项提醒。")) }
            alert.informativeText = lines.joined(separator: "\n") + ui("\n\n请先确认连接和备份，已提交的更改可能无法撤销。")
            alert.addButton(withTitle: ui("取消")).keyEquivalent = "\r"
            alert.addButton(withTitle: ui("仍然执行")).hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        perform {
            model.result = QueryResult()
            model.clearQueryBatch()
            model.pagedTable = nil
            if model.resultMode == .record { model.resultMode = .table }
            model.appliedTableFilter = ""
            model.tableSort = []
            model.columnFilter = Postgres.ColumnFilter()
            model.resultFilter = ""
            model.resultPage = 0
            let start = Date()
            let connName = model.connectionLabel ?? ui("未命名连接")
            let engineName = model.activeEngine.rawValue
            do {
                let batch = try await model.session.runQueryBatch(query)
                let durationMs = max(1, Int(Date().timeIntervalSince(start) * 1000))
                model.lastDurationMs = durationMs
                model.resultColumnComments = await model.fetchColumnComments(forSQL: query)
                model.showQueryBatch(batch)
                QueryHistoryStore.shared.record(sql: query, connection: connName, engine: engineName, durationMs: durationMs,
                                                rowCount: batch.results.first?.rows.count ?? Int(batch.summary.changes), succeeded: true)
                if review.refreshCatalog, let refreshed = try? await model.session.objects() {
                    refreshObjects(refreshed)
                    model.completionWords = await model.session.completionWords(for: refreshed)
                }
            } catch {
                let durationMs = max(1, Int(Date().timeIntervalSince(start) * 1000))
                model.lastDurationMs = durationMs
                QueryHistoryStore.shared.record(sql: query, connection: connName, engine: engineName, durationMs: durationMs,
                                                rowCount: 0, succeeded: false, errorMessage: error.localizedDescription)
                // Earlier statements may already have succeeded before a later statement failed.
                if review.refreshCatalog, let refreshed = try? await model.session.objects() { refreshObjects(refreshed) }
                throw error
            }
        }
    }

    private func refreshObjects(_ objects: [DatabaseObject]) {
        model.objects = objects
        if let selection = model.selectedTable, !objects.contains(selection) { model.selectedTable = nil }
    }

    private func importCSV() {
        guard let selectedTable = model.selectedTable else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            let count = try await model.session.importCSV(url, into: selectedTable)
            model.status = (AppLanguage.english ? "\(selectedTable.label): imported \(count) rows." : "已向 \(selectedTable.label) 导入 \(count) 行。")
        }
    }

    private func exportCSV() {
        guard let result = model.exportableResult else { return }
        let paged = model.pagedTable != nil
        let destination = exportDestination ?? chooseExportDestination
        guard let url = destination(result, paged) else { return }
        do {
            try CSV.encode(result).write(to: url, atomically: true, encoding: .utf8)
            model.status = (AppLanguage.english ? "Exported \(result.rows.count) rows to \(url.lastPathComponent)." : "已导出 \(result.rows.count) 行到 \(url.lastPathComponent)。")
        } catch { model.failure = error.localizedDescription }
    }

    private func chooseExportDestination(_ result: QueryResult, _ paged: Bool) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "results.csv"
        panel.message = paged ? ui("导出当前页的全部行。") : result.truncated ? ui("只导出查询预览的前 1000 行。") : ui("导出当前结果表格。")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct PostgresConnectionFields: View {
    @Binding var settings: PostgresSettings

    var body: some View {
        WorkbenchField(ui("主机"), text: $settings.host)
        WorkbenchField(ui("端口"), text: $settings.port)
        WorkbenchField(ui("数据库"), text: $settings.database)
        WorkbenchField(ui("用户名"), text: $settings.user)
        WorkbenchSecureField(ui("密码"), text: $settings.password)
        WorkbenchChoice("TLS", selection: $settings.sslMode, display: { Text(PostgresSettings.sslModeTitle(settings.sslMode)) }) {
            Text(ui("优先加密（不支持则明文）")).tag("prefer")
            Text(ui("不加密")).tag("disable")
            Text(ui("要求加密（不校验证书）")).tag("require")
            Text(ui("验证证书")).tag("verify-ca")
            Text(ui("验证证书和主机名")).tag("verify-full")
        }
    }
}

private struct MySQLConnectionFields: View {
    @Binding var settings: MySQLSettings
    var body: some View {
        WorkbenchField(ui("主机"), text: $settings.host)
        WorkbenchField(ui("端口"), text: $settings.port)
        WorkbenchField(ui("数据库"), text: $settings.database)
        WorkbenchField(ui("用户名"), text: $settings.user)
        WorkbenchSecureField(ui("密码"), text: $settings.password)
    }
}

private struct SSHTunnelFields: View {
    @Binding var tunnel: SSHTunnelSettings
    var body: some View {
        Toggle(ui("使用 SSH 隧道"), isOn: $tunnel.enabled)
        if tunnel.enabled {
            WorkbenchField(ui("SSH 主机"), text: $tunnel.host, prompt: "bastion.example.com")
            WorkbenchField(ui("SSH 端口"), text: $tunnel.port)
            WorkbenchField(ui("SSH 用户名"), text: $tunnel.user)
            WorkbenchField(ui("私钥路径（可选）"), text: $tunnel.identityFile, prompt: "~/.ssh/id_ed25519")
        }
    }
}
