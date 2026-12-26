import XCTest
@testable import OpenNavi

final class QueryReviewTests: XCTestCase {
    func testCommentsStringsAndBatch() {
        let review = QueryReview("SELECT 'DROP TABLE t'; -- DELETE\nSELECT $$TRUNCATE$$", postgres: true)
        XCTAssertTrue(review.warnings.isEmpty)
        XCTAssertFalse(review.refreshCatalog)
        let batch = QueryReview("SELECT 1; DELETE FROM t; DROP VIEW v;", postgres: false)
        XCTAssertTrue(batch.refreshCatalog)
        XCTAssertEqual(batch.warnings.count, 2)
    }

    func testNestedFilterDoesNotLimitOuterUpdate() {
        XCTAssertFalse(QueryReview("UPDATE t SET a=(SELECT x FROM b WHERE id=1)", postgres: true).warnings.isEmpty)
        XCTAssertTrue(QueryReview("DELETE FROM t WHERE id=1", postgres: false).warnings.isEmpty)
    }
}
