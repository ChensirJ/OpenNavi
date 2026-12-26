import XCTest
@testable import OpenNavi

final class SyncTests: XCTestCase {
    func testMySQLCompositeKeyAndConflict() throws {
        let columns = [SyncColumn(name: "b", type: "text", keyPosition: 1),
                       SyncColumn(name: "a", type: "text", keyPosition: 0),
                       SyncColumn(name: "x" + String(UnicodeScalar(96)) + "y", type: "text", keyPosition: nil)]
        let keys: [SyncValue] = [.text(Data("B".utf8)), .text(Data("A".utf8))]
        func snapshot(_ value: SyncValue) -> SyncSnapshot {
            SyncSnapshot(engine: .mysql, table: DatabaseObject(schema: nil, name: "t", isView: false),
                         columns: columns, rows: [keys + [value]])
        }
        let long = SyncValue.text(Data(repeating: 65, count: 5000))
        let plan = try SyncPlan.compare(snapshot(long), snapshot(.null))
        XCTAssertThrowsError(try plan.synchronize([0]) { _, _ in 0 })
        let count = try plan.synchronize([0]) { sql, args in
            XCTAssertTrue(sql.contains("AS BINARY"))
            XCTAssertEqual(args, [long] + keys + keys + [.null])
            return 1
        }
        XCTAssertEqual(count, 1)
    }
}
