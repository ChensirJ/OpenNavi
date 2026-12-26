#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${WORKBENCH_TEST_PGPORT:?Set the port of an isolated, loopback PostgreSQL test instance}"
: "${WORKBENCH_TEST_PGPASSWORD:?Set the isolated PostgreSQL test password}"
LIBPQ_PREFIX=${LIBPQ_PREFIX:-$(brew --prefix libpq)}
temp=$(mktemp -d "${TMPDIR:-/private/tmp}/workbench-schedule.XXXXXX")
label="local.opennavi.scheduler.verify.$(basename "$temp")"
domain="gui/$(id -u)"
keychain="$temp/verify.keychain-db"
store="$temp/store"
app="$temp/OpenNavi.app"
binary="$app/Contents/MacOS/OpenNavi"
config="$temp/$label.plist"
cleanup() {
    launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
    if [ -x "$temp/fixture" ]; then "$temp/fixture" cleanup "$store" 2>/dev/null || true; fi
    if [ -f "$keychain" ]; then security delete-keychain "$keychain" >/dev/null 2>&1 || true; fi
    find "$temp" -depth -delete
}
trap cleanup EXIT

ditto "${WORKBENCH_VERIFY_APP:-.build/OpenNavi.app}" "$app"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $label" "$app/Contents/Info.plist"
codesign --force --sign - "$app" 2>/dev/null
cat > "$temp/main.swift" <<'SWIFT'
import AppKit
import Foundation

let args = CommandLine.arguments
let mode = args[1]
let directory = URL(fileURLWithPath: args[2], isDirectory: true)
let store = BatchStore(directory: directory)
let environment = ProcessInfo.processInfo.environment
let settings = PostgresSettings(host: "127.0.0.1", port: environment["WORKBENCH_TEST_PGPORT"]!, database: "postgres", user: "postgres",
                                password: environment["WORKBENCH_TEST_PGPASSWORD"]!, sslMode: "disable")
let sqliteURL = directory.appendingPathComponent("scheduled.sqlite")
let schemaURL = directory.appendingPathComponent("test-schema.txt")

func schema() throws -> String { try String(contentsOf: schemaURL, encoding: .utf8) }

