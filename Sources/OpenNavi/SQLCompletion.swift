import Foundation

struct SQLCompletionItem: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case keyword
        case table
        case column
        case function
        case schema

        var badge: String {
            switch self {
            case .keyword: return "K"
            case .table: return "T"
            case .column: return "C"
            case .function: return "ƒ"
            case .schema: return "S"
            }
        }
    }

    let id: String
    let label: String
    let insertText: String
    let detail: String?
    let kind: Kind
    let cursorBackOffset: Int

    init(label: String, insertText: String? = nil, detail: String? = nil, kind: Kind, cursorBackOffset: Int = 0) {
        self.id = "\(kind.rawValue):\(label)"
        self.label = label
        self.insertText = insertText ?? label
        self.detail = detail
        self.kind = kind
        self.cursorBackOffset = cursorBackOffset
    }
}

struct SQLCompletionCatalog: Equatable {
    var tables: [DatabaseObject] = []
    var columnsByTable: [String: [String]] = [:]
    var fallbackColumns: [String] = []
}

enum SQLCompletionEngine {
    static let keywords: [(String, String)] = [
        ("SELECT", "查询列"), ("FROM", "指定表"), ("WHERE", "筛选条件"),
        ("AND", "逻辑与"), ("OR", "逻辑或"), ("NOT", "逻辑非"),
        ("IN", "集合匹配"), ("IS NULL", "为空"), ("IS NOT NULL", "非空"),
        ("LIKE", "模糊匹配"), ("ILIKE", "忽略大小写匹配"), ("BETWEEN", "范围匹配"),
        ("EXISTS", "存在性检查"), ("ORDER BY", "排序"), ("GROUP BY", "分组"),
        ("HAVING", "分组筛选"), ("LIMIT", "限制行数"), ("OFFSET", "偏移行数"),
        ("DISTINCT", "去重"), ("AS", "别名"), ("ASC", "升序"), ("DESC", "降序"),
        ("JOIN", "连接表"), ("LEFT JOIN", "左连接"), ("INNER JOIN", "内连接"),
        ("RIGHT JOIN", "右连接"), ("FULL OUTER JOIN", "全外连接"), ("ON", "连接条件"),
        ("UNION", "合并去重"), ("UNION ALL", "合并全部"), ("WITH", "公用表表达式"),
        ("CASE", "条件分支"), ("WHEN", "分支条件"), ("THEN", "分支结果"),
        ("ELSE", "默认结果"), ("END", "结束分支"), ("INSERT INTO", "插入数据"),
        ("VALUES", "插入值"), ("UPDATE", "更新数据"), ("SET", "设置列值"),
        ("DELETE FROM", "删除数据"), ("RETURNING", "返回结果"),
        ("CREATE TABLE", "新建表"), ("ALTER TABLE", "修改表"), ("DROP TABLE", "删除表"),
        ("CREATE INDEX", "新建索引"), ("EXPLAIN", "执行计划"),
        ("BEGIN", "开始事务"), ("COMMIT", "提交事务"), ("ROLLBACK", "回滚事务"),
        ("NULL", "空值"), ("TRUE", "真"), ("FALSE", "假")
    ]

    static let functions: [(String, String, String)] = [
        ("COUNT(*)", "COUNT(*)", "统计行数"),
        ("COUNT()", "COUNT()", "统计非空数"),
        ("SUM()", "SUM()", "求和"),
        ("AVG()", "AVG()", "平均值"),
        ("MIN()", "MIN()", "最小值"),
        ("MAX()", "MAX()", "最大值"),
        ("COALESCE()", "COALESCE()", "返回首个非空值"),
        ("NULLIF()", "NULLIF()", "相等则返回 NULL"),
        ("CAST()", "CAST()", "类型转换"),
        ("LOWER()", "LOWER()", "转小写"),
        ("UPPER()", "UPPER()", "转大写"),
        ("TRIM()", "TRIM()", "去除首尾空白"),
        ("SUBSTRING()", "SUBSTRING()", "截取子串"),
        ("CONCAT()", "CONCAT()", "拼接字符串"),
        ("LENGTH()", "LENGTH()", "字符串长度"),
        ("NOW()", "NOW()", "当前时间"),
        ("CURRENT_DATE", "CURRENT_DATE", "当前日期"),
        ("CURRENT_TIMESTAMP", "CURRENT_TIMESTAMP", "当前时间戳"),
        ("DATE_TRUNC()", "DATE_TRUNC()", "按时间粒度截断"),
        ("TO_CHAR()", "TO_CHAR()", "格式化为字符串"),
        ("STRING_AGG()", "STRING_AGG()", "聚合拼接字符串"),
        ("ROW_NUMBER() OVER ()", "ROW_NUMBER() OVER ()", "窗口行号"),
        ("RANK() OVER ()", "RANK() OVER ()", "窗口排名"),
        ("ROUND()", "ROUND()", "四舍五入")
    ]

