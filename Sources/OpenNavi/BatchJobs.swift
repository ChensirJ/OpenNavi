import Darwin
import Foundation

struct BatchDestination: Codable, Equatable {
    enum Engine: String, Codable { case sqlite, postgres }
    let engine: Engine
    let address: [String]

    init(sqlite url: URL) {
        engine = .sqlite
        address = [url.standardizedFileURL.resolvingSymlinksInPath().path]
    }

    init(postgres settings: PostgresSettings) {
        engine = .postgres
        address = [settings.host, settings.port, settings.database, settings.user, settings.sslMode]
    }

    var title: String {
        if engine == .sqlite { return address.first ?? "SQLite" }
        guard address.count == 5 else { return "PostgreSQL" }
        return "\(address[3])@\(address[0]):\(address[1])/\(address[2])"
    }
}

struct BatchStep: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case sql = "执行 SQL", importCSV = "导入 CSV", exportCSV = "导出 CSV" }
    var id = UUID()
    var kind: Kind = .sql
    var sql = ""
    var file = ""
    var schema = ""
    var table = ""
    var replaceFile = false

    var title: String {
        switch kind {
        case .sql: return ui(kind.rawValue)
        case .importCSV: return "\(ui(kind.rawValue)) → \(schema).\(table)"
        case .exportCSV: return "\(ui(kind.rawValue)) → \(URL(fileURLWithPath: file).lastPathComponent)"
        }
    }
}

struct BatchJob: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var destination: BatchDestination
    var stopOnError = true
    var steps: [BatchStep] = []

    func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !steps.isEmpty else {
            throw DatabaseError(message: ui("请填写作业名称并至少添加一个步骤。"))
        }
        guard Set(steps.map(\.id)).count == steps.count else { throw DatabaseError(message: ui("存在重复的步骤标识。")) }
        for (offset, step) in steps.enumerated() {
            let validSQL = !step.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !step.sql.contains("\0")
            let validFile = step.file.hasPrefix("/") && !step.file.contains("\0") && URL(fileURLWithPath: step.file).pathExtension.lowercased() == "csv"
            let validTable = !step.table.isEmpty && !step.schema.isEmpty && !step.table.contains("\0") && !step.schema.contains("\0") &&
                (destination.engine != .sqlite || step.schema == "main")
            let valid: Bool
            switch step.kind {
            case .sql: valid = validSQL
            case .importCSV: valid = validFile && validTable
            case .exportCSV: valid = validFile && validSQL
            }
            guard valid else { throw DatabaseError(message: (AppLanguage.english ? "Step \(offset + 1) needs SQL, a CSV path or a valid target table." : "第 \(offset + 1) 步缺少 SQL、CSV 文件路径或有效的目标表。")) }
            if step.kind == .exportCSV, destination.engine == .sqlite,
               URL(fileURLWithPath: step.file).standardizedFileURL.resolvingSymlinksInPath().path == destination.address.first {
                throw DatabaseError(message: (AppLanguage.english ? "Step \(offset + 1) cannot export over the source database." : "第 \(offset + 1) 步的导出路径不能是源数据库文件。"))
            }
        }
    }
}

enum BatchStatus: String, Codable {
    case queued, running, succeeded, failed, skipped, interrupted

    var title: String {
        switch self {
        case .queued: return ui("等待")
        case .running: return ui("运行中")
        case .succeeded: return ui("成功")
        case .failed: return ui("失败")
        case .skipped: return ui("跳过")
        case .interrupted: return ui("中断")
        }
    }
}

struct BatchStepResult: Identifiable, Codable, Equatable {
    let id: UUID
    let title: String
    var status: BatchStatus = .queued
    var started: Date?
    var ended: Date?
    var message = ""
}

struct BatchRun: Identifiable, Codable, Equatable {
    let id: UUID
    let jobID: UUID
    let jobName: String
    let destination: BatchDestination
    var status: BatchStatus = .running
    let started: Date
    var ended: Date?
    var message = ""
    var steps: [BatchStepResult]
    var scheduled: BatchOccurrence?
}

struct BatchInventory: Codable, Equatable {
    var jobs: [BatchJob] = []
    var runs: [BatchRun] = []
    var schedules: [BatchSchedule] = []

    private enum CodingKeys: String, CodingKey { case jobs, runs, schedules }

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        jobs = try fields.decode([BatchJob].self, forKey: .jobs)
        runs = try fields.decode([BatchRun].self, forKey: .runs)
        schedules = try fields.decodeIfPresent([BatchSchedule].self, forKey: .schedules) ?? []
    }
}

