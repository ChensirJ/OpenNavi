import Darwin
import Foundation
import Security

struct BatchOccurrence: Codable, Equatable {
    let scheduleID: UUID
    let first: Date
    let last: Date
    let count: Int
}

struct BatchSchedule: Identifiable, Codable, Equatable {
    static let grace: TimeInterval = 90

    let id: UUID
    let jobID: UUID
    var enabled = true
    var firstFire: Date
    // Zero denotes a one-time run. Repeated schedules use elapsed minutes.
    var repeatMinutes = 0
    var nextFire: Date?
    var lastProcessed: Date?

    var interval: TimeInterval { TimeInterval(repeatMinutes) * 60 }

    func validate() throws {
        guard (0...43_200).contains(repeatMinutes), (0...32_503_680_000).contains(firstFire.timeIntervalSince1970),
              nextFire.map({ (0...32_503_680_000).contains($0.timeIntervalSince1970) }) != false else {
            throw DatabaseError(message: ui("开始时间或重复间隔不合法（最多 30 天）。"))
        }
    }

    mutating func reconfigure(from edit: BatchSchedule, previous: BatchSchedule?, now: Date) {
        let start = Date(timeIntervalSince1970: floor(edit.firstFire.timeIntervalSince1970))
        let sameTiming = start == previous?.firstFire && edit.repeatMinutes == previous?.repeatMinutes
        firstFire = start
        repeatMinutes = edit.repeatMinutes
        enabled = edit.enabled
        if sameTiming {
            if enabled, previous?.enabled == false, let next = nextFire, next < now {
                nextFire = interval > 0 ? atOrAfter(now) : nil
            }
            return
        }
        // Editing a rule does not replay occurrences already consumed by this schedule.
        if let lastProcessed, start <= lastProcessed {
            nextFire = interval > 0 ? atOrAfter(lastProcessed.addingTimeInterval(1)) : nil
        } else {
            nextFire = start
        }
    }

    private func atOrAfter(_ date: Date) -> Date {
        firstFire.addingTimeInterval(max(0, ceil(date.timeIntervalSince(firstFire) / interval)) * interval)
    }

    func occurrences(from first: Date, through now: Date) -> BatchOccurrence {
        let additional = interval > 0 ? Int(floor(max(0, now.timeIntervalSince(first)) / interval)) : 0
        return BatchOccurrence(scheduleID: id, first: first, last: first.addingTimeInterval(Double(additional) * interval), count: additional + 1)
    }

    func following(_ date: Date) -> Date? { interval > 0 ? date.addingTimeInterval(interval) : nil }

    // Decode the persisted identity; a second process must see the same schedule ID.
    private enum CodingKeys: String, CodingKey { case id, jobID, enabled, firstFire, repeatMinutes, nextFire, lastProcessed }

    init(jobID: UUID, firstFire: Date, repeatMinutes: Int = 0) {
        id = UUID()
        self.jobID = jobID
        self.firstFire = firstFire
        self.repeatMinutes = repeatMinutes
    }
}

struct SchedulerKeychain {
    static let service = "local.databaseworkbench.scheduled-postgresql"
    private let keychain: SecKeychain?

    init(customURL: URL? = nil) throws {
        if let customURL {
            var opened: SecKeychain?
            let status = SecKeychainOpen(customURL.path, &opened)
            guard status == errSecSuccess, let opened else { throw Self.failure(status) }
            keychain = opened
        } else { keychain = nil }
    }

    static func account(for job: BatchJob) -> String {
        // Include the full endpoint; changing a job's destination never reuses a previous password.
        let address = job.destination.address.map { "\($0.utf8.count):\($0)" }.joined()
        return "\(job.id.uuidString):\(address)"
    }

    private func query(for job: BatchJob) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.service,
                                    kSecAttrAccount as String: Self.account(for: job)]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        return query
    }

    func save(_ password: String, for job: BatchJob) throws {
        guard !password.isEmpty else { throw DatabaseError(message: ui("请先用密码连接 PostgreSQL，再授权后台执行。")) }
        let value = Data(password.utf8)
        let query = query(for: job)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes.removeValue(forKey: kSecMatchSearchList as String)
            if let keychain { attributes[kSecUseKeychain as String] = keychain }
            attributes[kSecValueData as String] = value
            attributes[kSecAttrLabel as String] = (AppLanguage.english ? "OpenNavi · \(job.name)" : "数据库工作台 · \(job.name)")
            let creation = SecItemAdd(attributes as CFDictionary, nil)
            guard creation == errSecSuccess else { throw Self.failure(creation) }
        } else if status != errSecSuccess { throw Self.failure(status) }
    }

    func remove(for job: BatchJob) throws {
        let status = SecItemDelete(query(for: job) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure(status) }
    }

    func password(for job: BatchJob) throws -> String {
        var query = query(for: job)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { throw Self.failure(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw DatabaseError(message: ui("钥匙串中的后台凭据格式无效，请重新授权。"))
        }
        return password
    }

    private static func failure(_ status: OSStatus) -> DatabaseError {
        switch status {
        case errSecItemNotFound: return DatabaseError(message: ui("后台凭据不可用：钥匙串中没有此作业的密码，请在计划页授权。"))
        case errSecInteractionNotAllowed, errSecAuthFailed:
            return DatabaseError(message: (AppLanguage.english ? "Keychain locked or access denied (\(status))." : "后台凭据不可用：钥匙串已锁定或此程序没有读取权限（\(status)）。"))
        default: return DatabaseError(message: (AppLanguage.english ? "Keychain error \(status)." : "后台凭据不可用：钥匙串返回错误 \(status)。"))
        }
    }
}