    private static let tableClauseKeywords: Set<String> = [
        "FROM", "JOIN", "INTO", "UPDATE", "TABLE", "TRUNCATE", "DESCRIBE"
    ]

    private static let columnClauseKeywords: Set<String> = [
        "SELECT", "WHERE", "AND", "OR", "ON", "HAVING", "BY", "SET", "WHEN", "THEN", "ELSE", "DISTINCT", "RETURNING"
    ]

    private static let reservedAliasKeywords: Set<String> = [
        "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS", "ON",
        "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "UNION", "INTERSECT", "EXCEPT",
        "SET", "VALUES", "SELECT", "FROM", "RETURNING", "INTO", "AS", "AND", "OR"
    ]

    /// Extracts table references (both raw name and schema.name) and aliases from FROM / JOIN / UPDATE / INTO clauses.
    static func parseTableReferences(in sql: String) -> (tables: [String], aliases: [String: String]) {
        let pattern = #"(?i)\b(?:FROM|JOIN|UPDATE|INTO)\s+((?:"[^"]+"|`[^`]+`|[A-Za-z_][A-Za-z0-9_$]*)(?:\s*\.\s*(?:"[^"]+"|`[^`]+`|[A-Za-z_][A-Za-z0-9_$]*))?)(?:\s+(?:AS\s+)?([A-Za-z_][A-Za-z0-9_$]*))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return ([], [:]) }
        let ns = sql as NSString
        let matches = regex.matches(in: sql, range: NSRange(location: 0, length: ns.length))
        var tables: [String] = []
        var seen = Set<String>()
        var aliases: [String: String] = [:]

        for match in matches {
            guard match.numberOfRanges >= 2, match.range(at: 1).location != NSNotFound else { continue }
            let rawTable = ns.substring(with: match.range(at: 1))
            let cleaned = cleanQualifiedIdentifier(rawTable)
            let bareName = cleaned.split(separator: ".").last.map(String.init) ?? cleaned
            let key = cleaned.lowercased()
            if !key.isEmpty && seen.insert(key).inserted {
                tables.append(cleaned)
            }
            if match.numberOfRanges >= 3, match.range(at: 2).location != NSNotFound {
                let alias = ns.substring(with: match.range(at: 2))
                if !reservedAliasKeywords.contains(alias.uppercased()) {
                    aliases[alias.lowercased()] = bareName.lowercased()
                }
            }
            aliases[bareName.lowercased()] = bareName.lowercased()
        }
        return (tables, aliases)
    }

    static func referencedTableNames(in sql: String) -> [String] {
        parseTableReferences(in: sql).tables
    }