final class BatchStore {
    static let shared = BatchStore(directory: OpenNaviStorage.location("BatchJobs"))
    let directory: URL
    private var storeURL: URL { directory.appendingPathComponent("jobs.json") }

    init(directory: URL) { self.directory = directory }

    private func leaseURL(_ id: UUID) -> URL { directory.appendingPathComponent("run-\(id.uuidString).lock") }

    func schedulerLease() throws -> Lease? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try Lease(directory.appendingPathComponent("scheduler.lock"), blocking: false)
    }

    final class Lease {
        private let descriptor: Int32

        init?(_ url: URL, blocking: Bool) throws {
            let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw BatchStore.ioError(ui("无法打开作业锁")) }
            let status = flock(descriptor, blocking ? LOCK_EX : LOCK_EX | LOCK_NB)
            if status != 0 {
                let unavailable = errno == EWOULDBLOCK
                let error = BatchStore.ioError(ui("无法锁定作业存储"))
                close(descriptor)
                if unavailable && !blocking { return nil }
                throw error
            }
            self.descriptor = descriptor
        }

        deinit { close(descriptor) }
    }

    private static func ioError(_ action: String) -> DatabaseError {
        DatabaseError(message: "\(action)：\(String(cString: strerror(errno)))")
    }

    func inventory() throws -> BatchInventory { try access { $0 } }

    func save(_ job: BatchJob) throws {
        try job.validate()
        try access { document in
            guard !document.runs.contains(where: { $0.jobID == job.id && $0.status == .running }) else {
                throw DatabaseError(message: ui("不能编辑正在运行的作业。"))
            }
            if let position = document.jobs.firstIndex(where: { $0.id == job.id }) { document.jobs[position] = job }
            else { document.jobs.append(job) }
        }
    }

    func remove(_ jobID: UUID) throws {
        try access { document in
            guard !document.runs.contains(where: { $0.jobID == jobID && $0.status == .running }) else {
                throw DatabaseError(message: ui("不能移除正在运行的作业。"))
            }
            document.jobs.removeAll { $0.id == jobID }
            document.schedules.removeAll { $0.jobID == jobID }
        }
    }

    typealias Claim = (job: BatchJob, run: BatchRun, lease: Lease)

    func start(_ jobID: UUID, destination: BatchDestination) throws -> Claim {
        try access { document in
            guard let job = document.jobs.first(where: { $0.id == jobID }), job.destination == destination else {
                throw DatabaseError(message: ui("请先打开作业保存时绑定的数据库连接。"))
            }
            try job.validate()
            guard !document.runs.contains(where: { $0.jobID == jobID && $0.status == .running }) else {
                throw DatabaseError(message: ui("此作业正在运行。"))
            }
            return try claim(job, occurrence: nil, at: Date(), document: &document)
        }
    }

    func saveSchedule(_ edit: BatchSchedule, now: Date = Date()) throws {
        try edit.validate()
        try access { document in
            guard document.jobs.contains(where: { $0.id == edit.jobID }) else { throw DatabaseError(message: ui("请先保存批作业。")) }
            let position = document.schedules.firstIndex { $0.jobID == edit.jobID }
            let previous = position.map { document.schedules[$0] }
            var schedule = previous ?? edit
            schedule.reconfigure(from: edit, previous: previous, now: now)
            if let position { document.schedules[position] = schedule } else { document.schedules.append(schedule) }
        }
    }

    func claimScheduled(now: Date, excluding: Set<UUID> = []) throws -> Claim? {
        try access { document in
            let eligible = document.schedules.indices.filter {
                let schedule = document.schedules[$0]
                return schedule.enabled && !excluding.contains(schedule.jobID) && schedule.nextFire.map { $0 <= now } == true
            }.sorted {
                (document.schedules[$0].nextFire ?? .distantFuture) < (document.schedules[$1].nextFire ?? .distantFuture)
            }
            for index in eligible {
                let schedule = document.schedules[index]
                try schedule.validate()
                guard let job = document.jobs.first(where: { $0.id == schedule.jobID }), let first = schedule.nextFire else { continue }
                let due = schedule.occurrences(from: first, through: now)
                // Persist this cursor and the corresponding history entry in the same locked write.
                document.schedules[index].nextFire = schedule.following(due.last)
                document.schedules[index].lastProcessed = due.last
                if now.timeIntervalSince(due.last) > BatchSchedule.grace {
                    skip(job, occurrence: due, at: now, message: (AppLanguage.english ? "Missed \(due.count) run(s) outside the 90-second grace period. No retries." : "错过计划（\(due.count) 次）；超过 90 秒宽限期，未补跑。"), document: &document)
                    continue
                }
                if due.count > 1 {
                    let missed = BatchOccurrence(scheduleID: schedule.id, first: first,
                                                 last: due.last.addingTimeInterval(-schedule.interval), count: due.count - 1)
                    skip(job, occurrence: missed, at: now, message: (AppLanguage.english ? "Missed \(missed.count) run(s). Past runs will not be replayed." : "错过计划（\(missed.count) 次）；不会补跑历史触发。"), document: &document)
                }
                let current = BatchOccurrence(scheduleID: schedule.id, first: due.last, last: due.last, count: 1)
                if document.runs.contains(where: { $0.jobID == job.id && $0.status == .running }) {
                    skip(job, occurrence: current, at: now, message: ui("同一作业已有实例在运行；本次计划已跳过。"), document: &document)
                    continue
                }
                return try claim(job, occurrence: current, at: now, document: &document)
            }
            return nil
        }
    }

    private func claim(_ job: BatchJob, occurrence: BatchOccurrence?, at time: Date, document: inout BatchInventory) throws -> Claim {
        let run = makeRun(job, occurrence: occurrence, at: time)
        guard let lease = try Lease(leaseURL(run.id), blocking: false) else { throw DatabaseError(message: ui("无法启动作业。")) }
        document.runs.insert(run, at: 0)
        return (job, run, lease)
    }

    private func makeRun(_ job: BatchJob, occurrence: BatchOccurrence?, at time: Date) -> BatchRun {
        BatchRun(id: UUID(), jobID: job.id, jobName: job.name, destination: job.destination, started: time,
                 steps: job.steps.map { BatchStepResult(id: $0.id, title: $0.title) }, scheduled: occurrence)
    }

    private func skip(_ job: BatchJob, occurrence: BatchOccurrence, at time: Date, message: String, document: inout BatchInventory) {
        var run = makeRun(job, occurrence: occurrence, at: time)
        BatchRunner.end(&run, message: message, status: .skipped, now: time)
        document.runs.insert(run, at: 0)
    }

    func record(_ run: BatchRun) throws {
        try access { document in
            guard let position = document.runs.firstIndex(where: { $0.id == run.id && $0.status == .running }) else {
                throw DatabaseError(message: ui("作业运行记录已失效。"))
            }
            document.runs[position] = run
        }
        if run.status != .running { try? FileManager.default.removeItem(at: leaseURL(run.id)) }
    }

    private func access<T>(_ operation: (inout BatchInventory) throws -> T) throws -> T {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let lock = try Lease(directory.appendingPathComponent("store.lock"), blocking: true) else {
            throw DatabaseError(message: ui("作业存储已被锁定。"))
        }
        return try withExtendedLifetime(lock) {
            var document = BatchInventory()
            if files.fileExists(atPath: storeURL.path) { document = try JSONDecoder().decode(BatchInventory.self, from: Data(contentsOf: storeURL)) }
            let original = document
            for index in document.runs.indices where document.runs[index].status == .running {
                let url = leaseURL(document.runs[index].id)
                if let endedRun = try Lease(url, blocking: false) {
                    withExtendedLifetime(endedRun) {
                        document.runs[index].status = .interrupted
                        document.runs[index].ended = Date()
                        document.runs[index].message = ui("进程中断，正在运行的步骤可能已产生输出，请核对后再运行。")
                        for position in document.runs[index].steps.indices {
                            switch document.runs[index].steps[position].status {
                            case .running: document.runs[index].steps[position].status = .interrupted
                            case .queued: document.runs[index].steps[position].status = .skipped
                            default: continue
                            }
                            document.runs[index].steps[position].ended = Date()
                        }
                        try? files.removeItem(at: url)
                    }
                }
            }
            let result = try operation(&document)
            var completed = 0
            document.runs = document.runs.filter {
                if $0.status == .running { return true }
                completed += 1
                return completed <= 100
            }
            if document != original { try JSONEncoder().encode(document).write(to: storeURL, options: .atomic) }
            return result
        }
    }
}

