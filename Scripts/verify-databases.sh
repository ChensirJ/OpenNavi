#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
LIBPQ_PREFIX=${LIBPQ_PREFIX:-$(brew --prefix libpq)}
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import AppKit
import SwiftUI

struct LiveResultsSnapshot: View {
    @ObservedObject var model: WorkbenchState
    var body: some View { WorkbenchView(model: model).resultsSnapshot }
}

struct LiveSQLEditorSnapshot: View {
    @ObservedObject var model: WorkbenchState
    var body: some View { WorkbenchView(model: model).editorPane }
}

@MainActor func capture<V: View>(_ view: V, width: CGFloat, height: CGFloat, directory: URL, name: String) throws {
    _ = NSApplication.shared
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    if ProcessInfo.processInfo.environment["OPENNAVI_STYLE_CHECK"] == "1" {
        window.appearance = NSAppearance(named: name.contains("dark") ? .darkAqua : .aqua)
    }
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: view.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor)))
    window.contentView = host
    host.frame = bounds
    host.layoutSubtreeIfNeeded()
    if ProcessInfo.processInfo.environment["OPENNAVI_SECOND_CHECK"] != nil {
        RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        host.layoutSubtreeIfNeeded()
    }
    host.displayIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else {
        throw DatabaseError(message: "Cannot render \(name)")
    }
    host.cacheDisplay(in: bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw DatabaseError(message: "Cannot encode \(name)")
    }
    try png.write(to: directory.appendingPathComponent(name))
    print("SNAPSHOT \(name) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
}

@MainActor func click<V: View>(_ id: String, in view: V, width: CGFloat, height: CGFloat) throws {
    _ = NSApplication.shared
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: view.frame(width: width, height: height))
    window.contentView = host
    host.frame = bounds
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    func find(_ view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.identifier?.rawValue == id { return button }
        return view.subviews.lazy.compactMap(find).first
    }
    guard let button = find(host), button.isEnabled else {
        throw DatabaseError(message: "Missing or disabled control: \(id)")
    }
    button.performClick(nil)
    print("CLICK \(id)")
}

@MainActor func waitForUI(_ description: String, _ condition: () -> Bool) async throws {
    for _ in 0..<100 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw DatabaseError(message: "Timed out waiting for \(description)")
}

@MainActor func keyboardHost<V: View, T>(_ view: V, width: CGFloat, height: CGFloat,
                                         action: (NSWindow, NSView) async throws -> T) async throws -> T {
    _ = NSApplication.shared
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: view.frame(width: width, height: height))
    window.contentView = host
    host.frame = bounds
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    return try await action(window, host)
}

@MainActor func keyEvent(_ characters: String, code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
        throw DatabaseError(message: "Cannot create keyboard event")
    }
    return event
}

@MainActor func descendant<T: NSView>(in view: NSView, matching: (T) -> Bool) -> T? {
    if let match = view as? T, matching(match) { return match }
    for child in view.subviews {
        if let match: T = descendant(in: child, matching: matching) { return match }
    }
    return nil
}

func checkBatch(_ engine: String, directory: URL, destination: BatchDestination, schema: String,
                admin: (String) throws -> QueryResult, connect: () throws -> BatchConnection) throws {
    let store = BatchStore(directory: directory.appendingPathComponent("jobs"))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let source = directory.appendingPathComponent("input.csv")
    let output = directory.appendingPathComponent("output.csv")
    let unsafeOutput = directory.appendingPathComponent("rejected.csv")
    let rows = (1...1500).map { "\($0),row-\($0)" }.joined(separator: "\n")
    try ("id,title\n" + rows + "\n").write(to: source, atomically: true, encoding: .utf8)
    let table = DatabaseObject(schema: schema, name: "batch_items", isView: false).qualifiedName
    let setup = BatchStep(kind: .sql, sql: "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, title TEXT NOT NULL)")
    let importStep = BatchStep(kind: .importCSV, file: source.path, schema: schema, table: "batch_items")
    let update = BatchStep(kind: .sql, sql: "UPDATE \(table) SET title='updated' WHERE id=1500")
    let export = BatchStep(kind: .exportCSV, sql: "SELECT * FROM \(table) ORDER BY id", file: output.path)
    let success = BatchJob(name: "Ordered \(engine)", destination: destination, steps: [setup, importStep, update, export])
    try store.save(success)
    let wrongDestination = BatchDestination(sqlite: directory.appendingPathComponent("wrong.sqlite"))
    do {
        _ = try BatchRunner.run(success.id, on: wrongDestination, store: store, connect: { fatalError("Wrong target must not be opened") })
        fatalError("Expected refusal on a mismatched connection")
    } catch let error as DatabaseError { precondition(error.message.contains("绑定")) }
    let completed = try BatchRunner.run(success.id, on: destination, store: store, connect: connect)
    precondition(completed.status == .succeeded, "\(completed.steps.map(\.message))")
    let exported = try CSV.decode(String(contentsOf: output, encoding: .utf8))
    precondition(exported.count == 1501 && exported[0] == ["id", "title"] && exported.last == ["1500", "updated"])
    precondition(completed.steps.map(\.title) == success.steps.map(\.title) && completed.steps.allSatisfy { $0.status == .succeeded && $0.started != nil && $0.ended != nil })

    let badSQL = BatchStep(kind: .sql, sql: "BEGIN; UPDATE \(table) SET title='rollback' WHERE id=1; SELECT * FROM no_such_batch_table;")
    let final = BatchStep(kind: .sql, sql: "UPDATE \(table) SET title='continued' WHERE id=2")
    let failFast = BatchJob(name: "Stop", destination: destination, steps: [badSQL, final])
    try store.save(failFast)
    let stopped = try BatchRunner.run(failFast.id, on: destination, store: store, connect: connect)
    precondition(stopped.status == .failed && stopped.steps.map(\.status) == [.failed, .skipped])
    let afterStop = try admin("SELECT title FROM \(table) WHERE id IN (1,2) ORDER BY id")
    precondition(afterStop.rows == [["row-1"], ["row-2"]])
    let unsafeExport = BatchStep(kind: .exportCSV, sql: "UPDATE \(table) SET title='forbidden' RETURNING id", file: unsafeOutput.path)
    let continueJob = BatchJob(name: "Continue", destination: destination, stopOnError: false, steps: [badSQL, unsafeExport, final, export])
    try store.save(continueJob)
    let continued = try BatchRunner.run(continueJob.id, on: destination, store: store, connect: connect)
    precondition(continued.status == .failed && continued.steps.map(\.status) == [.failed, .failed, .succeeded, .failed], "\(continued.steps.map(\.message))")
    let afterContinue = try admin("SELECT title FROM \(table) WHERE id IN (1,2) ORDER BY id")
    precondition(afterContinue.rows == [["row-1"], ["continued"]] && !FileManager.default.fileExists(atPath: unsafeOutput.path))
    let stillOriginal = try CSV.decode(String(contentsOf: output, encoding: .utf8))
    precondition(stillOriginal == exported)
    var replacement = export
    replacement.replaceFile = true
    let overwrite = BatchJob(name: "Replace CSV", destination: destination, steps: [replacement])
    try store.save(overwrite)
    let replaced = try BatchRunner.run(overwrite.id, on: destination, store: store, connect: connect)
    let newFile = try CSV.decode(String(contentsOf: output, encoding: .utf8))
    precondition(replaced.status == .succeeded && newFile[2] == ["2", "continued"])

    // Simulate losing the process lease after the running step was persisted.
    var active: (BatchJob, BatchRun, BatchStore.Lease)? = try store.start(failFast.id, destination: destination)
    var unfinished = active!.1
    unfinished.steps[0].status = .running
    unfinished.steps[0].started = Date()
    try store.record(unfinished)
    let live = try BatchStore(directory: directory.appendingPathComponent("jobs")).inventory()
    precondition(live.runs.first?.status == .running)
    do {
        _ = try store.start(failFast.id, destination: destination)
        fatalError("Concurrent run of the same job must be rejected")
    } catch let error as DatabaseError { precondition(error.message.contains("正在运行")) }
    active = nil
    let recovered = try BatchStore(directory: directory.appendingPathComponent("jobs")).inventory()
    precondition(recovered.runs.first?.status == .interrupted && recovered.runs.first?.steps.map(\.status) == [.interrupted, .skipped])
    precondition(recovered.jobs.count == 4 && recovered.runs.count == 5 && recovered.runs.contains { $0.id == completed.id && $0.status == .succeeded })
    try store.remove(success.id)
    let afterRemoval = try store.inventory()
    precondition(!afterRemoval.jobs.contains { $0.id == success.id } && afterRemoval.runs.contains { $0.jobID == success.id })
    let persisted = try String(contentsOf: directory.appendingPathComponent("jobs/jobs.json"), encoding: .utf8)
    if let password = environment["WORKBENCH_TEST_PGPASSWORD"], !password.isEmpty { precondition(!persisted.contains(password)) }
    print("PASS \(engine) batch jobs: saved SQL/import/export order; 1,500-row export; stop/continue; rollback of unfinished SQL; read-only export; atomic file protection; durable history and interrupted-run recovery")
}

func checkEditing(_ engine: String, table: DatabaseObject,
                  run: (String) throws -> QueryResult, outside: (String) throws -> QueryResult,
                  snapshot: () throws -> TableSnapshot,
                  save: ([Int: RowChange], TableSnapshot) throws -> Int) throws {
    let name = table.qualifiedName
    _ = try run("CREATE TABLE \(name) (tenant INTEGER, id INTEGER, title TEXT NOT NULL UNIQUE, memo TEXT, PRIMARY KEY (tenant, id)); INSERT INTO \(name) VALUES (1, 1, 'one', 'old'), (1, 2, 'two', NULL), (2, 1, 'three', 'last');")
    let first = try snapshot()
    precondition(first.columns.filter(\.primary).map(\.name) == ["tenant", "id"])
    var values = first.rows[0]
    values[2] = "changed ' safely"
    values[3] = nil
    let applied = try save([0: .update(values), 1: .delete], first)
    let updated = try run("SELECT tenant, id, title, memo FROM \(name) ORDER BY tenant, id")
    precondition(applied == 2 && updated.rows == [["1", "1", "changed ' safely", nil], ["2", "1", "three", "last"]])

    let beforeConflict = try snapshot()
    var replace = beforeConflict.rows[0]
    replace[2] = "must roll back"
    _ = try outside("UPDATE \(name) SET memo = 'other connection' WHERE tenant = 2 AND id = 1")
    do {
        _ = try save([0: .update(replace), 1: .delete], beforeConflict)
        fatalError("Expected optimistic conflict")
    } catch let error as DatabaseError {
        precondition(error.message.contains("发生冲突"), error.message)
    }
    let afterConflict = try run("SELECT title, memo FROM \(name) ORDER BY tenant, id")
    precondition(afterConflict.rows == [["changed ' safely", nil], ["three", "other connection"]])

    let beforeError = try snapshot()
    var duplicate = beforeError.rows[0]
    duplicate[2] = "reserved"
    var other = beforeError.rows[1]
    other[2] = "reserved"
    do {
        _ = try save([0: .update(duplicate), 1: .update(other)], beforeError)
        fatalError("Expected uniqueness error")
    } catch let error as DatabaseError {
        precondition(error.message.lowercased().contains("unique"), error.message)
    }
    let afterError = try run("SELECT title, memo FROM \(name) ORDER BY tenant, id")
    precondition(afterError.rows == afterConflict.rows)
    print("PASS \(engine) table edits: composite-key update/delete, NULL binding, two-session conflict detection, full rollback on conflict and UNIQUE failure")
}

func checkSynchronization(_ engine: String, source: DatabaseObject, target: DatabaseObject,
                          sourceSQL: (String) throws -> QueryResult, targetSQL: (String) throws -> QueryResult,
                          competingSQL: (String) throws -> QueryResult, sourceSnapshot: () throws -> SyncSnapshot,
                          targetSnapshot: () throws -> SyncSnapshot, apply: (SyncPlan, Set<Int>) throws -> Int) throws {
    let binaryType = engine == "SQLite" ? "BLOB" : "bytea"
    let binary = engine == "SQLite" ? "X'0001FF'" : "decode('0001ff','hex')"
    let a = source.qualifiedName
    let b = target.qualifiedName
    _ = try sourceSQL("""
        CREATE TABLE \(a) (tenant INTEGER, id INTEGER, name TEXT NOT NULL, memo TEXT, payload \(binaryType), PRIMARY KEY(tenant,id));
        INSERT INTO \(a) VALUES (1,1,'updated',NULL,\(binary)), (1,2,'added','',\(binary)), (1,4,'source four','new',NULL), (2,1,'leave insert',NULL,NULL);
        """)
    _ = try targetSQL("""
        CREATE TABLE \(b) (id INTEGER, tenant INTEGER, name TEXT NOT NULL CHECK(name <> 'blocked'), memo TEXT, payload \(binaryType), PRIMARY KEY(tenant,id));
        INSERT INTO \(b) VALUES (1,1,'old','',NULL), (3,1,'delete',NULL,NULL), (4,1,'leave update','old',NULL), (5,1,'leave delete',NULL,NULL);
        """)
    let first = try SyncPlan.compare(sourceSnapshot(), targetSnapshot())
    guard first.differences.filter({ $0.kind == .insert }).count == 2 else { fatalError("insert count") }
    guard first.differences.filter({ $0.kind == .update }).count == 2 else { fatalError("update count") }
    guard first.differences.filter({ $0.kind == .delete }).count == 2 else { fatalError("delete count") }
    func matches(_ row: SyncDifference, _ tenant: String, _ id: String) -> Bool { row.key.map(\.display) == [tenant, id] }
    let chosen = Set(first.differences.filter { matches($0, "1", "1") || matches($0, "1", "2") || matches($0, "1", "3") }.map(\.id))
    let count = try apply(first, chosen)
    guard count == 3 else { fatalError("chosen sync count: \(count)") }
    let targetRows = try targetSQL("SELECT tenant,id,name,memo FROM \(b) ORDER BY tenant,id")
    precondition(targetRows.rows == [["1","1","updated",nil], ["1","2","added",""], ["1","4","leave update","old"], ["1","5","leave delete",nil]])
    let second = try SyncPlan.compare(sourceSnapshot(), targetSnapshot())
    precondition(second.differences.count == 3 && !second.differences.contains(where: { matches($0, "1", "1") || matches($0, "1", "2") }))

    // Delete is scheduled first. The concurrent change causes a later UPDATE to fail and roll back that deletion.
    _ = try competingSQL("UPDATE \(b) SET memo = 'competing write' WHERE tenant=1 AND id=4")
    do {
        _ = try apply(second, Set(second.differences.map(\.id)))
        fatalError("Expected optimistic data conflict")
    } catch let error as DatabaseError {
        precondition(error.message.contains("已变化"), error.message)
    }
    let afterConflict = try targetSQL("SELECT tenant,id,name,memo FROM \(b) ORDER BY tenant,id")
    precondition(afterConflict.rows == [["1","1","updated",nil], ["1","2","added",""], ["1","4","leave update","competing write"], ["1","5","leave delete",nil]])

    let third = try SyncPlan.compare(sourceSnapshot(), targetSnapshot())
    _ = try competingSQL("INSERT INTO \(b) (tenant,id,name) VALUES (2,1,'competing insert')")
    do {
        _ = try apply(third, Set(third.differences.map(\.id)))
        fatalError("Expected concurrently inserted key conflict")
    } catch let error as DatabaseError {
        precondition(error.message.contains("已变化"), error.message)
    }
    let afterInsert = try targetSQL("SELECT tenant,id,name,memo FROM \(b) ORDER BY tenant,id")
    precondition(afterInsert.rows == afterConflict.rows + [["2","1","competing insert",nil]])
    let sourceRows = try sourceSQL("SELECT name FROM \(a) ORDER BY tenant,id")
    precondition(sourceRows.rows == [["updated"], ["added"], ["source four"], ["leave insert"]])
    _ = try sourceSQL("UPDATE \(a) SET name='blocked' WHERE tenant=1 AND id=4")
    let fourth = try SyncPlan.compare(sourceSnapshot(), targetSnapshot())
    let violatesCheck = Set(fourth.differences.filter { matches($0, "1", "4") || matches($0, "1", "5") }.map(\.id))
    do {
        _ = try apply(fourth, violatesCheck)
        fatalError("Expected target CHECK violation")
    } catch let error as DatabaseError {
        precondition(error.message.lowercased().contains("check"), error.message)
    }
    let afterConstraint = try targetSQL("SELECT tenant,id,name,memo FROM \(b) ORDER BY tenant,id")
    precondition(afterConstraint.rows == afterInsert.rows)
    print("PASS \(engine) data sync: two databases, composite keys and reordered columns; selected add/update/delete only; NULL/empty/BLOB; full rollback on concurrent update, concurrent insert and CHECK failure")
}

