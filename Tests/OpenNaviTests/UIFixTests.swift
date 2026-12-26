import XCTest
@testable import OpenNavi

final class UIFixTests: XCTestCase {
    func testGluedFrom() {
        for pg in [true, false] {
            XCTAssertEqual(SQLSyntax.format("SELECT *FROM order_items", postgres: pg), "SELECT *\nFROM order_items")
            XCTAssertEqual(SQLSyntax.format("select '*FROM text' from t", postgres: pg), "SELECT '*FROM text'\nFROM t")
        }
    }

    func testInlineBatch() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try Database(url: url, create: true)
        _ = try db.run("CREATE TABLE t(id INTEGER PRIMARY KEY,v TEXT DEFAULT 'default'); INSERT INTO t VALUES(1,'old')")
        let table = DatabaseObject(schema: "main", name: "t", isView: false)
        let snap = try db.editSnapshot(table)
        let state = TableEditorState(snapshot: snap)
        state.set("new", row: 0, column: 1)
        state.inserts = [[:], ["v": .null], ["v": .text("hello'世界")]]
        XCTAssertEqual(state.pending, 4)
        XCTAssertThrowsError(try db.saveEdits(state.changes, snapshot: snap, inserts: [["id": .text("1")]]))
        XCTAssertEqual(try db.run("SELECT v FROM t").rows, [["old"]])
        XCTAssertEqual(try db.saveEdits(state.changes, snapshot: snap, inserts: state.inserts), 4)
        XCTAssertEqual(try db.run("SELECT v FROM t ORDER BY id").rows, [["new"],["default"],[nil],["hello'世界"]])
    }
}
