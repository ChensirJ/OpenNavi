import XCTest
@testable import OpenNavi

final class LanguageTests: XCTestCase {
    func testInterfaceStrings() {
        if let requested = ProcessInfo.processInfo.environment["OPENNAVI_TEST_LANGUAGE"] {
            XCTAssertEqual(AppLanguage.english, requested == "en")
        }
        XCTAssertEqual(AppLanguage.translations["编辑结构"], "Edit Schema")
        XCTAssertEqual(AppLanguage.translations["编辑数据"], "Edit Data")
        XCTAssertEqual(ui("新建连接"), AppLanguage.english ? "New Connection" : "新建连接")
        XCTAssertEqual(ui("customer_42"), "customer_42")
        XCTAssertTrue(AppLanguage.translations.values.allSatisfy { !$0.isEmpty })
    }
}

extension LanguageTests {
    func testDisplayedEnumsHaveEnglishLabels() {
        let labels = BatchStep.Kind.allCases.map(\.rawValue)
            + Postgres.ColumnFilter.Match.allCases.map(\.rawValue)
            + Postgres.ColumnFilter.Condition.Comparison.allCases.map(\.rawValue)
            + ResultChartView.ChartKind.allCases.map(\.rawValue)
        for key in labels { XCTAssertNotNil(AppLanguage.translations[key], key) }
        XCTAssertEqual(BatchStep.Kind(rawValue: "导入 CSV"), .importCSV)
    }

    func testSQLDiagnosticsAndWarnings() {
        XCTAssertEqual(SQLSyntax.scan("SELECT (1", postgres: true).diagnostic,
                       AppLanguage.english ? "Unclosed parenthesis." : "括号未闭合。")
        XCTAssertEqual(ui("无法打开数据库"), AppLanguage.english ? "Cannot open database." : "无法打开数据库")
    }
}
