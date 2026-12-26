import XCTest
@testable import OpenNavi

final class StreamingTests: XCTestCase {
    func testImportPreviewDump() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let csv = root.appendingPathComponent("rows.csv")
        let sql = root.appendingPathComponent("dump.sql")
        let db = try Database(url: root.appendingPathComponent("test.db"), create: true)
        let sizes = ProcessInfo.processInfo.environment["OPENNAVI_STRESS"] == "1" ? [100000, 1000000] : [1001]
        for size in sizes {
            _ = try db.run("DROP TABLE IF EXISTS t; CREATE TABLE t(id INTEGER PRIMARY KEY, label TEXT)")
            try Data("label\r\n".utf8).write(to: csv)
            let file = try FileHandle(forWritingTo: csv)
            try file.seekToEnd()
            for start in stride(from: 0, to: size, by: 1000) {
                let batch = String(repeating: "\"test,中文\"\r\n", count: min(size-start,1000))
                try file.write(contentsOf: Data(batch.utf8))
            }
            try file.close()
            let clock = ContinuousClock()
            let begin = clock.now
            XCTAssertEqual(try db.importRows(CSVInput(url: csv), into: "t"), size)
            let imported = clock.now
            let preview = try db.run("SELECT * FROM t LIMIT 1001")
            XCTAssertEqual(preview.rows.count, 1000)
            XCTAssertTrue(preview.truncated)
            let queried = clock.now
            let table = DatabaseObject(schema: nil, name: "t", isView: false)
            XCTAssertEqual(try SQLDump.write(db, [table], true, to: sql), size)
            let dumped = clock.now
            var usage = rusage()
            XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
            print("STREAM \(size) CSV=\(imported-begin) preview=\(queried-imported) dump=\(dumped-queried) processPeakBytes=\(usage.ru_maxrss)")
            let reader = try FileHandle(forReadingFrom: sql)
            var lines = 0
            while let chunk = try reader.read(upToCount: 262144), !chunk.isEmpty {
                lines += chunk.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            }
            try reader.close()
            XCTAssertEqual(lines, size + 4)
        }
    }
}