enum BatchConnection {
    case sqlite(Database), postgres(Postgres), mysql(MySQL)

    func execute(_ step: BatchStep) throws -> String {
        switch step.kind {
        case .sql:
            let result: QueryResult
            switch self {
            case .sqlite(let database): result = try database.batchSQL(step.sql)
            case .postgres(let database): result = try database.batchSQL(step.sql)
            case .mysql(let database): result = try database.batchSQL(step.sql)
            }
            return (AppLanguage.english ? "\(result.statements) statements, \(result.changes) rows affected." : "执行 \(result.statements) 条语句，报告变更 \(result.changes) 行。")
        case .importCSV:
            let url = URL(fileURLWithPath: step.file).resolvingSymlinksInPath()
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw DatabaseError(message: ui("CSV 导入路径必须指向普通文件。"))
            }
            let rows = try CSVInput(url: url, maxBytes: 64 * 1024 * 1024)
            let count: Int
            switch self {
            case .sqlite(let database): count = try database.importRows(rows, into: step.table)
            case .postgres(let database): count = try database.importRows(rows, into: DatabaseObject(schema: step.schema, name: step.table, isView: false))
            case .mysql(let database): count = try database.importRows(rows, into: DatabaseObject(schema: step.schema, name: step.table, isView: false))
            }
            return (AppLanguage.english ? "Imported \(count) rows." : "导入 \(count) 行。")
        case .exportCSV:
            let result: QueryResult
            switch self {
            case .sqlite(let database): result = try database.batchExport(step.sql)
            case .postgres(let database): result = try database.batchExport(step.sql)
            case .mysql(let database): result = try database.batchExport(step.sql)
            }
            guard !result.truncated, !result.columns.isEmpty else { throw DatabaseError(message: ui("导出查询无列，或超过 100,000 行；未写入 CSV。")) }
            let data = Data(CSV.encode(result).utf8)
            try Self.writeCSV(data, to: URL(fileURLWithPath: step.file), replace: step.replaceFile)
            return (AppLanguage.english ? "Exported \(result.rows.count) rows." : "导出 \(result.rows.count) 行。")
        }
    }

    private static func writeCSV(_ data: Data, to url: URL, replace: Bool) throws {
        if replace {
            try data.write(to: url, options: .atomic)
        } else {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".workbench-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: .withoutOverwriting)
            guard link(temporary.path, url.path) == 0 else {
                if errno == EEXIST { throw DatabaseError(message: ui("导出文件已存在。未覆盖原文件。")) }
                throw DatabaseError(message: (AppLanguage.english ? "Cannot publish export: \(String(cString: strerror(errno)))" : "无法发布导出文件：\(String(cString: strerror(errno)))"))
            }
        }
    }
}

