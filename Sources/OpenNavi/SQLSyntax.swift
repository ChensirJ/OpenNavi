import Foundation

enum SQLSyntax {
    static let validationBytes = 262_144
    static let editorBytes = 4 * 1024 * 1024
    enum Kind: Equatable { case keyword, string, comment, number, identifier }
    struct Token { let kind: Kind; let range: NSRange; let depth: Int }
    struct Scan { var tokens: [Token] = []; var statements: [String] = []; var diagnostic: String? }

    private static let keywords = Set("""
        SELECT FROM WHERE AS WITH RECURSIVE DISTINCT GROUP BY HAVING ORDER ASC DESC NULLS FIRST LAST LIMIT OFFSET FETCH
        JOIN INNER LEFT RIGHT FULL OUTER CROSS ON USING UNION INTERSECT EXCEPT ALL VALUES INSERT INTO UPDATE SET DELETE
        RETURNING CREATE ALTER DROP TABLE VIEW INDEX UNIQUE PRIMARY KEY FOREIGN REFERENCES CHECK DEFAULT GENERATED
        EXISTS BETWEEN IN IS NOT NULL TRUE FALSE AND OR LIKE ILIKE CASE WHEN THEN ELSE END BEGIN COMMIT ROLLBACK
        EXPLAIN ANALYZE CAST CONFLICT DO NOTHING OVER PARTITION WINDOW TRUNCATE GRANT REVOKE VACUUM PRAGMA ATTACH DETACH
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let dollarQuote = try! NSRegularExpression(pattern: #"\$(?:[A-Za-z_][A-Za-z_0-9]*)?\$"#)

    static func scan(_ sql: String, postgres: Bool, collectStatements: Bool = true) -> Scan {
        var result = Scan()
        var cursor = sql.startIndex
        var statement = cursor
        var hasCode = false
        var depth = 0
        var offset = 0
        func starts(_ value: String) -> Bool { sql[cursor...].hasPrefix(value) }
        func advance(_ count: Int = 1) {
            for _ in 0..<count {
                offset += sql[cursor].utf16.count
                cursor = sql.index(after: cursor)
            }
        }
        func token(_ kind: Kind, from start: Int) {
            result.tokens.append(Token(kind: kind, range: NSRange(location: start, length: offset - start), depth: depth))
        }
        while cursor < sql.endIndex {
            if Task.isCancelled { return Scan() }
            let start = cursor
            let startOffset = offset
            let character = sql[cursor]
            if character.isWhitespace { advance(); continue }
            if starts("--") {
                while cursor < sql.endIndex && !sql[cursor].isNewline { advance() }
                token(.comment, from: startOffset)
                continue
            }
            if starts("/*") {
                advance(2)
                var nesting = 1
                while cursor < sql.endIndex && nesting > 0 {
                    if starts("*/") { nesting -= 1; advance(2) }
                    else if postgres && starts("/*") { nesting += 1; advance(2) }
                    else { advance() }
                }
                token(.comment, from: startOffset)
                if nesting > 0 { result.diagnostic = ui("块注释未闭合。") }
                continue
            }
            if character == ";", depth == 0 {
                if hasCode && collectStatements { result.statements.append(String(sql[statement..<cursor])) }
                advance()
                statement = cursor
                hasCode = false
                continue
            }
            hasCode = true
            let escapedQuote = postgres && (starts("E'") || starts("e'"))
            if escapedQuote || character == "'" || character == "\"" || (!postgres && (character == "`" || character == "[")) {
                if escapedQuote { advance() }
                let opening = sql[cursor]
                let closing: Character = opening == "[" ? "]" : opening
                advance()
                var closed = false
                while cursor < sql.endIndex {
                    let next = sql[cursor]
                    advance()
                    if escapedQuote && next == "\\", cursor < sql.endIndex { advance(); continue }
                    if next == closing {
                        if opening != "[", cursor < sql.endIndex, sql[cursor] == closing { advance() }
                        else { closed = true; break }
                    }
                }
                token(opening == "'" ? .string : .identifier, from: startOffset)
                if !closed { result.diagnostic = ui("引号未闭合。") }
            } else if postgres, character == "$",
                      let match = dollarQuote.firstMatch(in: sql, options: [.anchored], range: NSRange(cursor..<sql.endIndex, in: sql)),
                      let range = Range(match.range, in: sql) {
                let marker = String(sql[range])
                cursor = range.upperBound
                if let end = sql[cursor...].range(of: marker) { cursor = end.upperBound }
                else { cursor = sql.endIndex; result.diagnostic = ui("美元引号未闭合。") }
                offset += sql[start..<cursor].utf16.count
                token(.string, from: startOffset)
            } else if character.isLetter || character == "_" {
                advance()
                while cursor < sql.endIndex, sql[cursor].isLetter || sql[cursor].isNumber || sql[cursor] == "_" || sql[cursor] == "$" { advance() }
                if keywords.contains(sql[start..<cursor].uppercased()) { token(.keyword, from: startOffset) }
            } else if character.isNumber {
                advance()
                while cursor < sql.endIndex, sql[cursor].isNumber || sql[cursor] == "." { advance() }
                token(.number, from: startOffset)
            } else {
                if character == "(" { depth += 1 }
                if character == ")" {
                    if depth == 0 { result.diagnostic = ui("多余的右括号。") }
                    else { depth -= 1 }
                }
                advance()
            }
        }
        if depth > 0 && result.diagnostic == nil { result.diagnostic = ui("括号未闭合。") }
        if hasCode && collectStatements { result.statements.append(String(sql[statement...])) }
        return result
    }

    static func format(_ sql: String, postgres: Bool) -> String {
        let scan = scan(sql, postgres: postgres, collectStatements: false)
        guard scan.diagnostic == nil else { return sql }
        let text = sql as NSString
        let clauses: Set<String> = ["SELECT", "FROM", "WHERE", "HAVING", "LIMIT", "OFFSET", "RETURNING", "GROUP", "ORDER", "UNION", "INTERSECT", "EXCEPT"]
        var formatted = ""
        var previous = 0
        for token in scan.tokens where token.kind == .keyword {
            let word = text.substring(with: token.range).uppercased()
            let gap = NSRange(location: previous, length: token.range.location - previous)
            let prefix = text.substring(with: gap)
            if token.depth == 0, clauses.contains(word), token.range.location > 0,
               let last = prefix.last, [" ", "\t", "*", ")", "\u{27}", "\u{22}", "`"].contains(last) {
                formatted += String(prefix.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
                formatted += "\n"
            } else { formatted += prefix }
            formatted += word
            previous = NSMaxRange(token.range)
        }
        formatted += text.substring(from: previous)
        return formatted
    }
}

enum SQLValidationSource: Equatable, Sendable {
    case sqlite(URL), postgres(PostgresSettings), mysql(MySQLSettings)
}

actor SQLValidator {
    private enum Connection { case sqlite(Database), postgres(Postgres), mysql(MySQL) }
    private var source: SQLValidationSource?
    private var connection: Connection?

    func reset() { connection = nil; source = nil }

    private var isHealthy: Bool {
        switch connection {
        case .sqlite: return true
        case .postgres(let db): return db.isConnected
        case .mysql(let db): return db.isConnected
        case nil: return false
        }
    }

    private func connect(_ target: SQLValidationSource) throws {
        source = nil
        connection = nil
        switch target {
        case .sqlite(let url): connection = .sqlite(try Database(url: url, readOnly: true))
        case .postgres(let settings):
            let database = try Postgres(settings: settings)
            _ = try database.run("SET statement_timeout = '1500ms'; SET lock_timeout = '1000ms'")
            connection = .postgres(database)
        case .mysql(let settings):
            connection = .mysql(try MySQL(settings: settings))
        }
        source = target
    }

    private func runValidation(_ statements: [String]) throws -> Bool {
        switch connection {
        case .postgres(let database):
            for statement in statements {
                try Task.checkCancellation()
                try database.validateSyntax(statement)
            }
        case .mysql(let database):
            for statement in statements {
                try Task.checkCancellation()
                try database.validateSyntax(statement)
            }
        case .sqlite(let database):
            let supported = ["SELECT", "WITH", "VALUES", "INSERT", "REPLACE", "UPDATE", "DELETE", "CREATE", "ALTER", "DROP"]
            var combined = ""
            var skipped = false
            for fragment in statements {
                try Task.checkCancellation()
                combined += fragment + ";"
                guard Database.isCompleteStatement(combined) else { continue }
                let scan = SQLSyntax.scan(combined, postgres: false)
                let text = combined as NSString
                var start = 0
                for comment in scan.tokens.prefix(while: { $0.kind == .comment }) {
                    let gap = text.substring(with: NSRange(location: start, length: comment.range.location - start))
                    guard gap.allSatisfy(\.isWhitespace) else { break }
                    start = NSMaxRange(comment.range)
                }
                let head = text.substring(from: start).drop(while: \.isWhitespace).prefix(while: \.isLetter).uppercased()
                if supported.contains(head) { try database.validateSyntax(combined) }
                else { skipped = true }
                combined = ""
            }
            if !combined.isEmpty { throw DatabaseError(message: ui("SQL 语句未结束。")) }
            return !skipped
        case nil: return false
        }
        return true
    }

    func validate(_ statements: [String], source target: SQLValidationSource) throws -> Bool {
        if source != target || !isHealthy {
            try connect(target)
        }
        do {
            return try runValidation(statements)
        } catch {
            guard !(error is CancellationError) else { throw error }
            let message = error.localizedDescription.lowercased()
            let dropped = !isHealthy || message.contains("no connection") || message.contains("server closed the connection") || message.contains("gone away") || message.contains("lost connection")
            guard dropped else { throw error }
            // Silently reconnect once when the background validation connection was dropped by server/network.
            reset()
            try connect(target)
            do {
                return try runValidation(statements)
            } catch {
                if !isHealthy { reset() }
                throw error
            }
        }
    }
}
