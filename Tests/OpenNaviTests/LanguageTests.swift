import XCTest
@testable import OpenNavi

final class LanguageTests: XCTestCase {
    func testInterfaceStrings() {
        XCTAssertEqual(AppLanguage.translations["编辑结构"], "Edit Schema")
        XCTAssertEqual(AppLanguage.translations["编辑数据"], "Edit Data")
        XCTAssertEqual(ui("新建连接"), AppLanguage.english ? "New Connection" : "新建连接")
        XCTAssertEqual(ui("customer_42"), "customer_42")
        XCTAssertTrue(AppLanguage.translations.values.allSatisfy { !$0.isEmpty })
    }
}
