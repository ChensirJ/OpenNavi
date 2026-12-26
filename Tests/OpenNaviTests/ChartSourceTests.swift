import XCTest
@testable import OpenNavi
final class ChartSourceTests: XCTestCase {
    func testGuidedAndSQL() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try Database(url: url, create: true)
        _ = try db.run("CREATE TABLE \"sales test\" (region TEXT, amount INTEGER); INSERT INTO \"sales test\" VALUES ('A',2),('A',4),('B',9)")
        let source = ChartSource(schema:"main",table:"sales test",category:"region",metric:"amount",view:false)
        XCTAssertEqual(try db.run("SELECT * FROM \(source.object.qualifiedName) LIMIT 0").columns, ["region","amount"])
        for (agg, expected) in [(DashboardCard.Aggregate.sum,6.0),(.average,3),(.count,2),(.minimum,2),(.maximum,4)] {
            var card = DashboardCard()
            card.source = source
            card.aggregate = agg
            card.sql = source.query(mysql:false,aggregate:agg)
            let saved = try JSONDecoder().decode(DashboardCard.self, from: JSONEncoder().encode(card))
            XCTAssertEqual(saved.source,source)
            XCTAssertEqual(DashboardData.points(try db.run(saved.sql),card:saved).first?.value, expected)
        }
        XCTAssertEqual(DashboardData.points(try db.run("SELECT region,amount FROM \"sales test\""),card:DashboardCard()).first?.value,6)
    }
}