@MainActor func checkChart(_ sqlite: Database, directory: URL) async throws {
    _ = try sqlite.run("CREATE TABLE ui_products(id INTEGER PRIMARY KEY, name TEXT, price REAL, note TEXT); INSERT INTO ui_products VALUES (1,'机械键盘',399,NULL),(2,'蓝牙耳机',299,'现货')")
    defer { _ = try? sqlite.run("DROP TABLE ui_products") }
    _ = try sqlite.run("""
        CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT, region TEXT);
        CREATE TABLE orders(id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), month TEXT, sales INTEGER);
        CREATE TABLE line_items(id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), product_id INTEGER REFERENCES ui_products(id), quantity INTEGER);
        INSERT INTO orders(month,sales) VALUES ('01',9450),('02',12500),('03',11200),('04',15600),('05',13900),('06',18500);
        INSERT INTO ui_products VALUES (3,'USB-C Hub',69,'USB 3.2'),(4,'Monitor',329,'27 inch'),(5,'Mouse',59,NULL),(6,'Webcam',89,'1080p');
        """)
    defer { _ = try? sqlite.run("DROP TABLE line_items; DROP TABLE orders; DROP TABLE customers") }
    if AppLanguage.english {
        _ = try sqlite.run("UPDATE ui_products SET name='Keyboard' WHERE id=1; UPDATE ui_products SET name='Headphones',note='In stock' WHERE id=2")
    }
    let objects = try sqlite.objects()
    let er = try sqlite.erModel(title: "store.sqlite")
    try capture(ERDiagramView(model: er, onSelectTable: { _ in }), width: 1080, height: 720, directory: directory, name: "er.png")
    var design = TableDesignerState.newTable(engine: .sqlite, defaultSchema: "main")
    design.tableName = "inventory"
    design.columns = [TableDesignColumn(name: "id", dataType: "INTEGER", primaryKey: true, autoIncrement: true),
                      TableDesignColumn(name: "sku", notNull: true, unique: true),
                      TableDesignColumn(name: "quantity", dataType: "INTEGER", notNull: true, defaultValue: "0"),
                      TableDesignColumn(name: "updated_at", defaultValue: "CURRENT_TIMESTAMP")]
    try capture(TableDesignerView(draft: design, execute: { _ in }), width: 960, height: 650, directory: directory, name: "designer.png")
    let sales = DashboardCard(title: AppLanguage.english ? "Monthly sales" : "月销售额", sql: "SELECT month, sales FROM orders ORDER BY month", kind: .area)
    let prices = DashboardCard(title: AppLanguage.english ? "Product prices" : "商品价格", sql: "SELECT name, price FROM ui_products", kind: .horizontal)
    let dashboard = Dashboard(name: AppLanguage.english ? "Store overview" : "商店概览", cards: [sales, prices])
    let board = DashboardState()
    board.dashboards = [dashboard]
    board.select(dashboard)
    for card in dashboard.cards { board.results[card.id] = try sqlite.run(card.sql) }
    try capture(DashboardView(objects: objects, mysql: false, model: board, run: { try sqlite.run($0) }), width: 980, height: 640, directory: directory, name: "dashboard.png")
    let state = TableEditorState(snapshot: try sqlite.editSnapshot(DatabaseObject(schema: "main", name: "ui_products", isView: false)))
    state.set(AppLanguage.english ? "Wireless keyboard" : "无线机械键盘", row: 0, column: 1)
    state.inserts = [["name": .text(AppLanguage.english ? "Desk lamp" : "新商品")]]
    try capture(TableEditorView(model: state, save: { _ in }), width: 940, height: 580, directory: directory, name: "editor.png")
    let demo = WorkbenchState(profileDefaults: UserDefaults(suiteName: UUID().uuidString)!)
    demo.sqliteOpen = true
    demo.updateConnectionLabel("store.sqlite")
    demo.objects = objects
    demo.sql = "SELECT id, name, price, note\nFROM ui_products\nORDER BY price DESC;"
    demo.result = try sqlite.run(demo.sql)
    demo.status = AppLanguage.english ? "Query completed" : "查询完成"
    try capture(WorkbenchView(model: demo), width: 1240, height: 720, directory: directory, name: "workspace.png")
    if ProcessInfo.processInfo.environment["OPENNAVI_STYLE_CHECK"] == "1" {
        let screen = WorkbenchView(model: demo)
        try capture(screen, width: 1050, height: 720, directory: directory, name: "style-grid.png")
        demo.result = try sqlite.run(sales.sql)
        demo.sql = sales.sql
        demo.resultMode = .chart
        try capture(screen, width: 1050, height: 720, directory: directory, name: "style-chart.png")
        try capture(screen, width: 1050, height: 720, directory: directory, name: "style-dark.png")
        demo.resultMode = .table
        demo.result = QueryResult()
        try capture(screen, width: 1050, height: 720, directory: directory, name: "style-empty.png")
        demo.connectionKind = .postgres
        demo.postgres.user = "demo"
        try capture(screen.connectionManager.workbenchTheme(), width: 680, height: 610, directory: directory, name: "connections.png")
    }
    let chart = WorkbenchState()
    let view = LiveResultsSnapshot(model: chart)
    chart.sqliteOpen = true
    chart.updateConnectionLabel("store.sqlite")
    chart.result = try sqlite.run(sales.sql)
    chart.status = demo.status
    chart.chartKind = .bar
    chart.resultMode = .chart
    try capture(view, width: 900, height: 470, directory: directory, name: "chart-results.png")
    chart.resultMode = .table
    chart.result = try sqlite.run("SELECT * FROM ui_products")
    for width in [712,1120] {
        try capture(view, width: CGFloat(width), height: 350, directory: directory, name: "grid-\(width).png")
    }
    let filters = Postgres.ColumnFilter(conditions: [
        .init(column: "price", comparison: .greater, value: "100"),
        .init(column: "note", comparison: .isNotNull)])
    try capture(ColumnFilterPanel(draft: .constant(filters), columns: chart.result.columns, busy: false, error: nil, cancel: {}, apply: {}),
                width: 620, height: 252, directory: directory, name: "filters.png")
    let historyURL = directory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: historyURL) }
    let history = QueryHistoryStore(url: historyURL)
    for query in [demo.sql, prices.sql, sales.sql] {
        let start = Date()
        let data = try sqlite.run(query)
        history.record(sql: query, connection: "store.sqlite", engine: "SQLite", durationMs: Int(Date().timeIntervalSince(start) * 1000),
                       rowCount: data.rows.count, succeeded: true, errorMessage: nil)
    }
    try capture(QueryHistoryView(store: history, onUseSQL: { _ in }), width: 820, height: 560, directory: directory, name: "history.png")
    let json = try sqlite.run("SELECT json_object('id',id,'name',name,'price',price,'tags',json_array('featured','hardware')) FROM ui_products WHERE id=1")
    let cell = CellInspectorPayload(column: "product", rowNumber: 1, value: json.rows[0][0])
    try capture(CellInspectorView(payload: cell), width: 620, height: 420, directory: directory, name: "json.png")
    if let port = ProcessInfo.processInfo.environment["OPENNAVI_SCREENSHOT_REDIS_PORT"] {
        let redis = RedisWorkbenchViewModel(settings: RedisSettings(port: port))
        redis.connect()
        guard redis.connected, redis.keys.contains("product:42") else { throw DatabaseError(message: "Missing Redis screenshot fixture") }
        redis.loadKey("product:42")
        redis.cliInput = "ZRANGE popular 0 2 WITHSCORES"
        redis.runCLI()
        try capture(RedisWorkbenchView(snapshot: redis), width: 1020, height: 680, directory: directory, name: "redis.png")
    }
    if ProcessInfo.processInfo.environment["OPENNAVI_STYLE_CHECK"] == "1" {
        try await keyboardHost(view, width: 900, height: 420) { _, host in
            guard let toggle: NSButton = descendant(in: host, matching: { $0.identifier?.rawValue == "results.mode.1" }), toggle.isEnabled else {
                throw DatabaseError(message: "Missing chart segment")
            }
            toggle.performClick(nil)
            try await waitForUI("chart mode") { chart.resultMode == .chart }
            chart.resultMode = .table
        }
        print("PASS chart segment opens chart")
    }
    let chooser = DashboardCardEditor(card: sales, objects: objects, mysql: false, run: { try sqlite.run($0) }, save: { _ in }, remove: {})
    try capture(chooser, width: 590, height: 570, directory: directory, name: "chart-config.png")
    var command = "PING"
    var calls = 0
    let cli = RedisCommandField(text: Binding(get: { command }, set: { command = $0 })) {
        precondition(command == "PING"); calls += 1; command = ""
    }
    try await keyboardHost(cli, width: 450, height: 30) { window, host in
        guard let field: NSTextField = descendant(in: host, matching: { $0.isEditable }),
              window.makeFirstResponder(field), let input = field.currentEditor() as? NSTextView else {
            throw DatabaseError(message: "Redis CLI cannot focus")
        }
        input.keyDown(with: try keyEvent("\r", code: 36, in: window))
        precondition(calls == 1 && command.isEmpty)
        print("PASS Redis CLI Return submits PING once")
    }
    chart.chartKind = .line
    for (index, sql) in ["SELECT 'January' AS month, 9450 AS sales UNION ALL SELECT 'February',12500", "SELECT 1", ""].enumerated() {
        chart.result = sql.isEmpty ? QueryResult() : try sqlite.run(sql)
        let rows = chart.result.rows
        let filter = index == 0 ? "January" : ""
        chart.resultFilter = filter
        chart.resultMode = .chart
        try capture(view, width: 712, height: 420, directory: directory, name: "20-chart-\(index).png")
        try await keyboardHost(view, width: 712, height: 420) { _, host in
            guard let control: NSButton = descendant(in: host, matching: {
                $0.identifier?.rawValue == "results.mode.0" && $0.title == ui("表格")
            }), control.isEnabled else { throw DatabaseError(message: "Missing table segment") }
            control.performClick(nil)
            try await waitForUI("切换回表格") { chart.resultMode == .table }
        }
        precondition(chart.chartKind == .line && chart.result.rows == rows && chart.resultFilter == filter)
    }
    print("PASS chart segmented control: table restored with filter, single column and empty results")
}

let environment = ProcessInfo.processInfo.environment
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let support = url.deletingLastPathComponent().appendingPathComponent("BrandingSupport", isDirectory: true)
let legacyJobs = support.appendingPathComponent("DatabaseWorkbench/BatchJobs", isDirectory: true)
try FileManager.default.createDirectory(at: legacyJobs, withIntermediateDirectories: true)
precondition(OpenNaviStorage.location("BatchJobs", under: support).path == legacyJobs.path)
precondition(OpenNaviStorage.location("Dashboards.json", under: support).path.hasSuffix("/OpenNavi/Dashboards.json"))
print("PASS OpenNavi storage: existing jobs use their legacy path; new data uses the OpenNavi directory")
let sqlite = try Database(url: url, create: true)
if let directory = environment["OPENNAVI_CHART_CHECK"] {
    try await checkChart(sqlite, directory: URL(fileURLWithPath: directory))
    exit(0)
}
_ = try sqlite.run("CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT UNIQUE); INSERT INTO items VALUES (1, 'first');")
let csv = try CSV.decode("id,title\r\n2,\"two\r\nlines\"\r\n3,\"say \"\"hi\"\"\"\r\n")
let expected: [[String?]] = [["1", "first"], ["2", "two\r\nlines"], ["3", "say \"hi\""]]
let sqliteCount = try sqlite.importRows(csv, into: "items")
let sqliteResult = try sqlite.run("SELECT * FROM items ORDER BY id;")
precondition(sqliteCount == 2 && sqliteResult.rows == expected)
let roundtrip = try CSV.decode(CSV.encode(sqliteResult))
precondition(roundtrip.count == 4)
do {
    _ = try sqlite.importRows([["id", "title"], ["4", "new"], ["5", "first"]], into: "items")
    fatalError("Expected uniqueness error")
} catch {}
let backupURL = url.deletingLastPathComponent().appendingPathComponent("backup.sqlite")
try sqlite.backup(to: backupURL)
let backup = try Database(url: backupURL)
let restored = try backup.run("SELECT * FROM items ORDER BY id;")
precondition(restored.rows == expected)
print("PASS SQLite: multi-statement SQL, CSV quoting and round-trip, rollback, consistent backup")