enum ScheduledBatchWorker {
    static func tick(store: BatchStore, keychain: SchedulerKeychain) throws {
        guard let lease = try store.schedulerLease() else { return }
        try withExtendedLifetime(lease) {
            var handled: Set<UUID> = []
            while let claim = try store.claimScheduled(now: Date(), excluding: handled) {
                handled.insert(claim.job.id)
                _ = try BatchRunner.execute(claim, store: store) { job in
                    switch job.destination.engine {
                case .sqlite:
                    guard job.destination.address.count == 1, let path = job.destination.address.first, path.hasPrefix("/") else {
                        throw DatabaseError(message: ui("SQLite 作业绑定地址无效。"))
                    }
                    return .sqlite(try Database(url: URL(fileURLWithPath: path)))
                case .postgres:
                    let address = job.destination.address
                    guard address.count == 5 else { throw DatabaseError(message: ui("PostgreSQL 作业绑定地址无效。")) }
                    let password = try keychain.password(for: job)
                    let settings = PostgresSettings(host: address[0], port: address[1], database: address[2], user: address[3],
                                                    password: password, sslMode: address[4])
                    return .postgres(try Postgres(settings: settings))
                    }
                }
            }
        }
    }
}

struct BatchLaunchAgent {
    static let label = "local.databaseworkbench.scheduler"
    static let interval = 30

    let label: String
    let executable: URL
    let storeDirectory: URL
    let configuration: URL
    var keychain: URL? = nil

    static func current() throws -> BatchLaunchAgent {
        guard let executable = Bundle.main.executableURL else { throw DatabaseError(message: ui("无法定位后台程序。")) }
        let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return BatchLaunchAgent(label: label, executable: executable, storeDirectory: BatchStore.shared.directory,
                                configuration: agents.appendingPathComponent("\(label).plist"))
    }

    private var domain: String { "gui/\(getuid())" }
    private var service: String { "\(domain)/\(label)" }

    func isLoaded() -> Bool { (try? launchctl(["print", service]).0) == 0 }

    func install() throws {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: executable.path) else { throw DatabaseError(message: ui("后台程序不可执行。")) }
        let config = try plist()
        let onDisk = try? Data(contentsOf: configuration)
        let loaded = isLoaded()
        if loaded, onDisk == config { return }
        try files.createDirectory(at: storeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: configuration.deletingLastPathComponent(), withIntermediateDirectories: true)
        if loaded { try stop() }
        try config.write(to: configuration, options: .atomic)
        let (status, output) = try launchctl(["bootstrap", domain, configuration.path])
        guard status == 0 else { throw DatabaseError(message: (AppLanguage.english ? "Cannot start scheduler: \(output)" : "无法启动后台调度：\(output)")) }
    }

    func stop() throws {
        if !isLoaded() { return }
        guard let lease = try BatchStore(directory: storeDirectory).schedulerLease() else {
            throw DatabaseError(message: ui("后台作业正在运行，请等它结束再停止调度。"))
        }
        try withExtendedLifetime(lease) {
            let (status, output) = try launchctl(["bootout", service])
            guard status == 0 else { throw DatabaseError(message: (AppLanguage.english ? "Cannot stop scheduler: \(output)" : "无法停止后台调度：\(output)")) }
        }
    }

    func plist() throws -> Data {
        var arguments = [executable.path, "--batch-scheduler", storeDirectory.path]
        if let keychain { arguments.append(keychain.path) }
        let environment: [String: Any] = [
            "Label": label, "ProgramArguments": arguments, "RunAtLoad": true, "StartInterval": Self.interval,
            "ProcessType": "Background", "StandardErrorPath": storeDirectory.appendingPathComponent("scheduler.log").path
        ]
        return try PropertyListSerialization.data(fromPropertyList: environment, format: .xml, options: 0)
    }

    private func launchctl(_ arguments: [String]) throws -> (Int32, String) {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.standardOutput = arguments.first == "print" ? FileHandle.nullDevice : pipe
        task.standardError = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
