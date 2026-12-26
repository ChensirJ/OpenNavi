#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
LIBPQ_PREFIX=${LIBPQ_PREFIX:-$(brew --prefix libpq)}
MYSQL_PREFIX=${MYSQL_PREFIX:-$(brew --prefix mysql-client)}
tmp=$(mktemp -d)
trap 'find "$tmp" -depth -delete' EXIT

cat > "$tmp/main.swift" <<'SWIFT'
import Foundation


@main
enum NavicatFeatureVerify {
    static func main() async {
        do {
            try await verifySQLite()
            if let mysqlPass = ProcessInfo.processInfo.environment["OPENNAVI_TEST_MYSQL_PASSWORD"], !mysqlPass.isEmpty {
                try await verifyMySQL(port: ProcessInfo.processInfo.environment["OPENNAVI_TEST_MYSQL_PORT"] ?? "13306",
                                      password: mysqlPass)
            }
            if let pgPass = ProcessInfo.processInfo.environment["WORKBENCH_TEST_PGPASSWORD"], !pgPass.isEmpty {
                try await verifyPostgres(port: ProcessInfo.processInfo.environment["WORKBENCH_TEST_PGPORT"] ?? "15432",
                                         password: pgPass)
            }
            if let redisPort = ProcessInfo.processInfo.environment["OPENNAVI_TEST_REDIS_PORT"], !redisPort.isEmpty {
                try verifyRedis(port: redisPort)
            }
            print("ALL NAVICAT FEATURE CHECKS PASSED")
        } catch {
            fputs("FAILED: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func verifySQLite() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opennavi-navicat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("test.sqlite")
        let session = Session()
        _ = try await session.open(dbURL, create: true)

        // 1. TableDesigner CREATE TABLE
        var designer = TableDesignerState.newTable(engine: .sqlite, defaultSchema: nil)
        designer.tableName = "departments"
        designer.columns = [
            TableDesignColumn(name: "id", dataType: "INTEGER", notNull: true, primaryKey: true, autoIncrement: true),
            TableDesignColumn(name: "name", dataType: "TEXT", notNull: true)
        ]
        _ = try await session.run(designer.generateDDL())
        _ = try await session.run("""
            CREATE TABLE employees (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                dept_id INTEGER NOT NULL REFERENCES departments(id),
                name TEXT NOT NULL,
                email TEXT,
                created_at TEXT
            );
            CREATE INDEX idx_emp_dept ON employees(dept_id);
            CREATE TRIGGER trg_emp_after AFTER INSERT ON employees BEGIN SELECT 1; END;
            INSERT INTO departments (name) VALUES ('Engineering'), ('Design');
            """)

        // 2. DDL & ER Model & Extra Objects
        let empObj = DatabaseObject(schema: "main", name: "employees", isView: false)
        let ddl = try await session.tableDDL(empObj)
        precondition(ddl.contains("CREATE TABLE") && ddl.contains("idx_emp_dept"))

        let er = try await session.erModel(title: "test.sqlite")
        precondition(er.tables.count == 2 && er.relations.count == 1)

        let extras = await session.extraObjects()
        precondition(extras.contains { $0.kind == .index && $0.name == "idx_emp_dept" })
        precondition(extras.contains { $0.kind == .trigger && $0.name == "trg_emp_after" })

        // 3. Data Generator
        let designCols = try await session.designColumns(for: empObj)
        var configs = designCols.map(ColumnGeneratorConfig.smartDefault(for:))
        if let idx = configs.firstIndex(where: { $0.columnName == "dept_id" }) {
            configs[idx].rule = .constant
            configs[idx].parameter = "1"
        }
        let gen = DataGeneratorEngine.generateRows(configs: configs, count: 20)
        let insertSQL = DataGeneratorEngine.buildInsertSQL(table: empObj, engine: .sqlite, columns: gen.columns, rows: gen.rows)
        _ = try await session.run(insertSQL)
        let countRes = try await session.run("SELECT COUNT(*) FROM employees")
        precondition(countRes.rows.first?[0] == "20")

        // 4. Server Monitor & Maintenance & Explain
        let monitor = try await session.serverMonitorSnapshot(title: "test.sqlite")
        precondition(!monitor.metrics.isEmpty && monitor.processes.count == 2)
        let integrity = try await session.sqliteMaintain("PRAGMA integrity_check")
        precondition(integrity.contains("ok"))
        let plan = try await session.explain("SELECT * FROM employees WHERE dept_id = 1")
        precondition(!plan.rows.isEmpty)

        // 5. Multi-format Export & Dump SQL
        let queryRes = try await session.run("SELECT id, name, email FROM employees LIMIT 5")
        precondition(ResultExporter.encode(queryRes, format: .json).contains("\"email\""))
        precondition(ResultExporter.encode(queryRes, format: .sqlInsert, tableName: "employees").contains("INSERT INTO"))
        precondition(ResultExporter.encode(queryRes, format: .markdown).contains("| id |"))
        let dump = try await session.dumpSQL(objects: [empObj], includeData: true)
        precondition(dump.contains("CREATE TABLE") && dump.contains("INSERT INTO"))

        // 6. SQLite TableDesigner safe table rebuild (modify column type/notNull)
        var editDesigner = TableDesignerState.editTable(engine: .sqlite, object: empObj, columns: designCols)
        if let emailIdx = editDesigner.columns.firstIndex(where: { $0.name == "email" }) {
            editDesigner.columns[emailIdx].dataType = "VARCHAR(255)"
            editDesigner.columns[emailIdx].notNull = true
        }
        let rebuildDDL = editDesigner.generateDDL()
        precondition(rebuildDDL.contains("__opennavi_rebuild_") && rebuildDDL.contains("RENAME TO"))
        _ = try await session.run(rebuildDDL)
        let afterRebuild = try await session.run("SELECT COUNT(*) FROM employees")
        precondition(afterRebuild.rows.first?[0] == "20")

        print("PASS SQLite Navicat features: TableDesigner(+SafeRebuild), DDL, ER(FK), ExtraObjects, DataGenerator(20 rows), Monitor, EXPLAIN, MultiExport, DumpSQL")
    }

    static func verifyMySQL(port: String, password: String) async throws {
        var settings = MySQLSettings(host: "127.0.0.1", port: port, database: "opennavi", user: "root", password: password)
        settings.profileColor = .green
        let session = Session()
        _ = try await session.open(settings)

        let suffix = UUID().uuidString.prefix(6).lowercased()
        let deptTbl = "nav_dept_\(suffix)"
        let empTbl = "nav_emp_\(suffix)"
        let dbA = "opennavi_cmp_a_\(suffix)"
        let dbB = "opennavi_cmp_b_\(suffix)"
        defer {
            Task {
                _ = try? await session.run("DROP TABLE IF EXISTS `\(empTbl)`; DROP TABLE IF EXISTS `\(deptTbl)`; DROP DATABASE IF EXISTS `\(dbA)`; DROP DATABASE IF EXISTS `\(dbB)`;")
            }
        }

        // 1. TableDesigner CREATE + ALTER
        var designer = TableDesignerState.newTable(engine: .mysql, defaultSchema: "opennavi")
        designer.tableName = deptTbl
        designer.columns = [
            TableDesignColumn(name: "id", dataType: "BIGINT", notNull: true, primaryKey: true, autoIncrement: true),
            TableDesignColumn(name: "title", dataType: "VARCHAR(120)", notNull: true)
        ]
        _ = try await session.run(designer.generateDDL())
        _ = try await session.run("""
            CREATE TABLE `\(empTbl)` (
                `id` BIGINT NOT NULL AUTO_INCREMENT,
                `dept_id` BIGINT NOT NULL,
                `name` VARCHAR(120) NOT NULL,
                `email` VARCHAR(180),
                PRIMARY KEY (`id`),
                KEY `idx_emp_dept_\(suffix)` (`dept_id`),
                CONSTRAINT `fk_emp_dept_\(suffix)` FOREIGN KEY (`dept_id`) REFERENCES `\(deptTbl)` (`id`)
            ) ENGINE=InnoDB;
            INSERT INTO `\(deptTbl)` (`title`) VALUES ('Core'), ('Platform');
            """)

        // 2. Multi-result batch + syntax validation
        let batch = try await session.runQueryBatch("SELECT 1 AS a; SELECT 2 AS b;")
        precondition(batch.results.count == 2 && batch.results[0].rows[0][0] == "1" && batch.results[1].rows[0][0] == "2")
        let valid = try await session.validateSQL(["SELECT id, title FROM `\(deptTbl)`"])
        precondition(valid == true)

        // 3. DDL, ER Model, Extra Objects, Server Monitor
        let empObj = DatabaseObject(schema: "opennavi", name: empTbl, isView: false)
        let ddl = try await session.tableDDL(empObj)
        precondition(ddl.contains("CREATE TABLE"))

        let er = try await session.erModel(title: "opennavi")
        precondition(er.relations.contains { $0.fromTableID == "opennavi.\(empTbl)" && $0.toTableID == "opennavi.\(deptTbl)" })

        let extras = await session.extraObjects()
        precondition(extras.contains { $0.kind == .index && $0.name == "idx_emp_dept_\(suffix)" })

        let monitor = try await session.serverMonitorSnapshot(title: "opennavi")
        precondition(!monitor.metrics.isEmpty && !monitor.processes.isEmpty)

        // 4. Data Generator + EXPLAIN + Dump SQL
        let designCols = try await session.designColumns(for: empObj)
        var configs = designCols.map(ColumnGeneratorConfig.smartDefault(for:))
        if let idx = configs.firstIndex(where: { $0.columnName == "dept_id" }) {
            configs[idx].rule = .constant
            configs[idx].parameter = "1"
        }
        let gen = DataGeneratorEngine.generateRows(configs: configs, count: 25)
        let insertSQL = DataGeneratorEngine.buildInsertSQL(table: empObj, engine: .mysql, columns: gen.columns, rows: gen.rows)
        _ = try await session.run(insertSQL)
        let cnt = try await session.run("SELECT COUNT(*) FROM `\(empTbl)`")
        precondition(cnt.rows.first?[0] == "25")

        let plan = try await session.explain("SELECT * FROM `\(empTbl)` WHERE dept_id = 1")
        precondition(!plan.rows.isEmpty)
        let dump = try await session.dumpSQL(objects: [empObj], includeData: true)
        precondition(dump.contains("INSERT INTO") && dump.contains("CREATE TABLE"))

        // 5. MySQL Structure Comparison across two schemas
        _ = try await session.run("""
            CREATE DATABASE `\(dbA)`;
            CREATE DATABASE `\(dbB)`;
            CREATE TABLE `\(dbA)`.`items` (id INT PRIMARY KEY, name VARCHAR(80) NOT NULL, extra_col INT);
            CREATE TABLE `\(dbB)`.`items` (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL);
            """)
        let changes = try await session.compareMySQL(sourceSchema: dbA, target: settings, targetSchema: dbB)
        precondition(changes.contains { $0.title.contains("extra_col") } && changes.contains { $0.title.contains("name") })
        let previewSQL = StructureComparison.preview(changes, selected: Set(changes.map(\.id)))
        precondition(previewSQL.contains("ADD COLUMN") && previewSQL.contains("MODIFY COLUMN"))

        let db = try MySQL(settings: settings)
        let table = DatabaseObject(schema: dbA, name: "sync_check", isView: false)
        let target = DatabaseObject(schema: dbB, name: "sync_check", isView: false)
        for item in [table, target] {
            _ = try db.run("CREATE TABLE \(MySQL.qualified(item)) (b INT, a INT, v LONGTEXT, n VARCHAR(8), PRIMARY KEY(a,b)) ENGINE=InnoDB")
        }
        let text = String(repeating: "长", count: 5000) + "?\\'\0尾"
        let src = MySQL.qualified(table)
        let dst = MySQL.qualified(target)
        let affected = try db.executePrepared("INSERT INTO \(src) VALUES(?,?,?,?)", ["7","2",text,nil])
        precondition(affected == 1)
        _ = try db.run("INSERT INTO \(dst) VALUES(7,2,'before','x')")
        let stale = try SyncPlan.compare(db.dataSnapshot(table), db.dataSnapshot(target))
        _ = try db.run("UPDATE \(dst) SET v='Before'")
        do { _ = try db.synchronize(stale, selected: [0]); preconditionFailure("stale update") }
        catch { precondition(error.localizedDescription.contains("目标行")) }
        let fresh = try SyncPlan.compare(db.dataSnapshot(table), db.dataSnapshot(target))
        let saved = try db.synchronize(fresh, selected: [0])
        let check = try db.run("SELECT v,n FROM \(dst)")
        precondition(saved == 1 && check.rows == [[text,nil]])
        var inserts = ""
        _ = try db.streamInserts(target) { inserts += $0 + ";" }
        _ = try db.run("DELETE FROM \(dst)")
        _ = try db.run(inserts)
        let restored = try db.run("SELECT b,a,v,n FROM \(dst)")
        precondition(restored.rows == [["7","2",text,nil]])
        print("PASS MySQL native bind, stale row rollback, composite key, long UTF8 + NUL and dump restore")

        _ = try db.run("INSERT INTO \(dst) VALUES (8,2,'a','q'),(9,2,'b','q'),(10,3,'c',NULL),(11,3,'d','q'),(12,3,'e','b')")
        let sort = [Postgres.PageSort(column: "n", ascending: false)]
        let all = try db.run("SELECT * FROM \(dst) ORDER BY n DESC,a,b")
        let first = try db.tablePage(target, size: 2, cursor: nil, sort: sort)
        let second = try db.tablePage(target, size: 2, cursor: .after(first.result), sort: sort)
        let third = try db.tablePage(target, size: 2, cursor: .after(second.result), sort: sort)
        let back = try db.tablePage(target, size: 2, cursor: .before(third.result), sort: sort)
        let home = try db.tablePage(target, size: 2, cursor: .before(back.result), sort: sort)
        precondition(first.result.rows + second.result.rows + third.result.rows == all.rows)
        precondition(back.result.rows == second.result.rows && back.hasPrevious)
        precondition(home.result.rows == first.result.rows && !home.hasPrevious)
        print("PASS MySQL cross-schema composite paging, descending NULLs, deep reverse cursor")

        // 6. User Manager & Cross-DB Data Transfer (MySQL -> SQLite)
        let mysqlUsers = try await session.listUsers()
        precondition(mysqlUsers.contains { $0.name == "root" })
        let xferURL = FileManager.default.temporaryDirectory.appendingPathComponent("opennavi-mysql-xfer-\(suffix).sqlite")
        defer { try? FileManager.default.removeItem(at: xferURL) }
        let report = try await DataTransferEngine.transfer(
            tables: [empObj],
            sourceEngine: .mysql,
            readSchema: { try await session.designColumns(for: $0) },
            readRows: { try await session.readTableRows($0, limit: $1) },
            targetKind: .sqlite,
            sqliteURL: xferURL,
            postgresTarget: PostgresSettings(),
            mysqlTarget: MySQLSettings(),
            targetSchema: "",
            options: DataTransferOptions(includeData: true, dropExisting: true)
        )
        precondition(report.failedCount == 0 && report.totalRows == 25)

        // Clean up synchronously before exiting
        _ = try await session.run("DROP TABLE IF EXISTS `\(empTbl)`; DROP TABLE IF EXISTS `\(deptTbl)`; DROP DATABASE IF EXISTS `\(dbA)`; DROP DATABASE IF EXISTS `\(dbB)`;")
        print("PASS Docker MySQL 8.4 Navicat features: TableDesigner, MultiResults, SyntaxCheck, DDL, ER(FK), ExtraObjects, Monitor, DataGenerator(25 rows), EXPLAIN, DumpSQL, StructureCompare, UserManager, DataTransfer(MySQL->SQLite)")
    }

    static func verifyPostgres(port: String, password: String) async throws {
        var settings = PostgresSettings(host: "127.0.0.1", port: port, database: "postgres", user: "postgres", password: password, sslMode: "disable")
        settings.profileColor = .blue
        let session = Session()
        _ = try await session.open(settings)

        let schema = "opennavi_nav_\(UUID().uuidString.prefix(6).lowercased())"
        _ = try await session.run("CREATE SCHEMA \(Database.identifier(schema));")
        defer {
            Task { _ = try? await session.run("DROP SCHEMA IF EXISTS \(Database.identifier(schema)) CASCADE;") }
        }

        var designer = TableDesignerState.newTable(engine: .postgres, defaultSchema: schema)
        designer.tableName = "orgs"
        designer.columns = [
            TableDesignColumn(name: "id", dataType: "BIGSERIAL", notNull: true, primaryKey: true),
            TableDesignColumn(name: "name", dataType: "TEXT", notNull: true)
        ]
        _ = try await session.run(designer.generateDDL())
        _ = try await session.run("""
            CREATE TABLE \(Database.identifier(schema)).members (
                id BIGSERIAL PRIMARY KEY,
                org_id BIGINT NOT NULL REFERENCES \(Database.identifier(schema)).orgs(id),
                name TEXT NOT NULL,
                email TEXT
            );
            CREATE INDEX idx_members_org ON \(Database.identifier(schema)).members(org_id);
            CREATE FUNCTION \(Database.identifier(schema)).fn_member_count() RETURNS bigint LANGUAGE sql AS 'SELECT count(*) FROM \(Database.identifier(schema)).members';
            INSERT INTO \(Database.identifier(schema)).orgs (name) VALUES ('Acme');
            """)

        let memberObj = DatabaseObject(schema: schema, name: "members", isView: false)
        let ddl = try await session.tableDDL(memberObj)
        precondition(ddl.contains("CREATE TABLE") && ddl.contains("idx_members_org"))

        let er = try await session.erModel(title: "postgres")
        precondition(er.relations.contains { $0.fromTableID == "\(schema).members" && $0.toTableID == "\(schema).orgs" })

        let extras = await session.extraObjects()
        precondition(extras.contains { $0.kind == .function && $0.schema == schema && $0.name.contains("fn_member_count") })
        precondition(extras.contains { $0.kind == .index && $0.schema == schema && $0.name == "idx_members_org" })

        let monitor = try await session.serverMonitorSnapshot(title: "postgres")
        precondition(!monitor.metrics.isEmpty && !monitor.processes.isEmpty)

        let designCols = try await session.designColumns(for: memberObj)
        var configs = designCols.map(ColumnGeneratorConfig.smartDefault(for:))
        if let idx = configs.firstIndex(where: { $0.columnName == "org_id" }) {
            configs[idx].rule = .constant
            configs[idx].parameter = "1"
        }
        let gen = DataGeneratorEngine.generateRows(configs: configs, count: 25)
        let insertSQL = DataGeneratorEngine.buildInsertSQL(table: memberObj, engine: .postgres, columns: gen.columns, rows: gen.rows)
        _ = try await session.run(insertSQL)
        let cnt = try await session.run("SELECT COUNT(*) FROM \(memberObj.qualifiedName)")
        precondition(cnt.rows.first?[0] == "25")

        let plan = try await session.explain("SELECT * FROM \(memberObj.qualifiedName) WHERE org_id = 1")
        precondition(!plan.rows.isEmpty)
        let dump = try await session.dumpSQL(objects: [memberObj], includeData: true)
        precondition(dump.contains("CREATE TABLE") && dump.contains("INSERT INTO"))

        // User Manager & Cross-DB Data Transfer (PostgreSQL -> SQLite)
        let pgUsers = try await session.listUsers()
        precondition(pgUsers.contains { $0.name == "postgres" })
        let pgXferURL = FileManager.default.temporaryDirectory.appendingPathComponent("opennavi-pg-xfer-\(UUID().uuidString.prefix(6)).sqlite")
        defer { try? FileManager.default.removeItem(at: pgXferURL) }
        let pgReport = try await DataTransferEngine.transfer(
            tables: [memberObj],
            sourceEngine: .postgres,
            readSchema: { try await session.designColumns(for: $0) },
            readRows: { try await session.readTableRows($0, limit: $1) },
            targetKind: .sqlite,
            sqliteURL: pgXferURL,
            postgresTarget: PostgresSettings(),
            mysqlTarget: MySQLSettings(),
            targetSchema: "",
            options: DataTransferOptions(includeData: true, dropExisting: true)
        )
        precondition(pgReport.failedCount == 0 && pgReport.totalRows == 25)

        _ = try await session.run("DROP SCHEMA IF EXISTS \(Database.identifier(schema)) CASCADE;")
        print("PASS Docker PostgreSQL 16 Navicat features: TableDesigner, DDL, ER(FK), ExtraObjects(Func/Index), Monitor, DataGenerator(25 rows), EXPLAIN, DumpSQL, UserManager, DataTransfer(PG->SQLite)")
    }

    static func verifyRedis(port: String) throws {
        let client = try RedisClient(settings: RedisSettings(host: "127.0.0.1", port: port, password: "", database: 0))
        defer { client.close() }
        let pong = try client.ping()
        precondition(pong == "PONG")
        let prefix = "opennavi:test:\(UUID().uuidString.prefix(6).lowercased())"
        let strKey = "\(prefix):str"
        let hashKey = "\(prefix):hash"
        let listKey = "\(prefix):list"
        let setKey = "\(prefix):set"
        let zsetKey = "\(prefix):zset"
        defer {
            for k in [strKey, hashKey, listKey, setKey, zsetKey] { try? client.delete(k) }
        }
        try client.set(strKey, value: "hello-opennavi", ttlSeconds: 60)
        let strVal = try client.get(strKey)
        let ttlVal = try client.ttl(strKey)
        precondition(strVal == "hello-opennavi" && ttlVal > 0)
        try client.persist(strKey)
        let ttlAfter = try client.ttl(strKey)
        precondition(ttlAfter == -1)

        try client.hset(hashKey, field: "role", value: "admin")
        let hashAll = try client.hgetall(hashKey)
        precondition(hashAll.contains { $0.field == "role" && $0.value == "admin" })

        try client.rpush(listKey, value: "task1")
        let listVals = try client.lrange(listKey)
        precondition(listVals == ["task1"])

        try client.sadd(setKey, member: "alpha")
        let setVals = try client.smembers(setKey)
        precondition(setVals == ["alpha"])

        try client.zadd(zsetKey, score: "99.5", member: "top")
        let zsetVals = try client.zrangeWithScores(zsetKey)
        precondition(zsetVals.contains { $0.member == "top" })

        let scanned = try client.scanKeys(pattern: "\(prefix):*", limit: 20)
        precondition(scanned.count == 5)
        print("PASS Docker Redis 7 features: RESP2 TCP, PING, SCAN, String/TTL/PERSIST, Hash, List, Set, ZSet, DEL")
    }
}
SWIFT

swiftc -parse-as-library -DWORKBENCH_DATABASE_TEST -target arm64-apple-macos14.0 \
  -I "$LIBPQ_PREFIX/include" -L "$LIBPQ_PREFIX/lib" -lpq \
  -I "$MYSQL_PREFIX/include/mysql" -L "$MYSQL_PREFIX/lib" -lmysqlclient \
  -lsqlite3 -Xlinker -rpath -Xlinker "$LIBPQ_PREFIX/lib" -Xlinker -rpath -Xlinker "$MYSQL_PREFIX/lib" \
  -Xcc -fmodule-map-file=Sources/CLibPQ/module.modulemap \
  -Xcc -fmodule-map-file=Sources/CLibMySQL/module.modulemap \
  Sources/OpenNavi/*.swift "$tmp/main.swift" -o "$tmp/verify-navicat"

"$tmp/verify-navicat"
