import Foundation

/// Editor advisory only; permissions are still enforced by the database.
struct QueryReview {
    private(set) var warnings: [String] = []
    private(set) var refreshCatalog = false

    init(_ query: String, postgres: Bool) {
        guard query.utf8.count <= SQLSyntax.editorBytes else {
            warnings = [ui("脚本超过 4 MiB，无法逐句检查。")]
            refreshCatalog = true
            return
        }
        let scan = SQLSyntax.scan(query, postgres: postgres)
        if scan.diagnostic != nil {
            warnings = [ui("无法完整解析 SQL，请检查影响范围。")]
            refreshCatalog = true
        }
        for (index, statement) in scan.statements.enumerated() {
            let text = statement as NSString
            let tokens = SQLSyntax.scan(statement, postgres: postgres, collectStatements: false).tokens
            let words = tokens.filter { $0.kind == .keyword && $0.depth == 0 }
                .map { text.substring(with: $0.range).uppercased() }
            let head = words.first ?? ""
            if head != "SELECT" || words.contains("INTO") { refreshCatalog = true }
            let label = (AppLanguage.english ? "Statement \(index + 1)" : "第 \(index + 1) 条")
            if let operation = words.first(where: { ["DROP", "TRUNCATE"].contains($0) }) {
                warnings.append((AppLanguage.english ? "\(label): \(operation) may remove objects or erase data." : "\(label)：\(operation) 可能移除对象或清空数据。"))
            } else if let operation = words.first(where: { ["DELETE", "UPDATE"].contains($0) }),
                      !words.contains("WHERE"), !words.contains("TRIGGER") {
                warnings.append((AppLanguage.english ? "\(label): \(operation) has no detected outer WHERE clause." : "\(label)：\(operation) 未检测到外层 WHERE。"))
            } else if words.contains("ALTER") && words.contains("TABLE") {
                warnings.append((AppLanguage.english ? "\(label): ALTER TABLE will change the schema." : "\(label)：ALTER TABLE 将修改表结构。"))
            }
        }
    }
}