if mode == "seed" {
    let sqliteDestination = BatchDestination(sqlite: sqliteURL)
    let pgDestination = BatchDestination(postgres: settings)
    let schemaName = "wb_schedule_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try schemaName.write(to: schemaURL, atomically: true, encoding: .utf8)
    let sqlite = try Database(url: sqliteURL, create: true)
    let postgres = try Postgres(settings: settings)
    _ = try sqlite.run("CREATE TABLE audit (label text NOT NULL)")
    _ = try postgres.run("CREATE SCHEMA \(schemaName); CREATE TABLE \(schemaName).audit (label text NOT NULL)")
    let definitions: [(BatchJob, Int, TimeInterval)] = [
        (BatchJob(name: "SQLite periodic", destination: sqliteDestination,
                  steps: [BatchStep(sql: "INSERT INTO audit VALUES ('sqlite-once')")]), 60, -7_200),
        (BatchJob(name: "SQLite missed", destination: sqliteDestination,
                  steps: [BatchStep(sql: "INSERT INTO audit VALUES ('must-not-run')")]), 0, -600),
        (BatchJob(name: "PostgreSQL authorized", destination: pgDestination,
                  steps: [BatchStep(sql: "INSERT INTO \(schemaName).audit VALUES ('pg-once')")]), 0, 0),
        (BatchJob(name: "PostgreSQL missing credential", destination: pgDestination,
                  steps: [BatchStep(sql: "INSERT INTO \(schemaName).audit VALUES ('must-not-run')")]), 0, 0)
    ]
    // Start after bootstrap: the first RunAtLoad pass must not yet run the current occurrence.
    let due = Date().addingTimeInterval(12)
    for (job, recurrence, offset) in definitions {
        try store.save(job)
        try store.saveSchedule(BatchSchedule(jobID: job.id, firstFire: due.addingTimeInterval(offset), repeatMinutes: recurrence))
    }
    print(SchedulerKeychain.account(for: definitions[2].0))
} else if mode == "install" {
    let agent = BatchLaunchAgent(label: args[3], executable: URL(fileURLWithPath: args[4]), storeDirectory: directory,
                                 configuration: URL(fileURLWithPath: args[5]), keychain: URL(fileURLWithPath: args[6]))
    try agent.install()
    precondition(agent.isLoaded())
    print("PASS real launchd LaunchAgent bootstrapped: \(agent.label)")
} else if mode == "ready" {
    let document = try store.inventory()
    let finished = document.runs.filter { $0.status != .running }
    let dueNames = ["SQLite periodic", "PostgreSQL authorized", "PostgreSQL missing credential"]
    exit(dueNames.allSatisfy { name in finished.contains { $0.jobName == name && $0.status != .skipped } } ? 0 : 1)
} else if mode == "rearm" {
    let document = try store.inventory()
    let job = document.jobs.first { $0.name == "PostgreSQL authorized" }!
    let rule = document.schedules.first { $0.jobID == job.id }!
    let next = Date()
    precondition(next.timeIntervalSince(rule.lastProcessed!) >= 1)
    try store.saveSchedule(BatchSchedule(jobID: job.id, firstFire: next, repeatMinutes: 0))
} else if mode == "keychain-api" {
    let keychain = try SchedulerKeychain(customURL: URL(fileURLWithPath: args[3]))
    let job = BatchJob(name: "Isolated credential check", destination: BatchDestination(postgres: settings))
    try keychain.save(settings.password, for: job)
    let first = try keychain.password(for: job)
    precondition(first == settings.password)
    try keychain.save("replacement", for: job)
    let replacement = try keychain.password(for: job)
    precondition(replacement == "replacement")
    try keychain.remove(for: job)
    do {
        _ = try keychain.password(for: job)
        fatalError("Revoked credential must not be returned")
    } catch let error as DatabaseError { precondition(error.message.contains("后台凭据不可用")) }
    print("PASS app Keychain API: authorize, replace and revoke without putting credentials in job storage")
} else if mode == "verify" {
    let document = try store.inventory()
    let sqlite = try Database(url: sqliteURL, readOnly: true)
    let postgres = try Postgres(settings: settings)
    let sqliteRows = try sqlite.run("SELECT label FROM audit")
    let postgresRows = try postgres.run("SELECT label FROM \(schema()).audit")
    let description = document.runs.map { "\($0.jobName): \($0.status.title) \($0.message)" }.joined(separator: "\n")
    precondition(sqliteRows.rows == [["sqlite-once"]], description)
    precondition(postgresRows.rows == [["pg-once"]], description)
    precondition(document.runs.filter { $0.jobName == "SQLite periodic" && $0.status == .succeeded }.count == 1, description)
    precondition(document.runs.filter { $0.jobName == "PostgreSQL authorized" && $0.status == .succeeded }.count == 1, description)
    let missing = document.runs.filter { $0.jobName == "PostgreSQL missing credential" }
    precondition(missing.count == 1 && missing[0].status == .failed && missing[0].message.contains("后台凭据不可用"), description)
    precondition(missing[0].steps.map(\.status) == [.skipped], description)
    let locked = document.runs.filter { $0.jobName == "PostgreSQL authorized" && $0.status == .failed }
    precondition(locked.count == 1 && locked[0].message.contains("已锁定或此程序没有读取权限"), description)
    precondition(locked[0].steps.map(\.status) == [.skipped], description)
    let missed = document.runs.filter { $0.jobName == "SQLite missed" }
    precondition(missed.count == 1 && missed[0].status == .skipped && missed[0].message.contains("错过计划"), description)
    let catchUp = document.runs.filter { $0.jobName == "SQLite periodic" && $0.status == .skipped }
    precondition(catchUp.compactMap { $0.scheduled?.count }.reduce(0, +) == 2, description)
    precondition(document.runs.allSatisfy { run in document.schedules.contains { $0.id == run.scheduled?.scheduleID } })
    precondition(NSRunningApplication.runningApplications(withBundleIdentifier: args[3]).isEmpty, "Test app GUI must never have been launched")
    let persisted = try String(contentsOf: directory.appendingPathComponent("jobs.json"), encoding: .utf8)
    precondition(!persisted.contains(settings.password), "Password disclosed in job storage")
    print("PASS SQLite and PostgreSQL 16: scheduled writes with test app GUI closed")
    print("PASS repeated worker invocations: each due occurrence executed at most once")
    print("PASS missed one-shot and two old recurring occurrences: skipped and recorded")
    print("PASS PostgreSQL missing credential and locked Keychain: failed history, skipped steps and no extra write")
    print(description)
} else if mode == "cleanup", FileManager.default.fileExists(atPath: schemaURL.path) {
    let postgres = try Postgres(settings: settings)
    let name = try schema()
    _ = try postgres.run("DROP SCHEMA \(Database.identifier(name)) CASCADE")
}
SWIFT
MYSQL_PREFIX=${MYSQL_PREFIX:-$(brew --prefix mysql-client)}
swiftc -D WORKBENCH_DATABASE_TEST -I Sources/CLibPQ -I Sources/CLibMySQL \
    -Xcc "-I$LIBPQ_PREFIX/include" -Xcc "-I$MYSQL_PREFIX/include/mysql" \
    -L "$LIBPQ_PREFIX/lib" -L "$MYSQL_PREFIX/lib" \
    -Xlinker -rpath -Xlinker "$LIBPQ_PREFIX/lib" -Xlinker -rpath -Xlinker "$MYSQL_PREFIX/lib" \
    -lsqlite3 -lmysqlclient Sources/OpenNavi/*.swift "$temp/main.swift" -o "$temp/fixture"

security create-keychain -p "workbench-isolated-test" "$keychain"
security unlock-keychain -p "workbench-isolated-test" "$keychain"
"$temp/fixture" keychain-api "$store" "$keychain"
account=$("$temp/fixture" seed "$store")
security add-generic-password -a "$account" -s local.databaseworkbench.scheduled-postgresql \
    -w "$WORKBENCH_TEST_PGPASSWORD" -T "$binary" "$keychain"
if pgrep -f "$binary" >/dev/null; then printf '%s\n' 'Unexpected test app process before launchd bootstrap'; exit 1; fi
"$temp/fixture" install "$store" "$label" "$binary" "$config" "$keychain"
attempt=0
until "$temp/fixture" ready "$store"; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 45 ]; then
        launchctl print "$domain/$label"
        if [ -f "$store/scheduler.log" ]; then cat "$store/scheduler.log"; fi
        exit 1
    fi
    sleep 1
done
# Re-run with the same persisted schedule after the real timer has fired.
"$binary" --batch-scheduler "$store" "$keychain" &
duplicate=$!
"$binary" --batch-scheduler "$store" "$keychain"
wait "$duplicate"
security lock-keychain "$keychain"
"$temp/fixture" rearm "$store"
"$binary" --batch-scheduler "$store" "$keychain"
"$temp/fixture" verify "$store" "$label"
