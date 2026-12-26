import Foundation
import UniformTypeIdentifiers

enum ExportFormat: String, CaseIterable, Identifiable {
    case csv = "CSV (.csv)"
    case json = "JSON (.json)"
    case sqlInsert = "SQL INSERT (.sql)"
    case tsv = "TSV (.tsv)"
    case markdown = "Markdown (.md)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .csv: "csv"
        case .json: "json"
        case .sqlInsert: "sql"
        case .tsv: "tsv"
        case .markdown: "md"
        }
    }

    var contentType: UTType {
        switch self {
        case .csv: .commaSeparatedText
        case .json: .json
        case .sqlInsert: .plainText
        case .tsv: .tabSeparatedText
        case .markdown: .plainText
        }
    }
}

enum ResultExporter {
    static func encode(_ result: QueryResult, format: ExportFormat, tableName: String = "exported_table", mysql: Bool = false) -> String {
        switch format {
        case .csv:
            return CSV.encode(result)
        case .tsv:
            let rows = [result.columns] + result.rows.map { $0.map { $0 ?? "" } }
            return rows.map { row in
                row.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t")
            }.joined(separator: "\n") + "\n"
        case .json:
            let objects: [[String: Any]] = result.rows.map { row in
                var dict: [String: Any] = [:]
                for (index, column) in result.columns.enumerated() {
                    let value = index < row.count ? row[index] : nil
                    dict[column] = value ?? NSNull()
                }
                return dict
            }
            guard let data = try? JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys]),
                  let string = String(data: data, encoding: .utf8) else {
                return "[]\n"
            }
            return string + "\n"
        case .sqlInsert:
            let quoteId: (String) -> String = mysql ? MySQL.identifier : Database.identifier
            let cols = result.columns.map(quoteId).joined(separator: ", ")
            let lines = result.rows.map { row -> String in
                let values = result.columns.indices.map { idx -> String in
                    sqlLiteral(idx < row.count ? row[idx] : nil)
                }.joined(separator: ", ")
                return "INSERT INTO \(quoteId(tableName)) (\(cols)) VALUES (\(values));"
            }
            return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        case .markdown:
            guard !result.columns.isEmpty else { return "" }
            let escape: (String) -> String = { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }
            let header = "| " + result.columns.map(escape).joined(separator: " | ") + " |"
            let separator = "| " + result.columns.map { _ in "---" }.joined(separator: " | ") + " |"
            let body = result.rows.map { row in
                "| " + result.columns.indices.map { idx in
                    escape((idx < row.count ? row[idx] : nil) ?? "NULL")
                }.joined(separator: " | ") + " |"
            }
            return ([header, separator] + body).joined(separator: "\n") + "\n"
        }
    }

    static func sqlLiteral(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    static func rowAsJSON(columns: [String], row: [String?]) -> String {
        var dict: [String: Any] = [:]
        for (idx, col) in columns.enumerated() {
            dict[col] = (idx < row.count ? row[idx] : nil) ?? NSNull()
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func rowAsInsert(tableName: String, columns: [String], row: [String?], mysql: Bool) -> String {
        let quoteId: (String) -> String = mysql ? MySQL.identifier : Database.identifier
        let cols = columns.map(quoteId).joined(separator: ", ")
        let values = columns.indices.map { idx in sqlLiteral(idx < row.count ? row[idx] : nil) }.joined(separator: ", ")
        return "INSERT INTO \(quoteId(tableName)) (\(cols)) VALUES (\(values));"
    }
}