if let mysqlPort = environment["WORKBENCH_TEST_MYSQLPORT"] {
    guard let testPassword = environment["WORKBENCH_TEST_MYSQLPASSWORD"], !testPassword.isEmpty else {
        fatalError("Set WORKBENCH_TEST_MYSQLPASSWORD for the disposable test database.")
    }
    let mysql = try MySQL(settings: MySQLSettings(host: "127.0.0.1", port: mysqlPort, database: "opennavi", user: "root",
                                                  password: testPassword))
    _ = try mysql.run("CREATE TABLE IF NOT EXISTS mysql_items (id BIGINT PRIMARY KEY, title VARCHAR(128), amount INT, INDEX title_lookup (title))")
    _ = try mysql.run("TRUNCATE TABLE mysql_items")
    _ = try mysql.run("INSERT INTO mysql_items VALUES (1, 'first', 10), (2, 'second', 20), (3, NULL, NULL)")
    let mysqlObjects = try mysql.objects()
    let mysqlTable = DatabaseObject(schema: "opennavi", name: "mysql_items", isView: false)
    precondition(mysqlObjects.contains(mysqlTable))
    let mysqlFirst = try mysql.tablePage(mysqlTable, size: 2, cursor: nil)
    print("MySQL page: \(mysqlFirst.result.rows), truncated=\(mysqlFirst.result.truncated)")
    precondition(mysqlFirst.paged && mysqlFirst.result.rows.count >= 1 && mysqlFirst.result.truncated)
    let mysqlSecond = try mysql.tablePage(mysqlTable, size: 2, cursor: nil, filter: "second")
    print("MySQL filtered: \(mysqlSecond.result.rows), previous=\(mysqlSecond.hasPrevious)")
    guard mysqlSecond.result.rows.count >= 1 else { fatalError("MySQL filter returned no rows") }
    let mysqlColumns = try mysql.editColumns(mysqlTable)
    guard mysqlColumns.count == 3 else { fatalError("MySQL metadata mismatch") }
    let mysqlRun = try mysql.run("SELECT title, amount FROM mysql_items ORDER BY id")
    guard mysqlRun.rows.count == 3 else { fatalError("MySQL NULL result mismatch") }
    let editSnapshot = try mysql.editSnapshot(mysqlTable)
    _ = try mysql.saveEdits([0: .update(["1", "edited", "11"])], snapshot: editSnapshot)
    let edited = try mysql.run("SELECT title FROM mysql_items WHERE id = 1").rows.first?.first
    precondition(edited == "edited")
    do {
        _ = try mysql.saveEdits([0: .update(["1", "conflict", "99"])], snapshot: editSnapshot)
        fatalError("MySQL conflict was not rejected")
    } catch { }
    let csvRows = try CSV.decode("id,title,amount\n4,csv-row,40\n")
    let imported = try mysql.importRows(csvRows, into: mysqlTable)
    precondition(imported == 1)
    let csvTitle = try mysql.run("SELECT title FROM mysql_items WHERE id = 4").rows.first?.first
    precondition(csvTitle == "csv-row")
    let syncTable = DatabaseObject(schema: "opennavi", name: "mysql_sync_items", isView: false)
    _ = try mysql.run("DROP TABLE IF EXISTS mysql_sync_items")
    _ = try mysql.run("CREATE TABLE mysql_sync_items (id BIGINT PRIMARY KEY, title VARCHAR(128), amount INT)")
    _ = try mysql.run("TRUNCATE TABLE mysql_sync_items")
    _ = try mysql.run("INSERT INTO mysql_sync_items VALUES (1, 'old', 1), (2, 'delete-me', 2)")
    let syncSource = DatabaseObject(schema: "opennavi", name: "sync_src_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), isView: false)
    let syncSourceName = MySQL.qualified(syncSource)
    _ = try mysql.run("CREATE TABLE \(syncSourceName) LIKE mysql_sync_items")
    defer { _ = try? mysql.run("DROP TABLE \(syncSourceName)") }
    _ = try mysql.run("INSERT INTO \(syncSourceName) VALUES (1,'sync-updated',111),(9,'sync-insert',90)")
    let source = try mysql.dataSnapshot(syncSource)
    precondition(source.columns.map(\.type) == ["bigint","varchar(128)","int"] && source.keyOffsets == [0])
    let target = try mysql.dataSnapshot(syncTable)
    print("MySQL sync target: \(target.rows.map { $0.map(\.display) })")
    let syncPlan = try SyncPlan.compare(source, target)
    let syncCount = try mysql.synchronize(syncPlan, selected: Set(syncPlan.differences.map(\.id)))
    precondition(syncCount >= 2)
    let syncRows = try mysql.run("SELECT id, title, amount FROM mysql_sync_items ORDER BY id")
    precondition(syncRows.rows == [["1", "sync-updated", "111"], ["9", "sync-insert", "90"]])
    let batch = BatchConnection.mysql(mysql)
    let sqlMessage = try batch.execute(BatchStep(kind: .sql, sql: "UPDATE mysql_items SET amount = 91 WHERE id = 9"))
    precondition(sqlMessage.contains("报告变更"))
    let batchCSV = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("opennavi-batch.csv")
    try "id,title,amount\n10,batch-import,100\n".write(to: batchCSV, atomically: true, encoding: .utf8)
    let importMessage = try batch.execute(BatchStep(kind: .importCSV, file: batchCSV.path, schema: "opennavi", table: "mysql_items"))
    precondition(importMessage.contains("导入 1 行"))
    let exportCSV = batchCSV.deletingLastPathComponent().appendingPathComponent("opennavi-export.csv")
    let exportMessage = try batch.execute(BatchStep(kind: .exportCSV, sql: "SELECT id,title,amount FROM mysql_items WHERE id = 10", file: exportCSV.path, replaceFile: true))
    let exportedCSV = try String(contentsOf: exportCSV, encoding: .utf8)
    precondition(exportMessage.contains("导出 1 行") && exportedCSV.contains("batch-import"))
    print("PASS MySQL: Docker connection, object catalog, primary-key pagination, text filter, NULL values and editable metadata")
    print("PASS MySQL sync/batch: insert-update-delete synchronization, SQL job, CSV import and CSV export")
    if environment["WORKBENCH_TEST_MYSQL_ONLY"] == "1" { exit(0) }
}
let sqlitePeer = try Database(url: url)
let sqliteTable = DatabaseObject(schema: "main", name: "editable", isView: false)
try checkEditing("SQLite", table: sqliteTable, run: { try sqlite.run($0) }, outside: { try sqlitePeer.run($0) },
                 snapshot: { try sqlite.editSnapshot(sqliteTable) }, save: { try sqlite.saveEdits($0, snapshot: $1) })

let sqliteFolder = url.deletingLastPathComponent()
let sqliteSource = try Database(url: sqliteFolder.appendingPathComponent("source.sqlite"), create: true)
let sqliteTargetURL = sqliteFolder.appendingPathComponent("target.sqlite")
let sqliteTarget = try Database(url: sqliteTargetURL, create: true)
_ = try sqliteSource.run("""
    CREATE TABLE items (tenant INTEGER, id INTEGER, name TEXT, "new field" TEXT DEFAULT 'new', PRIMARY KEY(tenant,id));
    CREATE INDEX lookup ON items ("new field" DESC) WHERE "new field" IS NOT NULL;
    CREATE TABLE added (id INTEGER PRIMARY KEY);
    CREATE INDEX added_index ON added (id);
    CREATE TABLE needs_rebuild (id TEXT PRIMARY KEY);
    """)
_ = try sqliteTarget.run("""
    CREATE TABLE items (tenant INTEGER, id INTEGER, name TEXT, PRIMARY KEY(tenant,id));
    CREATE INDEX lookup ON items (name);
    INSERT INTO items VALUES(1, 1, 'preserve');
    CREATE TABLE obsolete (id INTEGER PRIMARY KEY);
    CREATE TABLE needs_rebuild (id INTEGER PRIMARY KEY);
    """)
let readonly = try Database(url: sqliteTargetURL, readOnly: true)
let sourceStructure = try sqliteSource.structureSnapshot()
let sqliteDiff = try StructureComparison.compare(source: sourceStructure, target: readonly.structureSnapshot())
precondition(sqliteDiff.contains { $0.title == "新增列 · new field" && !$0.steps.isEmpty })
precondition(sqliteDiff.contains { $0.title == "修改索引 · lookup" && $0.steps.count == 2 })
precondition(sqliteDiff.contains { $0.title == "删除目标表" && $0.destructive })
precondition(sqliteDiff.contains { $0.table == "needs_rebuild" && $0.steps.isEmpty })
let newIndex = sqliteDiff.first { $0.title == "新增索引 · added_index" }!
precondition(StructureComparison.missingTables(sqliteDiff, selected: [newIndex.id]) == ["added"])
let sqliteDDL = StructureComparison.preview(sqliteDiff, selected: Set(sqliteDiff.filter { !$0.destructive }.map(\.id)))
precondition(sqliteDDL.contains("DROP INDEX") && sqliteDDL.contains("ADD COLUMN") && !sqliteDDL.contains("DROP TABLE"))
_ = try sqliteTarget.run(sqliteDDL)
let sqliteRemaining = try StructureComparison.compare(source: sourceStructure, target: readonly.structureSnapshot())
precondition(Set(sqliteRemaining.map(\.table)) == ["needs_rebuild", "obsolete"], "\(sqliteRemaining.map(\.title))")
let kept = try sqliteTarget.run("SELECT name, \"new field\" FROM items")
precondition(kept.rows == [["preserve", "new"]])
print("PASS SQLite structure: two database files; table/column/index differences; selective ordered DDL; retained rows and unselected table; manual rebuild flagged")
let sqliteSync = DatabaseObject(schema: "main", name: "sync_items", isView: false)
let sqliteTargetPeer = try Database(url: sqliteTargetURL)
try checkSynchronization("SQLite", source: sqliteSync, target: sqliteSync,
                         sourceSQL: { try sqliteSource.run($0) }, targetSQL: { try sqliteTarget.run($0) },
                         competingSQL: { try sqliteTargetPeer.run($0) }, sourceSnapshot: { try sqliteSource.dataSnapshot(sqliteSync) },
                         targetSnapshot: { try sqliteTarget.dataSnapshot(sqliteSync) }, apply: { try sqliteTarget.synchronize($0, selected: $1) })
_ = try sqliteSource.run("""
    CREATE TABLE too_many (id INTEGER PRIMARY KEY);
    WITH RECURSIVE numbers(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM numbers WHERE i<10001)
    INSERT INTO too_many SELECT i FROM numbers;
    """)
do {
    _ = try sqliteSource.dataSnapshot(DatabaseObject(schema: "main", name: "too_many", isView: false))
    fatalError("Oversized snapshots must not yield partial data")
} catch let error as DatabaseError {
    precondition(error.message.contains("10,000"), error.message)
}
let guarded = try SyncPlan.compare(sqliteSource.dataSnapshot(sqliteSync), sqliteTarget.dataSnapshot(sqliteSync))
_ = try sqliteTarget.run("CREATE TRIGGER no_side_effects AFTER UPDATE ON sync_items BEGIN DELETE FROM sync_items WHERE id=5; END;")
do {
    _ = try sqliteTarget.synchronize(guarded, selected: Set(guarded.differences.map(\.id)))
    fatalError("Triggers must not silently mutate unselected rows")
} catch let error as DatabaseError {
    precondition(error.message.contains("触发器"), error.message)
}
print("PASS SQLite data sync safeguards: oversized snapshots and target triggers are refused")
try checkBatch("SQLite", directory: sqliteFolder.appendingPathComponent("sqlite-batches"), destination: BatchDestination(sqlite: sqliteTargetURL),
               schema: "main", admin: { try sqliteTarget.run($0) }, connect: { .sqlite(try Database(url: sqliteTargetURL)) })

if let port = environment["WORKBENCH_TEST_PGPORT"] {
    let settings = PostgresSettings(host: "127.0.0.1", port: port, database: "postgres", user: "postgres",
                                    password: environment["WORKBENCH_TEST_PGPASSWORD"] ?? "", sslMode: "disable")
    let pg = try Postgres(settings: settings)
    let name = "wb_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let object = DatabaseObject(schema: name, name: "items", isView: false)
    _ = try pg.run("CREATE SCHEMA \(name); CREATE TABLE \(object.qualifiedName) (id integer PRIMARY KEY, title text UNIQUE); INSERT INTO \(object.qualifiedName) VALUES (1, 'first');")
    defer { _ = try? pg.run("SET client_min_messages TO warning; DROP SCHEMA \(name) CASCADE;") }
    if let configuredRows = environment["WORKBENCH_LARGE_PG_ROWS"] {
        guard let rowCount = Int(configuredRows), (100_000...10_000_000).contains(rowCount) else {
            throw DatabaseError(message: "WORKBENCH_LARGE_PG_ROWS must be between 100000 and 10000000")
        }
        let large = DatabaseObject(schema: name, name: "benchmark_preview", isView: false)
        let setupStarted = Date()
        _ = try pg.run("""
            CREATE TABLE \(large.qualifiedName) (id bigint PRIMARY KEY, rank integer, title text NOT NULL);
            INSERT INTO \(large.qualifiedName)
            SELECT id, CASE WHEN id % 11 = 0 THEN NULL ELSE (id % 100)::integer END,
                   CASE WHEN id > \(rowCount - 1_000) THEN 'tail-marker-' ELSE 'bulk-row-' END || id
            FROM generate_series(1, \(rowCount)) AS id;
            CREATE INDEX ON \(large.qualifiedName) (rank DESC NULLS LAST, id);
            ANALYZE \(large.qualifiedName);
            """)
        print("LARGE fixture: \(rowCount) rows, setup \(String(format: "%.2f", Date().timeIntervalSince(setupStarted))) s")
        func measured(_ label: String, _ work: () throws -> QueryResult) throws -> QueryResult {
            let clock = ContinuousClock()
            let start = clock.now
            let result = try work()
            let elapsed = start.duration(to: clock.now).components
            let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            print("LARGE \(label): \(result.rows.count) rows, \(String(format: "%.2f", milliseconds)) ms")
            return result
        }
        let first = try measured("first page by primary key") { try pg.tablePage(large, size: 100, cursor: nil).result }
        precondition(first.rows.count == 100 && first.rows.first?[0] == "1" && first.rows.last?[0] == "100" && first.truncated)
        let anchor = rowCount * 9 / 10
        let boundary = try pg.run("SELECT * FROM \(large.qualifiedName) WHERE id = \(anchor)")
        let deep = try measured("forward cursor after row \(anchor)") { try pg.tablePage(large, size: 100, cursor: .after(boundary)).result }
        precondition(deep.rows.first?[0] == String(anchor + 1) && deep.rows.last?[0] == String(anchor + 100) && deep.truncated)
        let previous = try measured("backward cursor from deep page") { try pg.tablePage(large, size: 100, cursor: .before(deep)).result }
        precondition(previous.rows.first?[0] == String(anchor - 99) && previous.rows.last?[0] == String(anchor))
        let plan = try pg.run("EXPLAIN (COSTS OFF) SELECT * FROM \(large.qualifiedName) WHERE id > \(anchor) ORDER BY id LIMIT 101")
        let planText = plan.rows.compactMap { $0[0] }.joined(separator: "\n")
        precondition(planText.contains("Index Scan") && planText.contains("Index Cond:"))
        print("LARGE reference plan:\n\(planText)")

        let order: [Postgres.PageSort] = [.init(column: "rank", ascending: false)]
        let recent = Postgres.ColumnFilter(conditions: [.init(column: "id", comparison: .greater, value: String(rowCount - 1_000))])
        let expected = try pg.run("SELECT * FROM \(large.qualifiedName) WHERE id > \(rowCount - 1_000) ORDER BY rank DESC NULLS LAST, id LIMIT 200").rows
        let filtered = try measured("typed filter and rank sort") {
            try pg.tablePage(large, size: 100, cursor: nil, sort: order, columnFilter: recent).result
        }
        let filteredNext = try measured("filtered sorted forward cursor") {
            try pg.tablePage(large, size: 100, cursor: .after(filtered), sort: order, columnFilter: recent).result
        }
        let filteredPrevious = try measured("filtered sorted backward cursor") {
            try pg.tablePage(large, size: 100, cursor: .before(filteredNext), sort: order, columnFilter: recent).result
        }
        precondition(filtered.rows + filteredNext.rows == expected && filteredPrevious.rows == filtered.rows)
        let baseline = try measured("previous JSON row expansion, text filter") {
            try pg.executeParameters("""
                SELECT source.* FROM \(large.qualifiedName) AS source
                WHERE EXISTS (SELECT 1 FROM pg_catalog.json_each_text(pg_catalog.row_to_json(source)) AS cell
                              WHERE pg_catalog.strpos(pg_catalog.lower(COALESCE(cell.value, 'NULL')), pg_catalog.lower($1)) > 0)
                ORDER BY id LIMIT 101
                """, ["tail-marker-"], limit: 100)
        }
        let text = try measured("optimized unindexed text filter") {
            try pg.tablePage(large, size: 100, cursor: nil, filter: "tail-marker-").result
        }
        precondition(text.rows == baseline.rows && text.rows.first?[0] == String(rowCount - 999) && text.truncated == baseline.truncated)
        let textNext = try measured("optimized text filter forward cursor") {
            try pg.tablePage(large, size: 100, cursor: .after(text), filter: "tail-marker-").result
        }
        let textPrevious = try measured("optimized text filter backward cursor") {
            try pg.tablePage(large, size: 100, cursor: .before(textNext), filter: "tail-marker-").result
        }
        precondition(textNext.rows.first?[0] == String(rowCount - 899) && textNext.rows.last?[0] == String(rowCount - 800))
        precondition(textPrevious.rows == text.rows)
        print("PASS PostgreSQL large preview: bounded results and expected primary-key, filtered and sorted cursors")
    }
    let textSemantics = DatabaseObject(schema: name, name: "text_semantics", isView: false)
    _ = try pg.run("""
        CREATE DOMAIN \(name).search_text AS text;
        CREATE TABLE \(textSemantics.qualifiedName) (
            id integer PRIMARY KEY, "literal value" text COLLATE "C", optional varchar, quantity numeric,
            live boolean, moment timestamp, labels text[], payload json, structured jsonb,
            domain_value \(name).search_text, padded char(8), address inet
        );
        INSERT INTO \(textSemantics.qualifiedName) VALUES
            (1, E'MiX%_\\\\\\n中文', 'sample', 5.00, true, '2024-01-02 03:04:05', ARRAY['Array item', NULL],
                '{ "key" : [1, 2] }', '{"nested":{"a":1}}', 'custom domain', 'short', '192.0.2.1/24'),
            (2, '', 'NuLl', 'NaN', false, NULL, ARRAY['other'], 'null', 'null', NULL, 'alt', NULL),
            (3, NULL, NULL, 'Infinity', NULL, '2024-01-03', NULL, '"line\\ntext"', '[1, "two"]', NULL, NULL, NULL);
        """)
    for needle in ["mix%_", "\\", "\n", "中文", "NULL", "5.00", "nan", "INFInity", "false", "T03:04", "Array item",
                   "[1, 2]", "\"key\" :", "nested", "custom domain", "short   ", "192.0.2.1/24", "absent"] {
        let expected = try pg.executeParameters("""
            SELECT source.* FROM \(textSemantics.qualifiedName) AS source
            WHERE EXISTS (SELECT 1 FROM pg_catalog.json_each_text(pg_catalog.row_to_json(source)) AS cell
                          WHERE pg_catalog.strpos(pg_catalog.lower(COALESCE(cell.value, 'NULL')), pg_catalog.lower($1)) > 0)
            ORDER BY id
            """, [needle]).rows
        let optimized = try pg.tablePage(textSemantics, size: 100, cursor: nil, filter: needle).result.rows
        precondition(optimized == expected, "Text filter disagrees with original for \(needle.debugDescription)")
    }
    print("PASS PostgreSQL text-filter equivalence: types, mixed case, escaped text, literal wildcards and NULL against original JSON predicate")
    let objects = try pg.objects()
    let description = try pg.describe(object)
    precondition(objects.contains(object) && description.rows.map { $0[0] } == ["id", "title"])
    let count = try pg.importRows(csv, into: object)
    let result = try pg.run("SELECT * FROM \(object.qualifiedName) ORDER BY id;")
    precondition(count == 2 && result.rows == expected && result.changes == 0)
    _ = try pg.run("BEGIN; INSERT INTO \(object.qualifiedName) VALUES (4, 'outer');")
    do {
        _ = try pg.importRows([["id", "title"], ["5", "new"], ["6", "first"]], into: object)
        fatalError("Expected uniqueness error")
    } catch {}
    let after = try pg.run("SELECT id FROM \(object.qualifiedName) ORDER BY id;")
    precondition(after.rows == [["1"], ["2"], ["3"], ["4"]])
    _ = try pg.run("ROLLBACK;")
    let preview = try pg.run("SELECT 0; SELECT generate_series(1,1500) AS value; SELECT 1 WHERE false;")
    precondition(preview.statements == 3 && preview.rows.isEmpty && !preview.truncated)
    let truncated = try pg.run("SELECT generate_series(1,1500) AS value;")
    precondition(truncated.truncated && truncated.rows.count == 1000)
    do {
        _ = try pg.run("COPY (SELECT 1) TO STDOUT")
        fatalError("Expected COPY rejection")
    } catch {}
    let recovered = try pg.run("SELECT NULL, '', 7;")
    precondition(recovered.rows == [[nil, "", "7"]])
    let profile = try JSONEncoder().encode(settings)
    let saved = try JSONDecoder().decode(PostgresSettings.self, from: profile)
    precondition(saved.profileID == settings.profileID && saved.password.isEmpty)
    print("PASS PostgreSQL: schema browsing, SQL, bounded preview, CSV, savepoint rollback, connection reuse after COPY, password-free profile")
    let pgPeer = try Postgres(settings: settings)
    let pgTable = DatabaseObject(schema: name, name: "editable", isView: false)
    try checkEditing("PostgreSQL", table: pgTable, run: { try pg.run($0) }, outside: { try pgPeer.run($0) },
                     snapshot: { try pg.editSnapshot(pgTable) }, save: { try pg.saveEdits($0, snapshot: $1) })

    let editTarget = object.qualifiedName
    let snapshot = try pg.editSnapshot(object)
    var edited = snapshot.rows[0]
    edited[1] = "saved and refreshed"
    let savedCount = try pg.saveEdits([0: .update(edited)], snapshot: snapshot)
    let refreshed = try pg.run(object.tablePreviewSQL)
    precondition(savedCount == 1 && refreshed.rows.contains(edited))

    let reader = name + "_reader"
    let refreshedSnapshot = try pg.editSnapshot(object)
    _ = try pg.run("CREATE ROLE \(reader) NOLOGIN")
    defer { _ = try? pg.run("DROP OWNED BY \(reader); DROP ROLE \(reader);") }
    _ = try pg.run("GRANT USAGE ON SCHEMA \(name) TO \(reader); GRANT SELECT ON \(editTarget) TO \(reader);")
    try { () throws -> Void in
        _ = try pgPeer.run("SET ROLE \(reader)")
        defer { _ = try? pgPeer.run("RESET ROLE") }
        let readOnlySnapshot = try pgPeer.editSnapshot(object)
        precondition(!readOnlySnapshot.columns[1].editable)
        // Model write access being revoked after the editor loaded its writable snapshot.
        var denied = refreshedSnapshot.rows[0]
        denied[1] = "must not persist"
        do {
            _ = try pgPeer.saveEdits([0: .update(denied)], snapshot: refreshedSnapshot)
            fatalError("Expected permission denial")
        } catch let error as DatabaseError {
            precondition(error.message.contains("permission denied"), error.message)
        }
        let afterDenial = try pgPeer.run(object.tablePreviewSQL)
        precondition(afterDenial.rows.count == refreshed.rows.count && refreshed.rows.allSatisfy { afterDenial.rows.contains($0) })
    }()
    print("PASS PostgreSQL editor: committed value visible on preview reload; read-only save denied and preview unchanged")

    let session = Session()
    _ = try await session.open(settings)
    let large = DatabaseObject(schema: name, name: "large_preview", isView: false)
    _ = try pg.run("""
        CREATE TABLE \(large.qualifiedName) (id integer, tenant integer, PRIMARY KEY (tenant, id));
        INSERT INTO \(large.qualifiedName) SELECT i % 50, i / 50 FROM generate_series(1256, 0, -1) AS i;
        """)
    var allRows: [[String?]] = []
    var cursor: Postgres.PageCursor?
    for page in 0..<13 {
        let payload = try await session.tablePage(large, page: page, size: 100, cursor: cursor)
        precondition(payload.paged && payload.result.truncated == (page < 12))
        allRows.append(contentsOf: payload.result.rows)
        cursor = .after(payload.result)
    }
    let ordered = (0...1256).map { [String($0 % 50), String($0 / 50)] as [String?] }
    precondition(allRows == ordered)
    print("PASS PostgreSQL table pagination: 1,257 rows across 13 pages in composite primary key order, no duplicates or omissions")
    let firstPage = try await session.tablePage(large, page: 0, size: 100)
    _ = try pgPeer.run("INSERT INTO \(large.qualifiedName) VALUES (-1, 0), (-2, 3), (-1, 3); DELETE FROM \(large.qualifiedName) WHERE tenant = 1 AND id = 49")
    let secondPage = try await session.tablePage(large, page: 1, size: 100, cursor: .after(firstPage.result))
    var expectedSecond = Array(ordered[100..<198])
    expectedSecond.insert(contentsOf: [["-2", "3"], ["-1", "3"]], at: 50)
    precondition(secondPage.result.rows == expectedSecond)
    let backwards = try await session.tablePage(large, page: 0, size: 100, cursor: .before(secondPage.result))
    precondition(!backwards.hasPrevious && backwards.result.rows == [["-1", "0"]] + Array(ordered.prefix(99)))
    print("PASS PostgreSQL keyset pagination: forward and backward across concurrent inserts and a deleted composite-key boundary")
    _ = try pg.run("""
        ALTER TABLE \(large.qualifiedName) ADD COLUMN label text;
        UPDATE \(large.qualifiedName) SET label = CASE WHEN id >= 0 AND id % 2 = 0 THEN 'Match_%' ELSE 'MatchXY' END;
        """)
    let match = "match_%"
    let filteredFirst = try await session.tablePage(large, page: 0, size: 100, filter: match)
    let filteredSecond = try await session.tablePage(large, page: 1, size: 100, cursor: .after(filteredFirst.result), filter: match)
    let filteredBack = try await session.tablePage(large, page: 0, size: 100, cursor: .before(filteredSecond.result), filter: match)
    let expectedFiltered = ordered.filter { Int($0[0]!)!.isMultiple(of: 2) }
    precondition(filteredFirst.result.truncated && filteredSecond.result.truncated && !filteredBack.hasPrevious)
    precondition((filteredFirst.result.rows + filteredSecond.result.rows).map { Array($0.prefix(2)) } == Array(expectedFiltered.prefix(200)))
    precondition(filteredBack.result.rows == filteredFirst.result.rows)
    let noMatches = try await session.tablePage(large, page: 0, size: 100, filter: "absent filter")
    precondition(noMatches.result.rows.isEmpty && !noMatches.result.truncated)
    let cleared = try await session.tablePage(large, page: 0, size: 100)
    precondition(cleared.result.rows.first == ["-1", "0", "MatchXY"] && cleared.result.rows.contains { $0[2] == "MatchXY" })
    print("PASS PostgreSQL server filter: case-insensitive literal matching, forward/backward cursors, empty matches and clear-to-first-page")

    let browsing = WorkbenchState()
    _ = try await browsing.session.open(settings)
    browsing.updateConnectionLabel(settings.label)
    let matchesTab = browsing.activeQueryTab
    try await browsing.loadTablePage(large, filter: match)
    try await browsing.turnTablePage(large, backwards: false)
    let matchesRows = browsing.result.rows
    precondition(matchesRows == filteredSecond.result.rows && browsing.resultPage == 1)
    browsing.resultFilter = "unsubmitted draft"

    browsing.newBlankQueryTab()
    let otherTab = browsing.activeQueryTab
    _ = try await browsing.session.open(settings)
    browsing.updateConnectionLabel(settings.label)
    try await browsing.loadTablePage(large, filter: "MatchXY")
    try await browsing.turnTablePage(large, backwards: false)
    let otherRows = browsing.result.rows
    precondition(browsing.resultPage == 1 && otherRows.allSatisfy { $0[2] == "MatchXY" })

    browsing.selectQueryTab(matchesTab)
    precondition(browsing.appliedTableFilter == match && browsing.resultFilter == "unsubmitted draft")
    precondition(browsing.resultPage == 1 && browsing.pagedTable == large && browsing.exportableResult?.rows == matchesRows)
    try await browsing.turnTablePage(large, backwards: true)
    precondition(browsing.resultPage == 0 && browsing.result.rows == filteredFirst.result.rows)
    try await browsing.loadTablePage(large, filter: "")
    precondition(browsing.appliedTableFilter.isEmpty && browsing.resultFilter.isEmpty && browsing.resultPage == 0)
    precondition(browsing.result.rows == cleared.result.rows)

    browsing.selectQueryTab(otherTab)
    precondition(browsing.appliedTableFilter == "MatchXY" && browsing.resultFilter == "MatchXY")
    precondition(browsing.resultPage == 1 && browsing.hasPreviousTablePage && browsing.exportableResult?.rows == otherRows)
    await browsing.closeQueryTab(matchesTab)
    await browsing.disconnectActiveConnection()
    print("PASS PostgreSQL tab filter state: applied filter, draft, cursor page and export restored; clearing one tab leaves the other unchanged")

    let sortable = DatabaseObject(schema: name, name: "sortable_preview", isView: false)
    _ = try pg.run("""
        CREATE TABLE \(sortable.qualifiedName) (tenant integer, id integer, "Sort rank" integer, label text, PRIMARY KEY (tenant, id));
        INSERT INTO \(sortable.qualifiedName)
        SELECT i / 50, i % 50, CASE WHEN i % 5 = 0 THEN NULL ELSE i % 3 END,
               CASE WHEN i % 4 = 0 THEN 'omit' ELSE 'keep' END
        FROM generate_series(1199, 0, -1) AS i;
        """)
    let sortColumn = "Sort rank"
    for ascending in [true, false] {
        let direction = ascending ? "ASC" : "DESC"
        let sort = Postgres.PageSort(column: sortColumn, ascending: ascending)
        let expected = try pg.run("SELECT * FROM \(sortable.qualifiedName) WHERE label = 'keep' ORDER BY \"Sort rank\" \(direction) NULLS LAST, tenant, id", limit: 2000)
        precondition(expected.rows.count == 900 && expected.rows[800][2] == nil)
        var pages: [QueryResult] = []
        var boundary: Postgres.PageCursor?
        for page in 0..<9 {
            let payload = try await session.tablePage(sortable, page: page, size: 100, cursor: boundary, filter: "keep", sort: [sort])
            precondition(payload.result.rows == Array(expected.rows[(page * 100)..<((page + 1) * 100)]))
            precondition(payload.result.truncated == (page < 8) && payload.hasPrevious == (page > 0))
            pages.append(payload.result)
            boundary = .after(payload.result)
        }
        for page in (1..<pages.count).reversed() {
            let previous = try await session.tablePage(sortable, page: page - 1, size: 100, cursor: .before(pages[page]), filter: "keep", sort: [sort])
            precondition(previous.result.rows == pages[page - 1].rows && previous.hasPrevious == (page > 1))
        }
    }
    print("PASS PostgreSQL column sort: ASC/DESC NULLS LAST, composite-key tie-breaks, 900 filtered rows across 9 pages in both directions")

    let multi = try pg.runBatch("""
        CREATE TEMP TABLE multi_result_probe (id integer);
        SELECT ';' AS first;
        INSERT INTO multi_result_probe VALUES (1) RETURNING id;
        SELECT id FROM multi_result_probe WHERE false;
        SELECT i FROM generate_series(1, 1001) AS i;
        DROP TABLE multi_result_probe;
        """)
    precondition(multi.summary.statements == 6 && multi.summary.changes == 1 && multi.results.count == 4)
    precondition(multi.results[0].rows == [[";"]] && multi.results[1].rows == [["1"]])
    precondition(multi.results[2].columns == ["id"] && multi.results[2].rows.isEmpty)
    precondition(multi.results[3].rows.count == 1000 && multi.results[3].truncated)
    let capped = try pg.runBatch((1...21).map { "SELECT \($0)" }.joined(separator: ";"))
    precondition(capped.results.count == 20 && capped.omittedResults && capped.summary.statements == 21)
    let bounded = try pg.runBatch("SELECT repeat('x', 17*1024*1024); SELECT repeat('y', 17*1024*1024)")
    precondition(bounded.results[0].rows.count == 1 && bounded.results[1].rows.isEmpty && bounded.results[1].truncated)
    let legacy = try pg.run("SELECT 1; SELECT 2")
    precondition(legacy.rows == [["2"]])
    print("PASS PostgreSQL multi-result collection: statement order, RETURNING, empty sets, row/byte/set caps and legacy last-result API")

    let validator = SQLValidator()
    let validationTable = "opennavi_validation_no_execution"
    let statements = SQLSyntax.scan("select $$a;b$$ as literal; /* one /* nested */ comment */ CREATE TABLE \(name).\(validationTable)(id integer)", postgres: true)
    precondition(statements.diagnostic == nil && statements.statements.count == 2 && statements.tokens.contains { $0.kind == .string })
    let pgChecked = try await validator.validate(statements.statements, source: .postgres(settings))
    let untouched = try pg.run("SELECT to_regclass('\(name).\(validationTable)')")
    precondition(pgChecked && untouched.rows == [[nil]])
    do {
        _ = try await validator.validate(["SELECT FROM WHERE"], source: .postgres(settings))
        fatalError("Invalid PostgreSQL accepted")
    } catch is DatabaseError {}
    let sqliteChecked = try await validator.validate(["SELECT * FROM items", "DELETE FROM items"], source: .sqlite(url))
    let unmodifiedSQLite = try sqlite.run("SELECT count(*) FROM items")
    let expectedSQLiteCount = [[String(sqliteResult.rows.count)]]
    precondition(sqliteChecked && unmodifiedSQLite.rows == expectedSQLiteCount)
    do {
        _ = try await validator.validate(["select from"], source: .sqlite(url))
        fatalError("Invalid SQLite accepted")
    } catch is DatabaseError {}
    let unformatted = "select '中文 where;字串', $$select from$$ as value from sample where id = 2 -- select"
    let formatted = SQLSyntax.format(unformatted, postgres: true)
    precondition(formatted == "SELECT '中文 where;字串', $$select from$$ AS value\nFROM sample\nWHERE id = 2 -- select")
    precondition(SQLSyntax.format(formatted, postgres: true) == formatted)
    let longSQL = String(repeating: "select '中文', 42 from t where id > 1; -- 一行\n", count: 30_000)
    let started = Date()
    let longScan = SQLSyntax.scan(longSQL, postgres: true, collectStatements: false)
    let longFormat = SQLSyntax.format(longSQL, postgres: true)
    precondition(longScan.tokens.count == 210_000 && longScan.diagnostic == nil && longFormat.hasSuffix(" -- 一行\n"))
    print("PASS SQL editor: both native parsers reject invalid SQL without running writes; 30,000-line highlight/format in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")

    let rankOrNull = Postgres.ColumnFilter(match: .any, conditions: [
        .init(column: sortColumn, comparison: .isNull),
        .init(column: sortColumn, comparison: .equal, value: "2")
    ])
    let numericRange = Postgres.ColumnFilter(conditions: [
        .init(column: sortColumn, comparison: .isNotNull),
        .init(column: "id", comparison: .greater, value: "10"),
        .init(column: "id", comparison: .less, value: "40"),
        .init(column: "label", comparison: .contains, value: "KEEP")
    ])
    let descending = Postgres.PageSort(column: sortColumn, ascending: false)
    let expectedColumns = try pg.run("""
        SELECT * FROM \(sortable.qualifiedName) WHERE label = 'keep' AND ("Sort rank" IS NULL OR "Sort rank" = 2)
        ORDER BY "Sort rank" DESC NULLS LAST, tenant, id
        """, limit: 2000).rows
    var conditionalPages: [QueryResult] = []
    var conditionalCursor: Postgres.PageCursor?
    for start in stride(from: 0, to: expectedColumns.count, by: 100) {
        let payload = try await session.tablePage(sortable, page: start / 100, size: 100, cursor: conditionalCursor,
                                                  filter: "keep", sort: [descending], columnFilter: rankOrNull)
        precondition(payload.result.rows == Array(expectedColumns.dropFirst(start).prefix(100)))
        conditionalPages.append(payload.result)
        conditionalCursor = .after(payload.result)
    }
    precondition(conditionalPages.count > 2 && conditionalPages.last?.rows.first?[2] == nil)
    for index in (1..<conditionalPages.count).reversed() {
        let payload = try await session.tablePage(sortable, page: index - 1, size: 100, cursor: .before(conditionalPages[index]),
                                                  filter: "keep", sort: [descending], columnFilter: rankOrNull)
        precondition(payload.result.rows == conditionalPages[index - 1].rows)
    }
    let expectedRange = try pg.run("SELECT * FROM \(sortable.qualifiedName) WHERE \"Sort rank\" IS NOT NULL AND id > 10 AND id < 40 AND label = 'keep' ORDER BY tenant,id").rows
    let rangePage = try await session.tablePage(sortable, page: 0, size: 100, columnFilter: numericRange)
    precondition(rangePage.result.rows == Array(expectedRange.prefix(100)))
    print("PASS PostgreSQL column conditions: AND/OR, NULL and non-NULL, typed comparisons and filtered sorted cursor pages (\(expectedColumns.count) rows)")

    let multiSort = DatabaseObject(schema: name, name: "multi_sort", isView: false)
    _ = try pg.run("""
        CREATE TABLE \(multiSort.qualifiedName) (tenant integer, id integer, rank integer, band integer, label text, PRIMARY KEY (tenant, id));
        INSERT INTO \(multiSort.qualifiedName)
        SELECT i / 50, i % 50, NULLIF(i % 4, 3), NULLIF(i % 7, 6), CASE WHEN i % 5 = 0 THEN 'omit' ELSE 'keep' END
        FROM generate_series(599, 0, -1) AS i;
        """)
    let mixedOrder: [Postgres.PageSort] = [.init(column: "rank", ascending: false), .init(column: "band", ascending: true)]
    let mixedFilter = Postgres.ColumnFilter(match: .any, conditions: [
        .init(column: "rank", comparison: .isNull), .init(column: "rank", comparison: .greater, value: "0")
    ])
    for (order, reference) in [
        (mixedOrder, "rank DESC NULLS LAST, band ASC NULLS LAST, tenant, id"),
        ([Postgres.PageSort(column: "tenant", ascending: false), .init(column: "id", ascending: true)], "tenant DESC, id ASC")
    ] {
        let expected = try pg.run("SELECT * FROM \(multiSort.qualifiedName) WHERE label = 'keep' AND (rank IS NULL OR rank > 0) ORDER BY \(reference)").rows
        precondition(expected.count == 360)
        let size = 13
        var pages: [QueryResult] = []
        for start in stride(from: 0, to: expected.count, by: size) {
            let payload = try await session.tablePage(multiSort, page: start / size, size: size, cursor: pages.last.map { .after($0) },
                                                      filter: "keep", sort: order, columnFilter: mixedFilter)
            precondition(payload.result.rows == Array(expected.dropFirst(start).prefix(size)))
            precondition(payload.result.truncated == (start + size < expected.count) && payload.hasPrevious == (start > 0))
            pages.append(payload.result)
        }
        for index in (1..<pages.count).reversed() {
            let previous = try await session.tablePage(multiSort, page: index - 1, size: size, cursor: .before(pages[index]),
                                                       filter: "keep", sort: order, columnFilter: mixedFilter)
            precondition(previous.result.rows == pages[index - 1].rows && previous.hasPrevious == (index > 1))
        }
    }
    print("PASS PostgreSQL multi-column sort: two mixed-direction orders, 360 filtered rows over 28 pages each way, nullable sort columns and full composite-key ordering")

    let nestedFilter = Postgres.ColumnFilter(conditions: [.init(column: "id", comparison: .greater, value: "4")], groups: [
        .init(match: .any, conditions: [.init(column: "rank", comparison: .isNull)], groups: [
            .init(conditions: [.init(column: "rank", comparison: .greater, value: "0"),
                               .init(column: "band", comparison: .less, value: "4")]),
            .init()
        ])
    ])
    let nestedExpected = try pg.run("""
        SELECT * FROM \(multiSort.qualifiedName)
        WHERE label = 'keep' AND id > 4 AND (rank IS NULL OR (rank > 0 AND band < 4))
        ORDER BY rank DESC NULLS LAST, band ASC NULLS LAST, tenant, id
        """).rows
    precondition(nestedExpected.count > 200 && nestedExpected.contains { $0[2] == nil })
    let nestedSize = 17
    var nestedPages: [QueryResult] = []
    for start in stride(from: 0, to: nestedExpected.count, by: nestedSize) {
        let page = try await session.tablePage(multiSort, page: start / nestedSize, size: nestedSize,
                                               cursor: nestedPages.last.map { .after($0) }, filter: "keep", sort: mixedOrder, columnFilter: nestedFilter)
        precondition(page.result.rows == Array(nestedExpected.dropFirst(start).prefix(nestedSize)))
        nestedPages.append(page.result)
    }
    for index in (1..<nestedPages.count).reversed() {
        let page = try await session.tablePage(multiSort, page: index - 1, size: nestedSize, cursor: .before(nestedPages[index]),
                                               filter: "keep", sort: mixedOrder, columnFilter: nestedFilter)
        precondition(page.result.rows == nestedPages[index - 1].rows)
    }
    print("PASS PostgreSQL nested filters: three levels, AND/OR precedence, NULL and empty group, \(nestedExpected.count) filtered rows over \(nestedPages.count) pages both ways")

    let sortedTabs = WorkbenchState()
    _ = try await sortedTabs.session.open(settings)
    sortedTabs.updateConnectionLabel(settings.label)
    let sortA = sortedTabs.activeQueryTab
    try await sortedTabs.loadTablePage(sortable, filter: "keep")
    try await sortedTabs.toggleTableSort(sortColumn)
    try await sortedTabs.turnTablePage(sortable, backwards: false)
    let ascRows = sortedTabs.result.rows
    sortedTabs.newBlankQueryTab()
    let sortB = sortedTabs.activeQueryTab
    _ = try await sortedTabs.session.open(settings)
    sortedTabs.updateConnectionLabel(settings.label)
    try await sortedTabs.loadTablePage(sortable, filter: "keep")
    try await sortedTabs.toggleTableSort(sortColumn)
    try await sortedTabs.toggleTableSort(sortColumn)
    let descRows = sortedTabs.result.rows
    sortedTabs.selectQueryTab(sortA)
    precondition(sortedTabs.tableSort.first?.ascending == true && sortedTabs.resultPage == 1 && sortedTabs.result.rows == ascRows)
    try await sortedTabs.turnTablePage(sortable, backwards: true)
    sortedTabs.selectQueryTab(sortB)
    precondition(sortedTabs.tableSort == [descending] && sortedTabs.resultPage == 0 && sortedTabs.result.rows == descRows)
    precondition(sortedTabs.appliedTableFilter == "keep")
    try await sortedTabs.applyColumnFilter(rankOrNull)
    try await sortedTabs.turnTablePage(sortable, backwards: false)
    let conditionsB = sortedTabs.result.rows
    sortedTabs.selectQueryTab(sortA)
    try await sortedTabs.applyColumnFilter(numericRange)
    try await sortedTabs.toggleTableSort("id", adding: true)
    let sortAOrder = sortedTabs.tableSort
    precondition(sortAOrder == [.init(column: sortColumn, ascending: true), .init(column: "id", ascending: true)])
    sortedTabs.selectQueryTab(sortB)
    precondition(sortedTabs.columnFilter == rankOrNull && sortedTabs.resultPage == 1 && sortedTabs.result.rows == conditionsB)
    precondition(sortedTabs.tableSort == [descending] && sortedTabs.appliedTableFilter == "keep")
    sortedTabs.selectQueryTab(sortA)
    precondition(sortedTabs.columnFilter == numericRange && sortedTabs.resultPage == 0 && sortedTabs.tableSort == sortAOrder)
    try await sortedTabs.applyColumnFilter(Postgres.ColumnFilter())
    sortedTabs.selectQueryTab(sortB)
    precondition(sortedTabs.columnFilter == rankOrNull && sortedTabs.result.rows == conditionsB)
    await sortedTabs.closeQueryTab(sortA)
    await sortedTabs.disconnectActiveConnection()
    print("PASS PostgreSQL tab sort state: sort direction, active filter, cursor page and rows restored independently")
    print("PASS PostgreSQL tab condition state: combinations, sort and page restore independently; clear affects only the active tab")

    if let output = environment["WORKBENCH_UI_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        let startup = WorkbenchState()
        precondition(startup.connectionLabel == nil && !startup.sqliteOpen)
        precondition(WorkbenchView.demoSQLiteURL(arguments: ["OpenNavi"]) == nil)
        precondition(WorkbenchView.demoSQLiteURL(arguments: ["OpenNavi", "--demo-sqlite", url.path])?.path == url.path)
        let startupView = LiveResultsSnapshot(model: startup)
        try capture(startupView, width: 1050, height: 400, directory: directory, name: "22-startup-unconnected.png")
        try click("start.postgres", in: startupView, width: 1050, height: 400)
        precondition(startup.showPostgres && startup.connectionLabel == nil && !startup.sqliteOpen)
        print("PASS AppKit startup: disconnected by default; PostgreSQL entry opens connection management and demo SQLite requires an explicit argument")

        let editorModel = WorkbenchState()
        _ = try await editorModel.session.open(settings)
        editorModel.updateConnectionLabel(settings.label)
        editorModel.sql = "select 42 as amount, 'hello' as note; -- OpenNavi"
        try await keyboardHost(LiveSQLEditorSnapshot(model: editorModel), width: 850, height: 250) { _, host in
            guard let text = descendant(in: host, matching: { (_: NSTextView) in true }) else {
                throw DatabaseError(message: "Missing SQL text view")
            }
            try await waitForUI("SQL highlight and live validation") {
                text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil
                    && editorModel.sqlFeedback.message.contains("语法检查通过")
            }
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bounds = host.bounds
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) {
                host.cacheDisplay(in: bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("25-sql-editor.png"))
            }
        }
        await editorModel.disconnectActiveConnection()
        print("PASS AppKit SQL editor: actual text view painted a keyword and showed native validation feedback")

        let sqliteSuite = "local.opennavi.sqlite-connections.\(UUID().uuidString)"
        let sqliteDefaults = UserDefaults(suiteName: sqliteSuite)!
        defer { sqliteDefaults.removePersistentDomain(forName: sqliteSuite) }
        let localConnections = WorkbenchState(profileDefaults: sqliteDefaults)
        let localView = WorkbenchView(model: localConnections)
        localView.commandContext.perform(.openSQLite)
        precondition(localConnections.showPostgres && localConnections.connectionKind == .sqlite)
        await localConnections.connectSQLiteFile(url)
        precondition(localConnections.sqliteOpen && !localConnections.showPostgres && localConnections.sqliteFiles.count == 1)
        localView.commandContext.perform(.backup)
        precondition(localConnections.showBackup && !localConnections.canPerform(.disconnect))
        try capture(localView.backupCenter, width: 465, height: 185, directory: directory, name: "23-backup-center.png")
        let copiedFile = url.deletingLastPathComponent().appendingPathComponent("center-backup.sqlite")
        await localConnections.saveSQLiteBackup(to: copiedFile)
        let copied = try Database(url: copiedFile, readOnly: true).run("SELECT count(*) FROM items")
        precondition(copied.rows == expectedSQLiteCount && localConnections.sqliteOpen)
        localView.commandContext.perform(.connect)
        try capture(localView.connectionManager, width: 540, height: 255, directory: directory, name: "24-sqlite-connection-manager.png")
        localConnections.forgetSQLiteFile(localConnections.sqliteFiles[0])
        let stillOpen = try await localConnections.session.run("SELECT count(*) FROM items")
        precondition(stillOpen.rows == expectedSQLiteCount && localConnections.sqliteFiles.isEmpty && FileManager.default.fileExists(atPath: url.path))
        localConnections.showPostgres = false
        await localConnections.disconnectActiveConnection()
        precondition(WorkbenchCommands.connection == [.connect, .openSQLite] && WorkbenchCommands.session == [.disconnect] && WorkbenchCommands.backup == [.backup])
        print("PASS SQLite connection manager: opened existing file, backup module copied data, forgetting a file left active session intact")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ui = WorkbenchState()
        ui.objects = try await ui.session.open(settings)
        ui.updateConnectionLabel(settings.label)
        let first = ui.activeQueryTab
        try await ui.loadTablePage(large)
        let resultsView = LiveResultsSnapshot(model: ui)
        ui.resultFilter = match
        try await keyboardHost(resultsView, width: 1050, height: 340) { window, host in
            guard let field = descendant(in: host, matching: { (field: NSTextField) in field.isEditable && field.placeholderString == "筛选整表" }),
                  window.makeFirstResponder(field), let fieldEditor = field.currentEditor() as? NSTextView else {
                throw DatabaseError(message: "Could not focus the server filter field")
            }
            fieldEditor.keyDown(with: try keyEvent("\r", code: 36, in: window))
            try await waitForUI("Return applied the filter") { ui.appliedTableFilter == match && !ui.busy }
            precondition(ui.resultPage == 0)
            let escape = try keyEvent("\u{1b}", code: 53, in: window)
            precondition(!host.performKeyEquivalent(with: escape) && ui.queryTabs == [first])
            print("KEY Return: focused filter applied to the first page")
        }
        try await waitForUI("filtered first page") { ui.appliedTableFilter == match && !ui.busy }
        try click("results.next", in: resultsView, width: 1050, height: 340)
        try await waitForUI("filtered second page") { ui.resultPage == 1 && !ui.busy }
        ui.newBlankQueryTab()
        let second = ui.activeQueryTab
        ui.objects = try await ui.session.open(settings)
        ui.updateConnectionLabel(settings.label)
        ui.selectQueryTab(first)
        precondition(ui.resultPage == 1 && ui.result.rows == filteredSecond.result.rows)
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "01-filtered-page.png")
        try await keyboardHost(resultsView, width: 1050, height: 340) { window, host in
            guard let field = descendant(in: host, matching: { (field: NSTextField) in field.isEditable && field.placeholderString == "筛选整表" }),
                  window.makeFirstResponder(field),
                  let close = descendant(in: host, matching: { (button: NSButton) in button.identifier?.rawValue == "query.close.\(second)" }) else {
                throw DatabaseError(message: "Could not prepare the filter focus and close button")
            }
            close.performClick(nil)
            precondition(ui.tabToClose == second && ui.queryTabs.contains(second))
            try await waitForUI("close confirmation controls") {
                host.layoutSubtreeIfNeeded()
                return descendant(in: host, matching: { (button: NSButton) in button.identifier?.rawValue == "query.close.cancel" }) != nil
            }
            try capture(resultsView, width: 1050, height: 340, directory: directory, name: "02-close-confirmation.png")
            let enter = try keyEvent("\r", code: 36, in: window)
            precondition(!host.performKeyEquivalent(with: enter) && ui.tabToClose == second && ui.queryTabs.contains(second))
            print("KEY Return: close confirmation requires explicit confirmation")
            let escape = try keyEvent("\u{1b}", code: 53, in: window)
            precondition(host.performKeyEquivalent(with: escape))
            try await waitForUI("Escape dismissed close confirmation") { ui.tabToClose == nil }
            precondition(ui.queryTabs.contains(second) && ui.result.rows == filteredSecond.result.rows)
            try await waitForUI("focus restored to the filter field") {
                guard let editor = field.currentEditor() else { return false }
                return window.firstResponder === editor
            }
            print("KEY Escape: canceled close, kept both sessions and restored filter focus")
        }
        try click("query.close.\(second)", in: resultsView, width: 1050, height: 340)
        try click("query.close.confirm", in: resultsView, width: 1050, height: 340)
        try await waitForUI("tab close") { !ui.queryTabs.contains(second) && !ui.busy }
        precondition(ui.queryTabs == [first] && ui.result.rows == filteredSecond.result.rows)
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "03-neighbor-closed.png")

        try await ui.loadTablePage(sortable, filter: "keep")
        try click("results.sort.2", in: resultsView, width: 1050, height: 340)
        try await waitForUI("ascending sort") { ui.tableSort.first?.ascending == true && !ui.busy }
        try click("results.sort.2", in: resultsView, width: 1050, height: 340)
        try await waitForUI("descending sort") { ui.tableSort.first?.ascending == false && !ui.busy }
        precondition(ui.appliedTableFilter == "keep" && ui.result.rows == descRows)
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "06-sorted-filtered-table.png")
        try click("column-filter.open", in: resultsView, width: 1050, height: 340)
        precondition(ui.columnFilterDraft != nil)
        ui.columnFilterDraft = rankOrNull
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "07-column-condition-panel.png")
        try click("column-filter.apply", in: resultsView, width: 1050, height: 340)
        try await waitForUI("column conditions applied") { ui.columnFilterDraft == nil && !ui.busy }
        precondition(ui.columnFilter == rankOrNull && ui.result.rows == conditionalPages[0].rows)
        try click("results.next", in: resultsView, width: 1050, height: 340)
        try await waitForUI("column-filtered second page") { ui.resultPage == 1 && !ui.busy }
        precondition(ui.result.rows == conditionalPages[1].rows)
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "08-column-conditions-page-2.png")

        try click("results.sort.append", in: resultsView, width: 1050, height: 340)
        try click("results.sort.1", in: resultsView, width: 1050, height: 340)
        try await waitForUI("second sort column") { ui.tableSort.count == 2 && !ui.busy }
        precondition(ui.tableSort == [descending, .init(column: "id", ascending: true)] && !ui.appendNextSort)
        precondition(ui.resultPage == 0 && ui.columnFilter == rankOrNull && ui.appliedTableFilter == "keep")
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "16-multiple-column-sort.png")
        try click("results.sort.clear", in: resultsView, width: 1050, height: 340)
        try await waitForUI("sort cleared") { ui.tableSort.isEmpty && !ui.busy }

        try await ui.loadTablePage(multiSort, filter: "keep", sort: mixedOrder)
        try click("column-filter.open", in: resultsView, width: 1050, height: 420)
        let rootFilterID = ui.columnFilterDraft!.id
        try click("column-filter.group.add.\(rootFilterID)", in: resultsView, width: 1050, height: 420)
        let childFilterID = ui.columnFilterDraft!.groups[0].id
        try click("column-filter.group.add.\(childFilterID)", in: resultsView, width: 1050, height: 420)
        let leafFilterID = ui.columnFilterDraft!.groups[0].groups[0].id
        try click("column-filter.condition.add.\(leafFilterID)", in: resultsView, width: 1050, height: 420)
        precondition(ui.columnFilterDraft?.groups[0].groups[0].conditions.first?.column == "tenant")
        ui.columnFilterDraft = nestedFilter
        try capture(resultsView, width: 1050, height: 440, directory: directory, name: "17-nested-column-filters.png")
        try click("column-filter.apply", in: resultsView, width: 1050, height: 440)
        try await waitForUI("nested column filters applied") { ui.columnFilterDraft == nil && !ui.busy }
        precondition(ui.result.rows == Array(nestedExpected.prefix(100)) && ui.columnFilter == nestedFilter)
        print("PASS AppKit nested filters: created two nested levels and added a condition; applied grouped filter through the panel")

        let editable = try await ui.session.editSnapshot(object)
        let editor = TableEditorState(snapshot: editable)
        editor.set("ui snapshot saved", row: 0, column: 1)
        ui.tableEditor = editor
        let saveView = TableEditorView(model: editor, save: { try await ui.saveTableEdits($0, snapshot: editable) })
        try await keyboardHost(saveView, width: 770, height: 535) { window, host in
            let enter = try keyEvent("\r", code: 36, in: window)
            precondition(!host.performKeyEquivalent(with: enter) && !editor.saving && ui.tableEditor === editor)
            print("KEY Return: no accidental commit before edit preview")
        }
        editor.preview = true
        try await keyboardHost(saveView, width: 770, height: 535) { window, host in
            let enter = try keyEvent("\r", code: 36, in: window)
            precondition(host.performKeyEquivalent(with: enter))
            try await waitForUI("Return committed edit") { ui.tableEditor == nil && !editor.saving }
            print("KEY Return: edit preview submitted and refreshed")
        }
        try await waitForUI("table save and refresh") { ui.tableEditor == nil && !editor.saving }
        precondition(ui.tableEditor == nil && editor.error == nil && ui.result.rows.contains([editable.rows[0][0], "ui snapshot saved"]))
        try capture(resultsView, width: 1050, height: 340, directory: directory, name: "04-save-refreshed.png")

        _ = try pg.run("GRANT UPDATE ON \(editTarget) TO \(reader)")
        _ = try await ui.session.run("SET ROLE \(reader)")
        let beforeRevoke = try await ui.session.editSnapshot(object)
        let denied = TableEditorState(snapshot: beforeRevoke)
        denied.set("ui snapshot draft", row: 0, column: 1)
        denied.preview = true
        ui.tableEditor = denied
        _ = try pg.run("REVOKE UPDATE ON \(editTarget) FROM \(reader)")
        let editorView = TableEditorView(model: denied, save: { try await ui.saveTableEdits($0, snapshot: beforeRevoke) })
        try click("table.commit", in: editorView, width: 770, height: 535)
        try await waitForUI("permission error") { denied.error != nil && !denied.saving }
        precondition(ui.tableEditor === denied && denied.error?.contains("permission denied") == true)
        precondition(denied.value(row: 0, column: 1) == "ui snapshot draft")
        let afterDenied = try await ui.session.run(object.tablePreviewSQL)
        precondition(afterDenied.rows.contains([beforeRevoke.rows[0][0], "ui snapshot saved"]))
        print("DATABASE after denied write: title=ui snapshot saved; editor draft=ui snapshot draft")
        try capture(editorView, width: 770, height: 535, directory: directory, name: "05-denied-draft.png")
        await ui.disconnectActiveConnection()
        print("PASS offscreen UI: filtered page restored, neighbor closed, save refreshed, permission error retained draft and database value")

        let gridTable = DatabaseObject(schema: name, name: "grid_edit", isView: false)
        let gridName = gridTable.qualifiedName
        _ = try pg.run("""
            CREATE TABLE \(gridName) (id integer PRIMARY KEY, active boolean NOT NULL, title text,
                                     computed text GENERATED ALWAYS AS (upper(title)) STORED);
            INSERT INTO \(gridName) VALUES (1, true, 'original first'), (2, true, 'original second');
            GRANT SELECT, UPDATE ON \(gridName) TO \(reader);
            """)
        let grid = WorkbenchState()
        grid.objects = try await grid.session.open(settings)
        grid.updateConnectionLabel(settings.label)
        let gridView = LiveResultsSnapshot(model: grid)
        try await grid.loadTablePage(gridTable)
        precondition(grid.gridEditableColumns == ["active", "title"] && grid.result.rows[0][1] == "t")
        @MainActor func selectGridCell(_ row: Int, _ column: Int) async throws {
            try click("grid.edit.\(row).\(column)", in: gridView, width: 1050, height: 350)
            try await waitForUI("editable grid cell \(row),\(column)") {
                grid.gridCell(row: row, column: column).map { grid.gridEdit?.active == $0 } == true && !grid.busy
            }
        }
        @MainActor func gridValue(_ row: Int, _ column: Int) -> String? {
            grid.gridCell(row: row, column: column).flatMap { grid.gridEdit?.value(at: $0) }
        }
        try await selectGridCell(0, 2)
        grid.setGridValue("saved first")
        precondition(grid.gridEdit?.transactionUpdates()?.0.rows[0][1] == "true")
        try await selectGridCell(0, 1)
        grid.setGridValue("false")
        try await selectGridCell(1, 2)
        grid.setGridValue("saved second")
        precondition(grid.gridEdit?.changes.count == 2 && grid.gridEdit?.changedCellCount == 3)
        let beforeCommit = try pg.run("SELECT title FROM \(gridName) ORDER BY id")
        precondition(beforeCommit.rows == [["original first"], ["original second"]])
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "09-grid-batch-draft.png")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("grid batch refreshed") { grid.gridEdit == nil && grid.result.rows.first?[2] == "saved first" }
        precondition(grid.result.rows == [["1", "f", "saved first", "SAVED FIRST"], ["2", "t", "saved second", "SAVED SECOND"]])
        let savedBatch = try pg.run("SELECT active, title FROM \(gridName) ORDER BY id")
        precondition(savedBatch.rows == [["f", "saved first"], ["t", "saved second"]])
        print("DATABASE grid commit: three cells in two rows saved in one submission")

        try await selectGridCell(0, 2)
        grid.setGridValue("first rolled-back draft")
        try await selectGridCell(0, 1)
        grid.setGridValue("true")
        try await selectGridCell(1, 2)
        grid.setGridValue("second conflicting draft")
        _ = try pgPeer.run("UPDATE \(gridName) SET title = 'changed by another session' WHERE id = 2")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("grid batch conflict") { grid.gridEdit?.error?.contains("第 2 行发生冲突") == true }
        precondition(grid.gridEdit?.changedCellCount == 3)
        precondition(gridValue(0, 2) == "first rolled-back draft")
        precondition(gridValue(0, 1) == "true")
        precondition(gridValue(1, 2) == "second conflicting draft")
        let afterConflict = try pg.run("SELECT active, title FROM \(gridName) ORDER BY id")
        precondition(afterConflict.rows == [["f", "saved first"], ["t", "changed by another session"]])
        print("DATABASE grid conflict: row 1 rolled back, row 2 kept the peer update, all three drafts retained")
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "10-grid-batch-conflict.png")
        try click("grid.discard", in: gridView, width: 1050, height: 350)
        precondition(grid.gridEdit == nil)

        _ = try await grid.session.run("SET ROLE \(reader)")
        try await grid.loadTablePage(gridTable)
        try await selectGridCell(0, 2)
        grid.setGridValue("denied grid draft")
        _ = try pg.run("REVOKE UPDATE ON \(gridName) FROM \(reader)")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("grid permission denial") { grid.gridEdit?.error?.contains("permission denied") == true }
        precondition(gridValue(0, 2) == "denied grid draft")
        let afterGridDenied = try pg.run("SELECT active, title FROM \(gridName) ORDER BY id")
        precondition(afterGridDenied.rows == afterConflict.rows)
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "11-grid-denied-draft.png")
        try click("grid.discard", in: gridView, width: 1050, height: 350)
        try await grid.loadTablePage(gridTable)
        precondition(grid.gridEditableColumns.isEmpty)
        print("PASS AppKit grid batch: multi-cell commit and refresh; later-row conflict rolled back earlier writes and retained every draft; denied writes unchanged")

        _ = try await grid.session.run("RESET ROLE")
        let insertTable = DatabaseObject(schema: name, name: "grid_insert", isView: false)
        let insertName = insertTable.qualifiedName
        _ = try pg.run("""
            CREATE TABLE \(insertName) (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                                       title text NOT NULL UNIQUE DEFAULT 'database default', note text DEFAULT 'note default');
            """)
        try await grid.loadTablePage(insertTable)
        try click("grid.insert.add", in: gridView, width: 1050, height: 350)
        precondition(grid.gridEdit?.inserts == [[:]])
        try click("grid.insert.add", in: gridView, width: 1050, height: 350)
        grid.setGridValue("explicit title")
        try click("grid.insert.edit.1.2", in: gridView, width: 1050, height: 350)
        grid.setGridValue("discard this value")
        try click("grid.insert.default", in: gridView, width: 1050, height: 350)
        precondition(grid.gridEdit?.inserts[1]["note"] == nil)
        try click("grid.set-null", in: gridView, width: 1050, height: 350)
        precondition(grid.gridEdit?.inserts[1]["note"] == GridInsertValue.null)
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "12-grid-insert-drafts.png")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("grid inserts refreshed") { grid.gridEdit == nil && grid.result.rows.count == 2 }
        let inserted = try pg.run("SELECT id, title, note FROM \(insertName) ORDER BY id").rows
        precondition(inserted == [["1", "database default", "note default"], ["2", "explicit title", nil]])
        precondition(grid.result.rows == inserted)

        try await selectGridCell(0, 2)
        grid.setGridValue("update to roll back")
        try click("grid.insert.add", in: gridView, width: 1050, height: 350)
        grid.setGridValue("insert to roll back")
        try click("grid.insert.add", in: gridView, width: 1050, height: 350)
        grid.setGridValue("explicit title")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("second insert violates unique constraint") { grid.gridEdit?.error?.contains("新增第 2 行失败") == true }
        precondition(grid.gridEdit?.inserts == [["title": .text("insert to roll back")], ["title": .text("explicit title")]])
        precondition(gridValue(0, 2) == "update to roll back")
        let afterInsertFailure = try pg.run("SELECT id, title, note FROM \(insertName) ORDER BY id").rows
        precondition(afterInsertFailure == inserted)
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "13-grid-insert-rollback.png")
        try click("grid.discard", in: gridView, width: 1050, height: 350)
        print("PASS AppKit PostgreSQL grid inserts: identity/defaults and explicit NULL committed; second insert UNIQUE failure rolled back both prior writes and preserved every draft")

        let crossPage = DatabaseObject(schema: name, name: "grid_cross_page", isView: false)
        let crossName = crossPage.qualifiedName
        _ = try pg.run("""
            CREATE TABLE \(crossName) (tenant integer, id integer, title text, PRIMARY KEY (tenant, id));
            INSERT INTO \(crossName) SELECT i / 100, i % 100, 'original' FROM generate_series(0, 204) AS i;
            """)
        try await grid.loadTablePage(crossPage)
        @MainActor func gridPage(_ page: Int, using control: String) async throws {
            try click(control, in: gridView, width: 1050, height: 350)
            try await waitForUI("grid cursor page \(page)") { grid.resultPage == page && !grid.busy }
        }
        try await selectGridCell(0, 2)
        grid.setGridValue("page one draft")
        try await gridPage(1, using: "results.next")
        precondition(grid.gridEdit?.active == nil && gridValue(0, 2) == nil)
        precondition(Array(grid.result.rows[0].prefix(2)) == ["1", "0"])
        try await selectGridCell(0, 2)
        grid.setGridValue("page two draft")
        let pageTwoCell = grid.gridCell(row: 0, column: 2)!
        try await gridPage(0, using: "results.previous")
        precondition(gridValue(0, 2) == "page one draft")
        try await gridPage(1, using: "results.next")
        precondition(gridValue(0, 2) == "page two draft")
        _ = try pgPeer.run("INSERT INTO \(crossName) VALUES (-1, 0, 'new first row'); DELETE FROM \(crossName) WHERE tenant = 0 AND id = 99")
        try await gridPage(0, using: "results.previous")
        precondition(gridValue(0, 2) == nil && gridValue(1, 2) == "page one draft")
        try await gridPage(1, using: "results.next")
        precondition(gridValue(0, 2) == "page two draft")
        _ = try pgPeer.run("UPDATE \(crossName) SET title = 'peer edit' WHERE tenant = 1 AND id = 0")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("cross-page grid rollback") { grid.gridEdit?.error?.contains("第 2 行发生冲突") == true }
        try await gridPage(0, using: "results.previous")
        precondition(gridValue(1, 2) == "page one draft" && grid.gridEdit?.value(at: pageTwoCell) == "page two draft")
        let afterPageConflict = try pg.run("SELECT title FROM \(crossName) WHERE tenant IN (0, 1) AND id = 0 ORDER BY tenant").rows
        precondition(afterPageConflict == [["original"], ["peer edit"]])
        try capture(gridView, width: 1050, height: 350, directory: directory, name: "14-grid-cross-page-rollback.png")
        try click("grid.discard", in: gridView, width: 1050, height: 350)
        try await selectGridCell(1, 2)
        grid.setGridValue("page one saved")
        try await gridPage(1, using: "results.next")
        try await selectGridCell(0, 2)
        grid.setGridValue("page two saved")
        try click("grid.commit", in: gridView, width: 1050, height: 350)
        try await waitForUI("cross-page grid save") { grid.gridEdit == nil && grid.resultPage == 0 }
        let savedAcrossPages = try pg.run("SELECT title FROM \(crossName) WHERE tenant IN (0, 1) AND id = 0 ORDER BY tenant").rows
        precondition(savedAcrossPages == [["page one saved"], ["page two saved"]])
        await grid.disconnectActiveConnection()
        print("PASS AppKit PostgreSQL cross-page grid: composite-key drafts survived both cursor directions and row shifts; conflict rolled back both pages; fresh batch committed both pages")

        let recordTable = DatabaseObject(schema: name, name: "record_form", isView: false)
        let recordName = recordTable.qualifiedName
        _ = try pg.run("""
            CREATE TABLE \(recordName) (tenant integer, id integer, title text NOT NULL, note text,
                                        computed text GENERATED ALWAYS AS (upper(title)) STORED, PRIMARY KEY (tenant, id));
            INSERT INTO \(recordName) VALUES (0, 1, 'first', 'keep'), (0, 2, 'second', 'clear');
            """)
        let form = WorkbenchState()
        _ = try await form.session.open(settings)
        form.updateConnectionLabel(settings.label)
        let formView = LiveResultsSnapshot(model: form)
        try await form.loadTablePage(recordTable)
        form.resultMode = .record
        try click("record.next", in: formView, width: 1050, height: 450)
        precondition(form.formRow == 1)
        try click("record.previous", in: formView, width: 1050, height: 450)
        precondition(form.formRow == 0)
        try click("record.next", in: formView, width: 1050, height: 450)
        try click("record.edit", in: formView, width: 1050, height: 450)
        try await waitForUI("form edit enabled") { form.gridEdit != nil && !form.busy }
        form.setFormValue("saved in form", column: 2)
        form.setFormValue(nil, column: 3)
        form.setFormValue("invalid generated edit", column: 4)
        form.setFormValue("7", column: 1)
        precondition(form.gridEdit?.changedCellCount == 2)
        try capture(formView, width: 1050, height: 450, directory: directory, name: "18-single-record-form.png")
        try click("record.commit", in: formView, width: 1050, height: 450)
        try await waitForUI("form save refreshed") { form.gridEdit == nil && form.result.rows[1][2] == "saved in form" }
        precondition(form.resultMode == .record && form.formRow == 1 && form.result.rows[1][4] == "SAVED IN FORM")
        let recordSQL = "SELECT title, note FROM \(recordName) ORDER BY tenant, id"
        let recordSaved = try pg.run(recordSQL).rows
        precondition(recordSaved == [["first", "keep"], ["saved in form", nil]])

        try click("record.edit", in: formView, width: 1050, height: 450)
        try await waitForUI("form conflict draft loaded") { form.gridEdit != nil && !form.busy }
        form.setFormValue("my title draft", column: 2)
        form.setFormValue("my note draft", column: 3)
        _ = try pgPeer.run("UPDATE \(recordName) SET note = 'peer note' WHERE (tenant, id) = (0, 2)")
        try click("record.commit", in: formView, width: 1050, height: 450)
        try await waitForUI("form detects peer change") { form.gridEdit?.error?.contains("发生冲突") == true }
        let rolledBackRecord = try pg.run(recordSQL).rows
        precondition(rolledBackRecord == [["first", "keep"], ["saved in form", "peer note"]])
        let draftTitle = form.gridCell(row: 1, column: 2).flatMap { form.gridEdit?.value(at: $0) }
        let draftNote = form.gridCell(row: 1, column: 3).flatMap { form.gridEdit?.value(at: $0) }
        precondition(draftTitle == "my title draft" && draftNote == "my note draft" && form.formRow == 1)
        precondition(form.feedback.kind == .error && form.status.hasPrefix("操作失败"))
        try capture(formView, width: 1050, height: 450, directory: directory, name: "19-single-record-conflict.png")
        try click("record.discard", in: formView, width: 1050, height: 450)
        precondition(form.gridEdit == nil && form.feedback.kind == .information)
        await form.disconnectActiveConnection()
        print("PASS AppKit PostgreSQL single-record form: row navigation, two-field save including NULL, read-only key/generated fields, refreshed record, and conflict rollback with both drafts retained")

        try await checkChart(sqlite, directory: directory)

        let batches = WorkbenchState()
        _ = try await batches.session.open(settings)
        batches.updateConnectionLabel(settings.label)
        let batchTabA = batches.activeQueryTab
        let batchView = LiveResultsSnapshot(model: batches)
        let batchCSV = directory.appendingPathComponent("multi-result-selected.csv")
        let batchWorkbench = WorkbenchView(model: batches, exportDestination: { _, _ in batchCSV })
        try await keyboardHost(batchWorkbench.queryMenu, width: 400, height: 100) { window, host in
            @MainActor func queryMenu() throws -> NSMenu {
                guard let control = descendant(in: host, matching: { (button: WorkbenchMenuButton.Control) in button.identifier?.rawValue == "查询" }),
                      let menu = control.commandMenu() else { throw DatabaseError(message: "Missing batch query menu") }
                return menu
            }
            let run = try keyEvent("\r", code: 36, in: window, modifiers: .command)
            let export = try keyEvent("e", code: 14, in: window, modifiers: [.command, .option])
            batches.sql = "SELECT 'first A' AS a; SELECT 'selected A' AS second_a; SELECT 1 AS empty_a WHERE false"
            let menuA = try queryMenu()
            precondition(menuA.performKeyEquivalent(with: run))
            try await waitForUI("tab A result sets") { batches.queryBatch?.results.count == 3 && !batches.busy }
            precondition(batches.result.rows == [["first A"]])
            try click("query.result.2", in: batchView, width: 1050, height: 350)
            precondition(batches.result.columns == ["empty_a"] && batches.result.rows.isEmpty)
            try click("query.result.1", in: batchView, width: 1050, height: 350)
            batches.newBlankQueryTab()
            let batchTabB = batches.activeQueryTab
            _ = try await batches.session.open(settings)
            batches.updateConnectionLabel(settings.label)
            batches.sql = "SELECT 'first B' AS b; SELECT 'second B' AS second_b"
            let menuB = try queryMenu()
            precondition(menuB.performKeyEquivalent(with: run))
            try await waitForUI("tab B result sets") { batches.queryBatch?.results.count == 2 && !batches.busy }
            batches.selectQueryTab(batchTabA)
            precondition(batches.queryResultIndex == 1 && batches.result.rows == [["selected A"]])
            try capture(batchView, width: 1050, height: 350, directory: directory, name: "15-query-multiple-results.png")
            let exportMenu = try queryMenu()
            precondition(exportMenu.performKeyEquivalent(with: export))
            let exported = try String(contentsOf: batchCSV, encoding: .utf8)
            precondition(exported == CSV.encode(batches.result) && exported.contains("second_a") && exported.contains("selected A"))
            precondition(!exported.contains("first A") && !exported.contains("first B"))
            batches.selectQueryTab(batchTabB)
            precondition(batches.queryResultIndex == 0 && batches.result.rows == [["first B"]])
        }
        await batches.closeQueryTab(batchTabA)
        await batches.disconnectActiveConnection()
        print("PASS AppKit PostgreSQL multi-result UI: empty result selectable, active result restored per tab, CSV contains only selected result")

        let commands = WorkbenchState()
        _ = try await commands.session.open(settings)
        commands.updateConnectionLabel(settings.label)
        let connectedTab = commands.activeQueryTab
        commands.newBlankQueryTab()
        let emptyTab = commands.activeQueryTab
        commands.selectQueryTab(connectedTab)
        commands.sql = "SELECT 42 AS shortcut_value"
        let context = WorkbenchView(model: commands).commandContext
        let queryMenu = WorkbenchMenuButton.Coordinator(context: context, commands: WorkbenchCommands.query)
        let connectionMenu = WorkbenchMenuButton.Coordinator(context: context, commands: WorkbenchCommands.connection)
        let sessionMenu = WorkbenchMenuButton.Coordinator(context: context, commands: WorkbenchCommands.session)
        try await keyboardHost(LiveResultsSnapshot(model: commands), width: 1050, height: 340) { window, _ in
            @MainActor func event(_ command: WorkbenchCommand, code: UInt16) throws -> NSEvent {
                try keyEvent(String(command.key), code: code, in: window, modifiers: command.appKitModifiers)
            }
            let run = try event(.run, code: 36)
            let export = try event(.export, code: 14)
            let next = try event(.nextTab, code: 30)
            let disconnect = try event(.disconnect, code: 2)
            let connect = try event(.connect, code: 37)
            precondition(queryMenu.menu().performKeyEquivalent(with: run))
            try await waitForUI("menu Run SQL shortcut") { commands.result.rows == [["42"]] && !commands.busy }
            let staleMenu = queryMenu.menu()
            precondition(staleMenu.items.first { $0.identifier?.rawValue == "export" }?.isEnabled == true)
            commands.tabToClose = emptyTab
            for (menu, key) in [(queryMenu.menu(), run), (queryMenu.menu(), export), (queryMenu.menu(), next),
                                (sessionMenu.menu(), disconnect), (connectionMenu.menu(), connect)] {
                precondition(menu.items.allSatisfy { !$0.isEnabled })
                _ = menu.performKeyEquivalent(with: key)
            }
            _ = staleMenu.performKeyEquivalent(with: export)
            precondition(commands.activeQueryTab == connectedTab && commands.result.rows == [["42"]] && commands.exportableResult == nil && !commands.busy && !commands.showPostgres)
            print("MENU confirmation: SQL, export, tab switch, connect and disconnect shortcuts blocked; stale menu cannot export")
            commands.dismissTabClose(restoreFocus: false)
            precondition(queryMenu.menu().performKeyEquivalent(with: next))
            precondition(commands.activeQueryTab == emptyTab)
            commands.selectQueryTab(connectedTab)
            precondition(sessionMenu.menu().performKeyEquivalent(with: disconnect))
            precondition(commands.busy && queryMenu.menu().items.allSatisfy { !$0.isEnabled })
            _ = queryMenu.menu().performKeyEquivalent(with: next)
            precondition(commands.activeQueryTab == connectedTab)
            try await waitForUI("menu disconnect shortcut") { commands.connectionLabel == nil && !commands.busy }
            let disconnectedQuery = queryMenu.menu()
            let disconnectedConnection = sessionMenu.menu()
            precondition(disconnectedQuery.items.filter { $0.identifier?.rawValue != "nextTab" }.allSatisfy { !$0.isEnabled })
            precondition(disconnectedConnection.items.first { $0.identifier?.rawValue == "disconnect" }?.isEnabled == false)
            _ = disconnectedQuery.performKeyEquivalent(with: run)
            _ = disconnectedQuery.performKeyEquivalent(with: export)
            _ = disconnectedConnection.performKeyEquivalent(with: disconnect)
            precondition(commands.connectionLabel == nil && commands.exportableResult == nil && !commands.busy)
            precondition(connectionMenu.menu().performKeyEquivalent(with: connect) && commands.showPostgres)
            print("MENU shortcuts: SQL ran, tab switched, disconnect cleared export, and connection management opened")
        }
        print("PASS AppKit menus: shortcut dispatch and enabled states follow the active connection and modal state")

        let windowA = WorkbenchState()
        let windowB = WorkbenchState()
        for (workspace, label) in [(windowA, "Window A"), (windowB, "Window B")] {
            _ = try await workspace.session.open(settings)
            workspace.updateConnectionLabel(label)
            workspace.sql = "SELECT '\(label)' AS window_marker, pg_backend_pid() AS backend"
        }
        let csvA = directory.appendingPathComponent("window-a.csv")
        let csvB = directory.appendingPathComponent("window-b.csv")
        var exportsA = 0
        var exportsB = 0
        let viewA = WorkbenchView(model: windowA, exportDestination: { _, _ in exportsA += 1; return csvA })
        let viewB = WorkbenchView(model: windowB, exportDestination: { _, _ in exportsB += 1; return csvB })
        let toolbar = viewA.toolbarActions.padding(10).background(Color(nsColor: .windowBackgroundColor))
        try await keyboardHost(toolbar, width: 355, height: 52) { _, host in
            for label in ["连接", "查询"] {
                guard let button = descendant(in: host, matching: { (button: WorkbenchMenuButton.Control) in button.identifier?.rawValue == label }) else {
                    throw DatabaseError(message: "Missing toolbar control: \(label)")
                }
                precondition(button.image != nil && button.imagePosition == .imageOnly && !button.isBordered && button.toolTip == label)
            }
        }
        try capture(toolbar, width: 355, height: 52, directory: directory, name: "21-unified-toolbar.png")
        print("PASS AppKit workspace toolbar: icon-only connection/query menus retain labels and tooltips")
        let menusA = HStack { viewA.queryMenu; WorkbenchMenuButton(label: "会话", icon: "link", commands: WorkbenchCommands.session, context: viewA.commandContext) }
        let menusB = HStack { viewB.queryMenu; WorkbenchMenuButton(label: "会话", icon: "link", commands: WorkbenchCommands.session, context: viewB.commandContext) }
        try await keyboardHost(menusA, width: 400, height: 100) { hostWindowA, hostA in
            try await keyboardHost(menusB, width: 400, height: 100) { hostWindowB, hostB in
                @MainActor func menu(in host: NSView, _ title: String) throws -> NSMenu {
                    guard let control = descendant(in: host, matching: { (button: WorkbenchMenuButton.Control) in button.identifier?.rawValue == title }),
                          let menu = control.commandMenu() else { throw DatabaseError(message: "Missing window menu: \(title)") }
                    return menu
                }
                let runA = try keyEvent("\r", code: 36, in: hostWindowA, modifiers: .command)
                let runB = try keyEvent("\r", code: 36, in: hostWindowB, modifiers: .command)
                let exportA = try keyEvent("e", code: 14, in: hostWindowA, modifiers: [.command, .option])
                let exportB = try keyEvent("e", code: 14, in: hostWindowB, modifiers: [.command, .option])
                let disconnectA = try keyEvent("d", code: 2, in: hostWindowA, modifiers: [.command, .option])
                let disconnectB = try keyEvent("d", code: 2, in: hostWindowB, modifiers: [.command, .option])
                let queryA = try menu(in: hostA, "查询")
                let queryB = try menu(in: hostB, "查询")
                precondition(!queryB.performKeyEquivalent(with: runA) && !queryA.performKeyEquivalent(with: runB))
                precondition(queryA.performKeyEquivalent(with: runA))
                try await waitForUI("window A query") { windowA.result.rows.first?.first == "Window A" && !windowA.busy }
                precondition(windowB.result.rows.isEmpty)
                precondition(queryB.performKeyEquivalent(with: runB))
                try await waitForUI("window B query") { windowB.result.rows.first?.first == "Window B" && !windowB.busy }
                let pidA = windowA.result.rows[0][1]
                let pidB = windowB.result.rows[0][1]
                precondition(pidA != nil && pidB != nil && pidA != pidB)

                let exportMenuA = try menu(in: hostA, "查询")
                let exportMenuB = try menu(in: hostB, "查询")
                precondition(!exportMenuA.performKeyEquivalent(with: exportB) && !exportMenuB.performKeyEquivalent(with: exportA))
                precondition(exportMenuA.performKeyEquivalent(with: exportA))
                precondition(exportsA == 1 && exportsB == 0 && !FileManager.default.fileExists(atPath: csvB.path))
                windowA.tabToClose = windowA.activeQueryTab
                _ = exportMenuA.performKeyEquivalent(with: runA)
                _ = exportMenuA.performKeyEquivalent(with: exportA)
                let connectionA = try menu(in: hostA, "会话")
                _ = connectionA.performKeyEquivalent(with: disconnectA)
                precondition(!windowA.busy && exportsA == 1 && windowA.connectionLabel == "Window A")
                precondition(exportMenuB.performKeyEquivalent(with: exportB))
                let rowsA = try CSV.decode(String(contentsOf: csvA, encoding: .utf8))
                let rowsB = try CSV.decode(String(contentsOf: csvB, encoding: .utf8))
                precondition(rowsA == [["window_marker", "backend"], ["Window A", pidA!]])
                precondition(rowsB == [["window_marker", "backend"], ["Window B", pidB!]] && exportsB == 1)
                print("WINDOW export: A backend \(pidA!), B backend \(pidB!); CSV contents isolated while A confirmation is open")

                let connectionB = try menu(in: hostB, "会话")
                precondition(!connectionB.performKeyEquivalent(with: disconnectA))
                precondition(connectionB.performKeyEquivalent(with: disconnectB))
                try await waitForUI("window B disconnect") { windowB.connectionLabel == nil && !windowB.busy }
                _ = exportMenuB.performKeyEquivalent(with: exportB)
                precondition(exportsB == 1 && windowB.exportableResult == nil && windowA.connectionLabel == "Window A")
                windowA.dismissTabClose(restoreFocus: false)
                let surviving = try await windowA.session.run("SELECT pg_backend_pid()")
                precondition(surviving.rows == [[pidA]])
                print("WINDOW disconnect: B cleared its result and export; A kept its original PostgreSQL backend")
            }
        }
        await windowA.disconnectActiveConnection()
        print("PASS AppKit two-window routing: window-targeted SQL, actual CSV exports, disconnect and modal isolation")
    }
    let backend = try await session.run("SELECT pg_backend_pid()")
    let probe = try await session.testPostgresConnection(settings)
    precondition(probe == "postgres · postgres")
    var invalidSettings = settings
    invalidSettings.password = UUID().uuidString
    do {
        _ = try await session.testPostgresConnection(invalidSettings)
        fatalError("Connection test must reject an invalid password")
    } catch let error as DatabaseError {
        precondition(error.message.contains("password authentication failed"), error.message)
    }
    let unchangedBackend = try await session.run("SELECT pg_backend_pid()")
    precondition(unchangedBackend.rows == backend.rows)
    print("PASS PostgreSQL connection test: valid credentials accepted, invalid credentials rejected, active backend unchanged")
    let retry = WorkbenchState()
    retry.objects = try await retry.session.open(settings)
    let priorDestination = BatchDestination(postgres: settings)
    retry.batchDestination = priorDestination
    retry.updateConnectionLabel(settings.label)
    retry.result = try await retry.session.run("SELECT 'existing result' AS marker, pg_backend_pid()")
    let priorRows = retry.result.rows
    let priorObjects = retry.objects
    retry.showPostgres = true
    retry.postgres = invalidSettings
    await retry.connectPostgresDraft()
    precondition(retry.showPostgres && !retry.busy && retry.postgres == invalidSettings)
    precondition(retry.postgresTestFailed && retry.postgresTestMessage?.contains("password authentication failed") == true)
    precondition(retry.result.rows == priorRows && retry.objects == priorObjects && retry.batchDestination == priorDestination)
    let originalSession = try await retry.session.run("SELECT pg_backend_pid()")
    precondition(originalSession.rows == [[priorRows[0][1]]])
    retry.postgres.password = settings.password
    await retry.connectPostgresDraft()
    let replacementSession = try await retry.session.run("SELECT pg_backend_pid()")
    precondition(replacementSession.rows != originalSession.rows && !retry.busy)
    precondition(!retry.showPostgres && retry.postgres.password.isEmpty && retry.postgresTestMessage == nil)
    precondition(retry.connectionLabel == settings.label && retry.batchDestination == priorDestination && retry.exportableResult == nil && retry.result.columns.isEmpty)
    await retry.disconnectActiveConnection()
    print("PASS PostgreSQL connection retry: failure kept the form, draft, result and backend; corrected retry replaced the session and cleared the old result")
    let suite = "local.opennavi.profile-test.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Cannot isolate profile defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let legacyData = try JSONSerialization.data(withJSONObject: [["host": settings.host, "port": settings.port,
        "database": settings.database, "user": settings.user, "sslMode": settings.sslMode]])
    defaults.set(legacyData, forKey: "postgresProfiles")
    let profiles = WorkbenchState(profileDefaults: defaults)
    profiles.loadProfiles()
    let legacyProfile = profiles.postgresProfiles[0]
    precondition(legacyProfile.profileName == nil && legacyProfile.profileDisplayName == settings.label)
    precondition(legacyProfile.endpointID == settings.endpointID && legacyProfile.profileIdentifier != nil && legacyProfile.password.isEmpty)
    profiles.profileGroupFilter = .ungrouped
    precondition(legacyProfile.profileGroup == nil && profiles.visiblePostgresProfiles == [legacyProfile])
    _ = try await profiles.session.open(settings)
    profiles.updateConnectionLabel(settings.label)
    profiles.result = try await profiles.session.run("SELECT 'active preview', pg_backend_pid()")
    let previewRows = profiles.result.rows
    profiles.showPostgres = true
    profiles.postgres = legacyProfile
    let secret = "never-persist-\(UUID().uuidString)"
    profiles.postgres.password = secret
    profiles.postgres.profileName = "  Staging  "
    profiles.postgres.profileGroup = "  QA  "
    profiles.savePostgresDraft()
    precondition(!profiles.postgresTestFailed && profiles.postgresProfiles.count == 1 && profiles.showPostgres)
    precondition(profiles.postgresProfiles[0].profileID == legacyProfile.profileID && profiles.postgresProfiles[0].profileName == "Staging")
    precondition(profiles.postgres.profileGroup == "QA" && profiles.visiblePostgresProfiles.isEmpty)
    profiles.postgres.profileName = "Renamed staging"
    profiles.savePostgresDraft()
    var secondProfile = settings
    secondProfile.profileName = "Another profile, same endpoint"
    secondProfile.profileGroup = "Production"
    secondProfile.password = secret
    profiles.postgres = secondProfile
    profiles.savePostgresDraft()
    let reloaded = WorkbenchState(profileDefaults: defaults)
    reloaded.loadProfiles()
    precondition(reloaded.postgresProfiles.count == 2 && reloaded.postgresProfiles.allSatisfy { $0.password.isEmpty })
    precondition(reloaded.postgresProfiles.first { $0.profileID == legacyProfile.profileID }?.profileName == "Renamed staging")
    precondition(reloaded.postgresProfiles.allSatisfy { $0.endpointID == settings.endpointID })
    precondition(Set(reloaded.postgresProfileGroups) == ["Production", "QA"])
    let secondSaved = profiles.postgres
    profiles.profileGroupFilter = .named("QA")
    precondition(profiles.visiblePostgresProfiles.map(\.profileID) == [legacyProfile.profileID] && profiles.postgres == secondSaved)
    profiles.profileGroupFilter = .named("Production")
    precondition(profiles.visiblePostgresProfiles.map(\.profileID) == [secondSaved.profileID])
    let storedJSON = String(decoding: defaults.data(forKey: "postgresProfiles")!, as: UTF8.self)
    precondition(!storedJSON.contains(secret) && !storedJSON.contains("\"password\""))
    profiles.postgres.port = "invalid"
    profiles.savePostgresDraft()
    precondition(profiles.postgresTestFailed && String(decoding: defaults.data(forKey: "postgresProfiles")!, as: UTF8.self) == storedJSON)
    let stillActive = try await profiles.session.run("SELECT pg_backend_pid()")
    precondition(stillActive.rows == [[previewRows[0][1]]] && profiles.result.rows == previewRows && profiles.connectionLabel == settings.label)

    let profileTabA = profiles.activeQueryTab
    profiles.showPostgres = false
    profiles.newBlankQueryTab()
    let profileTabB = profiles.activeQueryTab
    _ = try await profiles.session.open(settings)
    profiles.updateConnectionLabel(settings.label)
    profiles.result = try await profiles.session.run("SELECT 'second preview', pg_backend_pid()")
    let secondPreview = profiles.result.rows
    precondition(secondPreview[0][1] != previewRows[0][1])
    profiles.profileGroupFilter = .named("QA")
    var movedProfile = profiles.visiblePostgresProfiles[0]
    movedProfile.profileGroup = "Production"
    let moved = try profiles.saveProfile(movedProfile)
    precondition(moved.profileID == legacyProfile.profileID && profiles.profileGroupFilter == .all)
    profiles.profileGroupFilter = .named("Production")
    precondition(profiles.visiblePostgresProfiles.count == 2 && profiles.result.rows == secondPreview)
    movedProfile.profileGroup = "  "
    let ungrouped = try profiles.saveProfile(movedProfile)
    profiles.profileGroupFilter = .ungrouped
    precondition(ungrouped.profileGroup == nil && profiles.visiblePostgresProfiles.map(\.profileID) == [legacyProfile.profileID])
    profiles.selectQueryTab(profileTabA)
    let backendAfterMoveA = try await profiles.session.run("SELECT pg_backend_pid()")
    precondition(backendAfterMoveA.rows == [[previewRows[0][1]]] && profiles.result.rows == previewRows)
    profiles.selectQueryTab(profileTabB)
    let backendAfterMoveB = try await profiles.session.run("SELECT pg_backend_pid()")
    precondition(backendAfterMoveB.rows == [[secondPreview[0][1]]] && profiles.result.rows == secondPreview)
    var unnamed = settings
    unnamed.profileGroup = "Production"
    let firstUnnamed = try profiles.saveProfile(unnamed)
    unnamed.profileGroup = "QA"
    let secondUnnamed = try profiles.saveProfile(unnamed)
    precondition(firstUnnamed.profileID != secondUnnamed.profileID)

    let archives = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: archives) }
    let archive = archives.appendingPathComponent("connections.json")
    let sourceProfiles = profiles.postgresProfiles
    let exportedCount = try profiles.exportProfiles(to: archive)
    let exportedText = try String(contentsOf: archive, encoding: .utf8)
    precondition(exportedCount == 4 && exportedText.contains("Production") && exportedText.contains("QA"))
    precondition(!exportedText.contains("\"password\"") && !exportedText.contains(secret))

    let archiveSuite = "local.opennavi.archive-test.\(UUID().uuidString)"
    guard let archiveDefaults = UserDefaults(suiteName: archiveSuite) else { fatalError("Cannot isolate archive defaults") }
    defer { archiveDefaults.removePersistentDomain(forName: archiveSuite) }
    let archiveTarget = WorkbenchState(profileDefaults: archiveDefaults)
    let imported = try archiveTarget.importProfiles(from: archive)
    precondition(imported.added == 4 && imported.skipped == 0 && archiveTarget.postgresProfiles == sourceProfiles)
    archiveTarget.profileGroupFilter = .named("QA")
    precondition(archiveTarget.visiblePostgresProfiles.map(\.profileID) == [secondUnnamed.profileID])

    var local = profiles.postgresProfiles.first { $0.profileID == legacyProfile.profileID }!
    local.profileName = "Local version wins"
    _ = try profiles.saveProfile(local)
    let currentDraft = profiles.postgres
    let alreadyPresent = try profiles.importProfiles(from: archive)
    precondition(alreadyPresent.added == 0 && alreadyPresent.skipped == 4 && profiles.postgres == currentDraft)
    precondition(profiles.postgresProfiles.first { $0.profileID == legacyProfile.profileID }?.profileName == "Local version wins")

    let legacyArchive = archives.appendingPathComponent("legacy.json")
    let validLegacy = ["host": settings.host, "port": settings.port, "database": settings.database,
                       "user": settings.user, "sslMode": settings.sslMode, "password": secret]
    let legacyBytes = try JSONSerialization.data(withJSONObject: [validLegacy])
    try legacyBytes.write(to: legacyArchive)
    let legacyImported = try profiles.importProfiles(from: legacyArchive)
    precondition(legacyImported.added == 1 && legacyImported.skipped == 0)
    precondition(profiles.visiblePostgresProfiles.contains { $0.profileName == nil && $0.password.isEmpty && $0.profileIdentifier != nil })
    let legacyRepeated = try profiles.importProfiles(from: legacyArchive)
    precondition(legacyRepeated.added == 0 && legacyRepeated.skipped == 1)

    let beforeInvalid = defaults.data(forKey: "postgresProfiles")
    var invalid = validLegacy
    invalid["port"] = "invalid"
    var validNew = validLegacy
    validNew["profileName"] = "must not import"
    try JSONSerialization.data(withJSONObject: [validNew, invalid]).write(to: legacyArchive)
    do {
        _ = try profiles.importProfiles(from: legacyArchive)
        fatalError("Invalid archive must not import any profiles")
    } catch let error as DatabaseError {
        precondition(error.message.contains("第 2 项配置无效"))
    }
    precondition(defaults.data(forKey: "postgresProfiles") == beforeInvalid && profiles.postgres == currentDraft)
    precondition(!String(decoding: beforeInvalid!, as: UTF8.self).contains(secret))
    let afterImportB = try await profiles.session.run("SELECT pg_backend_pid()")
    precondition(afterImportB.rows == [[secondPreview[0][1]]] && profiles.result.rows == secondPreview)
    profiles.selectQueryTab(profileTabA)
    let afterImportA = try await profiles.session.run("SELECT pg_backend_pid()")
    precondition(afterImportA.rows == [[previewRows[0][1]]] && profiles.result.rows == previewRows)
    profiles.selectQueryTab(profileTabB)
    await profiles.closeQueryTab(profileTabA)
    await profiles.disconnectActiveConnection()
    print("PASS PostgreSQL named profiles: legacy migration, stable rename, same-endpoint profiles, password-free storage and active session preserved")
    print("PASS PostgreSQL profile groups: legacy ungrouped, persisted group filters, stable ID on move, independent same-endpoint groups, and two unchanged session PIDs/results")
    print("PASS PostgreSQL profile archive: password-free grouped round-trip, legacy JSON, duplicate IDs, invalid import leaves defaults intact, and two unchanged session PIDs/results")
    let pid = Int(backend.rows[0][0]!)!
    await session.disconnect()
    do {
        _ = try await session.run("SELECT 1")
        fatalError("Disconnected session must reject SQL")
    } catch let error as DatabaseError {
        precondition(error.message == "请先打开数据库。")
    }
    do {
        _ = try await session.runBatch(UUID())
        fatalError("Disconnected session must reject bound jobs")
    } catch let error as DatabaseError {
        precondition(error.message == "请打开作业绑定的数据库。")
    }
    var closed = false
    for _ in 0..<40 {
        let active = try pg.run("SELECT pid FROM pg_stat_activity WHERE pid = \(pid)")
        if active.rows.isEmpty { closed = true; break }
        try await Task.sleep(for: .milliseconds(50))
    }
    precondition(closed, "Disconnected PostgreSQL backend is still active")
    print("PASS PostgreSQL disconnect: backend closed; SQL and bound jobs rejected")

    let workspace = WorkbenchState()
    workspace.objects = try await workspace.session.open(settings)
    workspace.updateConnectionLabel(settings.label)
    let firstTab = workspace.activeQueryTab
    workspace.sql = "SELECT generate_series(1, 250) AS first_tab"
    workspace.result = try await workspace.session.run(workspace.sql)
    workspace.resultFilter = "2"
    workspace.resultPage = 1
    workspace.newBlankQueryTab()
    let secondTab = workspace.activeQueryTab
    precondition(firstTab != secondTab && workspace.exportableResult == nil && workspace.resultFilter.isEmpty && workspace.resultPage == 0)
    precondition(workspace.connectionLabel == nil && workspace.objects.isEmpty)
    var secondSettings = settings
    let secondDatabaseName = name + "_tab"
    _ = try pg.run("CREATE DATABASE \(secondDatabaseName)")
    defer { _ = try? pg.run("DROP DATABASE \(secondDatabaseName) WITH (FORCE)") }
    secondSettings.database = secondDatabaseName
    workspace.objects = try await workspace.session.open(secondSettings)
    workspace.updateConnectionLabel(secondSettings.label)
    workspace.sql = "SELECT current_database() AS second_tab"
    workspace.result = try await workspace.session.run(workspace.sql)
    workspace.resultFilter = "_tab"
    workspace.busy = true
    workspace.selectQueryTab(firstTab)
    precondition(workspace.activeQueryTab == secondTab && workspace.exportableResult == nil)
    workspace.busy = false
    workspace.selectQueryTab(firstTab)
    precondition(workspace.exportableResult?.columns == ["first_tab"] && workspace.exportableResult?.rows.count == 250)
    precondition(workspace.resultFilter == "2" && workspace.resultPage == 1)
    workspace.selectQueryTab(secondTab)
    precondition(workspace.exportableResult?.rows == [[secondDatabaseName]] && workspace.resultFilter == "_tab" && workspace.resultPage == 0)

    _ = try await workspace.session.open(secondSettings)
    workspace.updateConnectionLabel(secondSettings.label)
    workspace.selectQueryTab(firstTab)
    precondition(workspace.exportableResult?.rows.count == 250 && workspace.resultFilter == "2" && workspace.resultPage == 1)
    let firstDatabase = try await workspace.session.run("SELECT current_database()")
    precondition(firstDatabase.rows == [["postgres"]] && workspace.objects.contains(object))
    workspace.selectQueryTab(secondTab)
    precondition(workspace.exportableResult == nil && workspace.sql.contains("second_tab"))
    workspace.result = try await workspace.session.run(workspace.sql)
    workspace.selectQueryTab(firstTab)
    await workspace.disconnectActiveConnection()
    precondition(workspace.exportableResult == nil && workspace.objects.isEmpty)
    do {
        _ = try await workspace.session.run("SELECT 1")
        fatalError("Disconnected query tab must reject SQL")
    } catch let error as DatabaseError {
        precondition(error.message == "请先打开数据库。")
    }
    workspace.selectQueryTab(secondTab)
    let secondDatabase = try await workspace.session.run("SELECT current_database()")
    precondition(secondDatabase.rows == [[secondDatabaseName]] && workspace.exportableResult?.rows == [[secondDatabaseName]])
    print("PASS PostgreSQL query tabs: independent sessions, results, filters and exports; reconnect and disconnect isolated to the active tab")
    workspace.selectQueryTab(firstTab)
    _ = try await workspace.session.open(settings)
    workspace.updateConnectionLabel(settings.label)
    let closingBackend = try await workspace.session.run("SELECT pg_backend_pid()")
    let closingPID = Int(closingBackend.rows[0][0]!)!
    workspace.selectQueryTab(secondTab)
    let survivingBackend = try await workspace.session.run("SELECT pg_backend_pid()")
    precondition(workspace.connectionName(for: firstTab) == settings.label)
    await workspace.closeQueryTab(firstTab)
    precondition(workspace.queryTabs == [secondTab] && workspace.activeQueryTab == secondTab)
    let stillConnected = try await workspace.session.run("SELECT pg_backend_pid()")
    precondition(stillConnected.rows == survivingBackend.rows && workspace.exportableResult?.rows == [[secondDatabaseName]])
    for _ in 0..<40 {
        let active = try pg.run("SELECT pid FROM pg_stat_activity WHERE pid = \(closingPID)")
        if active.rows.isEmpty { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    let closedBackground = try pg.run("SELECT pid FROM pg_stat_activity WHERE pid = \(closingPID)")
    precondition(closedBackground.rows.isEmpty)
    await workspace.closeQueryTab(secondTab)
    precondition(workspace.queryTabs.count == 1 && workspace.activeQueryTab != secondTab && workspace.exportableResult == nil)
    let survivingPID = Int(survivingBackend.rows[0][0]!)!
    var tabsClosed = false
    for _ in 0..<40 {
        let active = try pg.run("SELECT pid FROM pg_stat_activity WHERE pid IN (\(closingPID), \(survivingPID))")
        if active.rows.isEmpty { tabsClosed = true; break }
        try await Task.sleep(for: .milliseconds(50))
    }
    precondition(tabsClosed, "Closed query tabs still have live PostgreSQL backends")
    print("PASS PostgreSQL tab close: background tab released; active backend and export preserved; last tab released and replaced")

    let sourceDB = name + "_s"
    let targetDB = name + "_t"
    _ = try pg.run("CREATE DATABASE \(sourceDB)")
    defer { _ = try? pg.run("DROP DATABASE \(sourceDB) WITH (FORCE)") }
    _ = try pg.run("CREATE DATABASE \(targetDB)")
    defer { _ = try? pg.run("DROP DATABASE \(targetDB) WITH (FORCE)") }
    var sourceSettings = settings
    sourceSettings.database = sourceDB
    var targetSettings = settings
    targetSettings.database = targetDB
    let pgSource = try Postgres(settings: sourceSettings)
    let pgTarget = try Postgres(settings: targetSettings)
    _ = try pgSource.run("""
        CREATE SCHEMA origin;
        CREATE TABLE origin.items (id integer, tenant integer, label text DEFAULT 'new' NOT NULL, score bigint DEFAULT 7,
                                   CONSTRAINT items_pkey PRIMARY KEY(tenant,id));
        CREATE UNIQUE INDEX lookup ON origin.items (label) INCLUDE (score) WHERE score > 0;
        CREATE TABLE origin.added (id integer PRIMARY KEY, note text);
        CREATE INDEX added_index ON origin.added (note);
        """)
    _ = try pgTarget.run("""
        CREATE SCHEMA destination;
        CREATE TABLE destination.items (id integer, tenant integer NOT NULL, label text, score integer DEFAULT 1,
                                        CONSTRAINT items_pkey PRIMARY KEY(id));
        CREATE INDEX lookup ON destination.items (score);
        INSERT INTO destination.items VALUES (1,1,'keep',42);
        """)
    let pgStructure = try pgSource.structureSnapshot(schema: "origin")
    let pgDifference = try StructureComparison.compare(source: pgStructure, target: pgTarget.structureSnapshot(schema: "destination"))
    precondition(pgDifference.contains { $0.title == "主键变更" && $0.steps.count == 2 })
    precondition(pgDifference.contains { $0.title == "修改列 · score" && !$0.steps.isEmpty })
    precondition(pgDifference.contains { $0.title == "修改索引 · lookup" && $0.steps.count == 2 })
    let pgDDL = StructureComparison.preview(pgDifference, selected: Set(pgDifference.map(\.id)))
    precondition(pgDDL.contains("ON \"destination\".\"items\"") && !pgDDL.contains("\"origin\""), pgDDL)
    _ = try pgTarget.run(pgDDL)
    let pgRemaining = try StructureComparison.compare(source: pgStructure, target: pgTarget.structureSnapshot(schema: "destination"))
    precondition(pgRemaining.isEmpty, "\(pgRemaining.map(\.title))")
    let pgKept = try pgTarget.run("SELECT label, score FROM destination.items")
    precondition(pgKept.rows == [["keep", "42"]])
    print("PASS PostgreSQL structure: two databases and different schemas; tables, column type/default/nullability, composite PK, partial INCLUDE index; DDL reapplied and comparison clean")
    let pgSourceSync = DatabaseObject(schema: "origin", name: "sync_items", isView: false)
    let pgTargetSync = DatabaseObject(schema: "destination", name: "sync_items", isView: false)
    let targetPeer = try Postgres(settings: targetSettings)
    try checkSynchronization("PostgreSQL", source: pgSourceSync, target: pgTargetSync,
                             sourceSQL: { try pgSource.run($0) }, targetSQL: { try pgTarget.run($0) },
                             competingSQL: { try targetPeer.run($0) }, sourceSnapshot: { try pgSource.dataSnapshot(pgSourceSync) },
                             targetSnapshot: { try pgTarget.dataSnapshot(pgTargetSync) }, apply: { try pgTarget.synchronize($0, selected: $1) })
    try checkBatch("PostgreSQL", directory: sqliteFolder.appendingPathComponent("pg-batches"), destination: BatchDestination(postgres: targetSettings),
                   schema: "destination", admin: { try pgTarget.run($0) }, connect: { .postgres(try Postgres(settings: targetSettings)) })
}
SWIFT
MYSQL_PREFIX=${MYSQL_PREFIX:-$(brew --prefix mysql-client)}
swiftc -D WORKBENCH_DATABASE_TEST -I Sources/CLibPQ -I Sources/CLibMySQL -Xcc "-I$LIBPQ_PREFIX/include" -Xcc "-I$MYSQL_PREFIX/include/mysql" -L "$LIBPQ_PREFIX/lib" -L "$MYSQL_PREFIX/lib" -Xlinker -rpath -Xlinker "$LIBPQ_PREFIX/lib" -Xlinker -rpath -Xlinker "$MYSQL_PREFIX/lib" -lsqlite3 -lmysqlclient \
    Sources/OpenNavi/*.swift "$tmp/main.swift" -o "$tmp/check"
if [ -n "${OPENNAVI_SECOND_CHECK:-}" ] && [ -n "${OPENNAVI_CHART_CHECK:-}" ]; then
    "$tmp/check" "$tmp/workbench.sqlite" -OpenNavi.language en
    OPENNAVI_CHART_CHECK="$OPENNAVI_SECOND_CHECK" "$tmp/check" "$tmp/second.sqlite" -OpenNavi.language zh
else
    "$tmp/check" "$tmp/workbench.sqlite" -OpenNavi.language zh
fi
