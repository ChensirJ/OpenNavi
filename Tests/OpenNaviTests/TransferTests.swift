import XCTest
@testable import OpenNavi

final class TransferTests: XCTestCase {
    func testReplaceAndRollback() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try Database(url: url, create: true)
        _ = try db.run("CREATE TABLE t(id INTEGER PRIMARY KEY); INSERT INTO t VALUES(42)")
        func replace(_ rows: [[String?]], truncated: Bool = false) async throws -> Int {
            let report = try await DataTransferEngine.transfer(
                tables: [DatabaseObject(schema: nil, name: "t", isView: false)], sourceEngine: .sqlite,
                readSchema: { _ in [TableDesignColumn(name: "id", dataType: "INTEGER", primaryKey: true)] },
                readRows: { _, _ in QueryResult(columns: ["id"], rows: rows, truncated: truncated) },
                targetKind: .sqlite, sqliteURL: url, postgresTarget: PostgresSettings(), mysqlTarget: MySQLSettings(),
                targetSchema: "", options: DataTransferOptions(dropExisting: true))
            return report.failedCount
        }
        let over = try await replace([["1"]], truncated: true)
        XCTAssertEqual(over, 1)
        let duplicate = try await replace([["1"], ["1"]])
        XCTAssertEqual(duplicate, 1)
        XCTAssertEqual(try db.run("SELECT * FROM t").rows, [["42"]])
        let ok = try await replace([["2"]])
        XCTAssertEqual(ok, 0)
        _ = try db.run("CREATE TABLE child(i INTEGER REFERENCES t(id) ON DELETE CASCADE); INSERT INTO child VALUES(2)")
        let cascade = try await replace([["3"]])
        XCTAssertEqual(cascade, 1)
        XCTAssertEqual(try db.run("SELECT * FROM child").rows, [["2"]])
        XCTAssertEqual(try db.run("SELECT * FROM t").rows, [["2"]])
    }
}