enum BatchRunner {
    static func run(_ id: UUID, on destination: BatchDestination, store: BatchStore, connect: () throws -> BatchConnection) throws -> BatchRun {
        try execute(store.start(id, destination: destination), store: store) { _ in try connect() }
    }

    static func execute(_ claim: BatchStore.Claim, store: BatchStore, connect: (BatchJob) throws -> BatchConnection) throws -> BatchRun {
        let (job, started, lease) = claim
        return try withExtendedLifetime(lease) {
            var run = started
            let database: BatchConnection
            do { try job.validate(); database = try connect(job) }
            catch {
                end(&run, message: (AppLanguage.english ? "Connection failed: \(error.localizedDescription)" : "连接失败：\(error.localizedDescription)"), status: .failed)
                try store.record(run)
                return run
            }
            var failed = false
            for offset in job.steps.indices {
                run.steps[offset].status = .running
                run.steps[offset].started = Date()
                try store.record(run)
                do {
                    run.steps[offset].message = try database.execute(job.steps[offset])
                    run.steps[offset].status = .succeeded
                } catch {
                    failed = true
                    run.steps[offset].message = String(error.localizedDescription.prefix(4096))
                    run.steps[offset].status = .failed
                }
                run.steps[offset].ended = Date()
                try store.record(run)
                if failed && job.stopOnError { break }
            }
            end(&run, message: failed ? ui("至少一个步骤失败。先前成功步骤和已写出的文件会保留。") : ui("所有步骤已完成。"),
                status: failed ? .failed : .succeeded)
            try store.record(run)
            return run
        }
    }

    fileprivate static func end(_ run: inout BatchRun, message: String, status: BatchStatus, now: Date = Date()) {
        run.status = status
        run.ended = now
        run.message = message
        for index in run.steps.indices where run.steps[index].status == .queued {
            run.steps[index].status = .skipped
            run.steps[index].ended = run.ended
            run.steps[index].message = ui("未执行。")
        }
    }
}
