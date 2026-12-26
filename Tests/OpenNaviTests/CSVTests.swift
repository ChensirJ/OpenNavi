import XCTest
@testable import OpenNavi

final class CSVTests: XCTestCase {
    func testBoundaryAndRollback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try Database(url: URL(fileURLWithPath: url.path + ".db"), create: true)
        defer { try? FileManager.default.removeItem(atPath: url.path + ".db") }
        _ = try db.run("CREATE TABLE t(a,b)")
        let value = String(repeating: "a", count: 65524) + "跨界\r\n\"引号\""
        let csv = "\u{FEFF}a,b\r\n1,\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"\r\n2,"
        try Data((csv + "\r\n3,\"oops").utf8).write(to: url)
        XCTAssertThrowsError(try db.importRows(CSVInput(url: url), into: "t"))
        XCTAssertTrue(try db.run("SELECT * FROM t").rows.isEmpty)
        try Data(csv.utf8).write(to: url)
        XCTAssertEqual(try db.importRows(CSVInput(url: url), into: "t"), 2)
        XCTAssertEqual(try db.run("SELECT * FROM t").rows, [["1",value],["2",""]])
    }
}