    private static func cleanQualifiedIdentifier(_ raw: String) -> String {
        raw.split(separator: ".").map { part in
            part.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"`[]"))
        }.filter { !$0.isEmpty }.joined(separator: ".")
    }

    static func suggest(sql: String, cursorUTF16: Int, catalog: SQLCompletionCatalog, postgres: Bool, forceEmptyPrefix: Bool = false) -> (replaceRange: NSRange, items: [SQLCompletionItem]) {
        let ns = sql as NSString
        let safeCursor = max(0, min(cursorUTF16, ns.length))

        // Scan backwards from cursor to find current identifier token and optional qualifier before '.'
        var wordStart = safeCursor
        while wordStart > 0 {
            let ch = ns.character(at: wordStart - 1)
            if isIdentifierChar(ch) {
                wordStart -= 1
            } else {
                break
            }
        }
        let prefix = ns.substring(with: NSRange(location: wordStart, length: safeCursor - wordStart))
        let replaceRange = NSRange(location: wordStart, length: safeCursor - wordStart)

        // Check for qualifier before '.' (e.g. `t.col` or `"ics".` or `t_gw_bol_i_head.`)
        var qualifier: String? = nil
        var beforeWord = wordStart
        if beforeWord > 0, ns.character(at: beforeWord - 1) == 46 { // '.'
            beforeWord -= 1
            // Skip closing quote if any
            var qEnd = beforeWord
            if qEnd > 0, (ns.character(at: qEnd - 1) == 34 || ns.character(at: qEnd - 1) == 96) {
                let quote = ns.character(at: qEnd - 1)
                qEnd -= 1
                var qStart = qEnd
                while qStart > 0, ns.character(at: qStart - 1) != quote { qStart -= 1 }
                qualifier = ns.substring(with: NSRange(location: qStart, length: qEnd - qStart))
            } else {
                var qStart = qEnd
                while qStart > 0, isIdentifierChar(ns.character(at: qStart - 1)) { qStart -= 1 }
                let raw = ns.substring(with: NSRange(location: qStart, length: qEnd - qStart))
                if !raw.isEmpty { qualifier = raw }
            }
        }

        if qualifier == nil && prefix.isEmpty && !forceEmptyPrefix {
            return (replaceRange, [])
        }

        let lowerPrefix = prefix.lowercased()
        let refs = parseTableReferences(in: sql)
        let prevKeyword = previousSQLKeyword(in: ns, before: wordStart)

        var scored: [(score: Int, item: SQLCompletionItem)] = []
        var seenIDs = Set<String>()

        func add(_ item: SQLCompletionItem, baseScore: Int) {
            guard seenIDs.insert(item.id).inserted else { return }
            let matchScore: Int
            if lowerPrefix.isEmpty {
                matchScore = 10
            } else {
                let lowerLabel = item.label.lowercased()
                if lowerLabel == lowerPrefix {
                    matchScore = 120
                } else if lowerLabel.hasPrefix(lowerPrefix) {
                    matchScore = 100
                } else if lowerLabel.contains(lowerPrefix) {
                    matchScore = 45
                } else {
                    return
                }
            }
            scored.append((baseScore + matchScore, item))
        }

        // 1. Dot-qualified completion: `schema.` -> tables in schema, or `alias.` / `table.` -> columns
        if let qualifier {
            let qLower = qualifier.lowercased()
            // Check if qualifier is a known schema
            let schemaTables = catalog.tables.filter { ($0.schema ?? "").lowercased() == qLower }
            for obj in schemaTables {
                let detail = obj.comment?.isEmpty == false ? obj.comment : (obj.isView ? ui("视图") : ui("表"))
                add(SQLCompletionItem(label: obj.name, detail: detail, kind: .table), baseScore: 300)
            }
            // Check if qualifier is an alias or table name
            let resolvedTable = refs.aliases[qLower] ?? qLower
            if let cols = catalog.columnsByTable[resolvedTable] {
                for col in cols {
                    add(SQLCompletionItem(label: col, detail: resolvedTable, kind: .column), baseScore: 320)
                }
            }
            // Also check schema.table keys in columnsByTable
            for (key, cols) in catalog.columnsByTable where key.hasSuffix(".\(resolvedTable)") {
                for col in cols {
                    add(SQLCompletionItem(label: col, detail: resolvedTable, kind: .column), baseScore: 310)
                }
            }
            return (replaceRange, finalize(scored))
        }

        let inTableClause = prevKeyword.map { tableClauseKeywords.contains($0) } ?? false
        let inColumnClause = prevKeyword.map { columnClauseKeywords.contains($0) } ?? false

        // 2. Columns of tables referenced in FROM / JOIN
        let refColBase = inColumnClause ? 260 : (inTableClause ? 40 : 180)
        for tableRef in refs.tables {
            let lowerRef = tableRef.lowercased()
            let bare = lowerRef.split(separator: ".").last.map(String.init) ?? lowerRef
            let cols = catalog.columnsByTable[lowerRef] ?? catalog.columnsByTable[bare] ?? []
            for col in cols {
                add(SQLCompletionItem(label: col, detail: bare, kind: .column), baseScore: refColBase)
            }
        }

        // 3. Tables & Views (and Schemas)
        let tableBase = inTableClause ? 280 : (inColumnClause ? 90 : 140)
        var schemas = Set<String>()
        for obj in catalog.tables {
            if let s = obj.schema, !s.isEmpty { schemas.insert(s) }
            let detailParts = [obj.schema, obj.comment].compactMap { $0?.isEmpty == false ? $0 : nil }
            let detail = detailParts.isEmpty ? (obj.isView ? ui("视图") : ui("表")) : detailParts.joined(separator: " · ")
            add(SQLCompletionItem(label: obj.name, detail: detail, kind: .table), baseScore: tableBase)
        }
        for schema in schemas {
            add(SQLCompletionItem(label: schema, detail: "Schema", kind: .schema), baseScore: inTableClause ? 250 : 80)
        }

        // 4. SQL Functions
        let funcBase = inColumnClause ? 170 : (inTableClause ? 20 : 120)
        for (label, insert, desc) in functions {
            let back = insert.hasSuffix("()") ? 1 : 0
            add(SQLCompletionItem(label: label, insertText: insert, detail: AppLanguage.english ? "Function" : desc, kind: .function, cursorBackOffset: back), baseScore: funcBase)
        }

        // 5. SQL Keywords
        let kwBase = inTableClause ? 70 : (inColumnClause ? 150 : 200)
        for (kw, desc) in keywords {
            add(SQLCompletionItem(label: kw, detail: AppLanguage.english ? "Keyword" : desc, kind: .keyword), baseScore: kwBase)
        }

        // 6. Fallback columns from catalog if user has typed at least 2 chars
        if lowerPrefix.count >= 2 && !inTableClause {
            for col in catalog.fallbackColumns {
                add(SQLCompletionItem(label: col, detail: ui("字段"), kind: .column), baseScore: 95)
            }
        }

        return (replaceRange, finalize(scored))
    }

    private static func finalize(_ scored: [(score: Int, item: SQLCompletionItem)]) -> [SQLCompletionItem] {
        scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.item.label.count != rhs.item.label.count { return lhs.item.label.count < rhs.item.label.count }
                return lhs.item.label.localizedCaseInsensitiveCompare(rhs.item.label) == .orderedAscending
            }
            .prefix(30)
            .map(\.item)
    }

    private static func isIdentifierChar(_ ch: unichar) -> Bool {
        (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57) || ch == 95 || ch == 36
    }

    private static func previousSQLKeyword(in ns: NSString, before index: Int) -> String? {
        var i = index
        // Skip whitespace and commas
        while i > 0 {
            let ch = ns.character(at: i - 1)
            if ch == 32 || ch == 9 || ch == 10 || ch == 13 || ch == 44 { i -= 1 }
            else { break }
        }
        guard i > 0 else { return nil }
        let end = i
        while i > 0, isIdentifierChar(ns.character(at: i - 1)) { i -= 1 }
        guard i < end else { return nil }
        return ns.substring(with: NSRange(location: i, length: end - i)).uppercased()
    }

    /// Parses error line number and appends a friendly syntax hint for common SQL errors.
    static func syntaxHint(sql: String, errorMessage: String) -> (line: Int?, summary: String) {
        let cleaned = errorMessage
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract line number from PostgreSQL ("LINE 3:") or MySQL ("at line 3")
        var line: Int? = nil
        let patterns = [#"LINE\s+(\d+)\s*:"#, #"(?i)at line\s+(\d+)"#]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: cleaned),
               let parsed = Int(cleaned[range]) {
                line = parsed
                break
            }
        }

        let trimmedUpper = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var hint: String? = nil
        if trimmedUpper.hasSuffix("WHERE") {
            hint = ui("提示：WHERE 后缺少筛选条件，例如 column = 'value'")
        } else if trimmedUpper.hasSuffix("FROM") {
            hint = ui("提示：FROM 后缺少表名")
        } else if trimmedUpper.hasSuffix("ORDER BY") || trimmedUpper.hasSuffix("GROUP BY") {
            hint = ui("提示：BY 后缺少字段名")
        } else if trimmedUpper.hasSuffix("JOIN") {
            hint = ui("提示：JOIN 后缺少关联表名和 ON 条件")
        } else if trimmedUpper.hasSuffix("AND") || trimmedUpper.hasSuffix("OR") {
            hint = ui("提示：逻辑运算符后缺少条件表达式")
        } else if trimmedUpper.hasSuffix("SELECT") {
            hint = ui("提示：SELECT 后缺少查询列（如 * 或字段名）")
        } else if trimmedUpper.hasSuffix(",") {
            hint = ui("提示：末尾存在多余的逗号")
        } else if cleaned.localizedCaseInsensitiveContains("relation") && cleaned.localizedCaseInsensitiveContains("does not exist") {
            hint = ui("提示：表名或 Schema 不存在，请检查拼写或加引号")
        } else if cleaned.localizedCaseInsensitiveContains("column") && cleaned.localizedCaseInsensitiveContains("does not exist") {
            hint = ui("提示：字段名不存在，可输入表名/别名加点号查看补全")
        }

        if let hint {
            return (line, "\(cleaned)  ·  \(hint)")
        }
        return (line, cleaned)
    }
}
