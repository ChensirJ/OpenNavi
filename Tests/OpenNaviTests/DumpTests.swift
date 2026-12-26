import XCTest
@testable import OpenNavi

final class DumpTests: XCTestCase {
    func testStreamingRoundTripAndFailedReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = Session()
        let path = dir.appendingPathComponent("dump.sql")
        _ = try await source.open(dir.appendingPathComponent("source.db"), create: true)
        _ = try await source.run("""
            CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB, n TEXT, g INTEGER GENERATED ALWAYS AS (id+1));
            WITH RECURSIVE s(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM s WHERE i<10001)
            INSERT INTO t(id,v,b,n) SELECT i,'a''b'||char(0)||'c',X'00FF',NULL FROM s;
            """)
        let tables = try await source.objects()
        try Data("previous".utf8).write(to: path)
        do {
            _ = try await source.dumpSQL(objects: tables + [DatabaseObject(schema: nil, name: "missing", isView: false)], to: path)
            XCTFail("Expected DDL failure")
        } catch { XCTAssertEqual(try Data(contentsOf: path), Data("previous".utf8)) }
        let count = try await source.dumpSQL(objects: tables, to: path)
        XCTAssertEqual(count, 10001)
        let dest = try Database(url: dir.appendingPathComponent("dest.db"), create: true)
        _ = try dest.run("BEGIN")
        _ = try dest.run(String(contentsOf: path, encoding: .utf8))
        _ = try dest.run("COMMIT")
        XCTAssertEqual(try dest.run("SELECT count(*), max(g) FROM t WHERE hex(v)='6127620063' AND b=X'00FF' AND n IS NULL").rows, [["10001", "10002"]])
    }
}
