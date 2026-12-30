import AppKit
import XCTest
@testable import OpenNavi

final class SQLCompletionAndEditorTests: XCTestCase {
    private func sampleCatalog() -> SQLCompletionCatalog {
        SQLCompletionCatalog(
            tables: [
                DatabaseObject(schema: "ics", name: "t_gw_bol_i_head", isView: false, comment: "提单主表"),
                DatabaseObject(schema: "ics", name: "t_gw_bol_i_list", isView: false, comment: "提单明细表"),
                DatabaseObject(schema: "public", name: "orders", isView: false, comment: "订单表")
            ],
            columnsByTable: [
                "t_gw_bol_i_head": ["id", "bol_no", "container_code", "created_at"],
                "ics.t_gw_bol_i_head": ["id", "bol_no", "container_code", "created_at"],
                "orders": ["id", "customer_id", "amount", "status"]
            ],
            fallbackColumns: ["id", "status", "created_at"]
        )
    }

    func testFromClausePrioritizesTablesWithComments() {
        let sql = "SELECT * FROM bol"
        let res = SQLCompletionEngine.suggest(sql: sql, cursorUTF16: (sql as NSString).length, catalog: sampleCatalog(), postgres: true)
        XCTAssertEqual(res.items.first?.kind, .table)
        XCTAssertTrue(res.items.prefix(2).contains { $0.label == "t_gw_bol_i_head" && ($0.detail?.contains("提单主表") == true) })
    }

    func testDotCompletionForSchemaAndAlias() {
        let catalog = sampleCatalog()

        // Schema dot completion
        let schemaSQL = "SELECT * FROM ics."
        let schemaRes = SQLCompletionEngine.suggest(sql: schemaSQL, cursorUTF16: (schemaSQL as NSString).length, catalog: catalog, postgres: true)
        XCTAssertTrue(schemaRes.items.contains { $0.label == "t_gw_bol_i_head" && $0.kind == .table })
        XCTAssertFalse(schemaRes.items.contains { $0.label == "orders" })

        // Alias dot completion
        let aliasSQL = "SELECT h.con FROM \"ics\".\"t_gw_bol_i_head\" h WHERE h.con"
        let aliasRes = SQLCompletionEngine.suggest(sql: aliasSQL, cursorUTF16: (aliasSQL as NSString).length, catalog: catalog, postgres: true)
        XCTAssertEqual(aliasRes.items.first?.label, "container_code")
        XCTAssertEqual(aliasRes.items.first?.kind, .column)
    }

    func testWhereClausePrioritizesReferencedTableColumns() {
        let sql = "SELECT *\nFROM \"ics\".\"t_gw_bol_i_head\"\nWHERE con"
        let res = SQLCompletionEngine.suggest(sql: sql, cursorUTF16: (sql as NSString).length, catalog: sampleCatalog(), postgres: true)
        XCTAssertEqual(res.items.first?.label, "container_code")
        XCTAssertEqual(res.items.first?.kind, .column)
    }

    func testSyntaxHintExtractsLineAndFriendlyMessage() {
        let sql = "SELECT *\nFROM \"ics\".\"t_gw_bol_i_head\"\nWHERE"
        let pgErr = "ERROR:  syntax error at end of input\nLINE 3: WHERE\n             ^"
        let analyzed = SQLCompletionEngine.syntaxHint(sql: sql, errorMessage: pgErr)
        XCTAssertEqual(analyzed.line, 3)
        XCTAssertTrue(analyzed.summary.contains("WHERE"))
        XCTAssertTrue(analyzed.summary.contains("·"))
    }

    @MainActor
    func testLineNumberTextViewUndoAndJumpToLine() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)

        let editor = LineNumberTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 200), textContainer: container)
        editor.isEditable = true
        editor.string = "SELECT *\nFROM orders\nWHERE"
        editor.allowsUndo = true

        // Simulate user edit through NSTextView undo pipeline
        let appendRange = NSRange(location: (editor.string as NSString).length, length: 0)
        XCTAssertTrue(editor.shouldChangeText(in: appendRange, replacementString: " id = 1"))
        editor.replaceCharacters(in: appendRange, with: " id = 1")
        editor.didChangeText()
        XCTAssertEqual(editor.string, "SELECT *\nFROM orders\nWHERE id = 1")
        XCTAssertEqual(editor.undoManager?.canUndo, true)

        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "SELECT *\nFROM orders\nWHERE")

        editor.undoManager?.redo()
        XCTAssertEqual(editor.string, "SELECT *\nFROM orders\nWHERE id = 1")

        // Jump to line 3 should place caret at start of "WHERE"
        editor.jumpToLine(3)
        let line3Offset = ("SELECT *\nFROM orders\n" as NSString).length
        XCTAssertEqual(editor.selectedRange().location, line3Offset)
    }
}
