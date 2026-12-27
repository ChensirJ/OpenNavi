import AppKit
import Foundation
import SwiftUI

struct QueryHistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    let sql: String
    let connection: String
    let engine: String
    let timestamp: Date
    let durationMs: Int
    let rowCount: Int
    let succeeded: Bool
    let errorMessage: String?
}

final class QueryHistoryStore: ObservableObject {
    static let shared = QueryHistoryStore()
    private let url: URL
    private let maxEntries = 300

    @Published private(set) var entries: [QueryHistoryEntry] = []

    init(url: URL = OpenNaviStorage.location("QueryHistory.json")) {
        self.url = url
        entries = load()
    }

    func record(sql: String, connection: String, engine: String, durationMs: Int, rowCount: Int, succeeded: Bool, errorMessage: String? = nil) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = QueryHistoryEntry(sql: trimmed, connection: connection, engine: engine, timestamp: Date(),
                                      durationMs: durationMs, rowCount: rowCount, succeeded: succeeded, errorMessage: errorMessage)
        entries.insert(entry, at: 0)
        if entries.count > maxEntries { entries = Array(entries.prefix(maxEntries)) }
        persist()
    }

    func remove(_ id: UUID) { entries.removeAll { $0.id == id }; persist() }

    func clear() {
        entries = []
        persist()
    }

    private func load() -> [QueryHistoryEntry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([QueryHistoryEntry].self, from: data) else { return [] }
        return decoded
    }

    private func persist() {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

final class QueryHistoryViewModel: ObservableObject {
    enum StatusFilter: String, CaseIterable { case all = "全部", success = "成功", failed = "失败" }
    @Published var search = ""
    @Published var filterStatus: StatusFilter = .all
}

struct QueryHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store = QueryHistoryStore.shared
    @StateObject private var vm = QueryHistoryViewModel()
    let onUseSQL: (String) -> Void

    private var filtered: [QueryHistoryEntry] {
        store.entries.filter { entry in
            let statusMatch: Bool
            switch vm.filterStatus {
            case .all: statusMatch = true
            case .success: statusMatch = entry.succeeded
            case .failed: statusMatch = !entry.succeeded
            }
            let textMatch = vm.search.isEmpty || entry.sql.localizedCaseInsensitiveContains(vm.search) || entry.connection.localizedCaseInsensitiveContains(vm.search)
            return statusMatch && textMatch
        }
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(ui("查询历史"), systemImage: "clock.arrow.circlepath").font(.title3.weight(.semibold))
                Spacer()
                WorkbenchSegments(ui("状态"), selection: $vm.filterStatus, items: QueryHistoryViewModel.StatusFilter.allCases) { ui($0.rawValue) }
                    .frame(width: 187)
                TextField(ui("搜索 SQL 或连接"), text: $vm.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                Button(ui("清空"), role: .destructive) { store.clear() }.disabled(store.entries.isEmpty)
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()
            if filtered.isEmpty {
                ContentUnavailableView(ui("暂无查询历史"), systemImage: "clock",
                                       description: Text(ui("在 SQL 编辑器运行查询后会自动记录耗时与结果。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(entry.succeeded ? .green : .red)
                            Text(entry.engine).font(.caption.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                            Text(entry.connection).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(entry.durationMs) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if entry.succeeded {
                                Text((AppLanguage.english ? "\(entry.rowCount) rows" : "\(entry.rowCount) 行")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text(entry.timestamp.formatted(AppLanguage.dateTime))
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        Text(entry.sql)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(4)
                            .textSelection(.enabled)
                        if let err = entry.errorMessage {
                            Text(err).font(.caption).foregroundStyle(.red).lineLimit(2)
                        }
                        HStack {
                            Button(ui("复制"), systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.sql, forType: .string)
                            }.buttonStyle(WorkbenchButtonStyle())
                            Button(ui("删除"), systemImage: "trash", role: .destructive) { store.remove(entry.id) }.buttonStyle(WorkbenchButtonStyle())
                            Button(ui("载入编辑器"), systemImage: "arrow.up.forward.app") {
                                onUseSQL(entry.sql)
                                dismiss()
                            }.buttonStyle(WorkbenchButtonStyle())
                        }.controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 820, height: 560)
    }
}

struct SQLSnippet: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var category: String
    var sql: String
    var builtIn: Bool = false
}

final class SQLSnippetStore: ObservableObject {
    static let shared = SQLSnippetStore()
    private let url = OpenNaviStorage.location("SQLSnippets.json")

    static let defaults: [SQLSnippet] = [
        SQLSnippet(title: ui("分页查询"), category: ui("查询"), sql: "SELECT *\nFROM table_name\nORDER BY id DESC\nLIMIT 50 OFFSET 0;", builtIn: true),
        SQLSnippet(title: ui("分组统计与过滤"), category: ui("分析"), sql: "SELECT category, COUNT(*) AS total, SUM(amount) AS sum_amount\nFROM table_name\nGROUP BY category\nHAVING COUNT(*) > 1\nORDER BY total DESC;", builtIn: true),
        SQLSnippet(title: ui("窗口函数排名 (ROW_NUMBER)"), category: ui("分析"), sql: "SELECT *,\n       ROW_NUMBER() OVER (PARTITION BY group_col ORDER BY score DESC) AS rn\nFROM table_name;", builtIn: true),
        SQLSnippet(title: ui("CTE 公用表表达式"), category: ui("查询"), sql: "WITH filtered AS (\n    SELECT *\n    FROM table_name\n    WHERE status = 'active'\n)\nSELECT * FROM filtered LIMIT 100;", builtIn: true),
        SQLSnippet(title: ui("左连接查询 (LEFT JOIN)"), category: ui("查询"), sql: "SELECT a.*, b.name AS related_name\nFROM table_a AS a\nLEFT JOIN table_b AS b ON b.a_id = a.id\nLIMIT 100;", builtIn: true),
        SQLSnippet(title: ui("查找重复记录"), category: ui("数据排查"), sql: "SELECT email, COUNT(*) AS duplicates\nFROM users\nGROUP BY email\nHAVING COUNT(*) > 1;", builtIn: true),
        SQLSnippet(title: ui("创建索引"), category: "DDL", sql: "CREATE INDEX idx_table_column ON table_name (column_name);", builtIn: true),
        SQLSnippet(title: ui("事务模板"), category: ui("事务"), sql: "BEGIN;\n\nUPDATE table_name\nSET column_name = 'value'\nWHERE id = 1;\n\nCOMMIT;", builtIn: true)
    ]

    @Published private(set) var customSnippets: [SQLSnippet] = []

    @Published private var hidden = UserDefaults.standard.stringArray(forKey: "hiddenBuiltinSQL") ?? []
    // Previous versions saved localized titles. Recognize either language;
    // new preferences use the SQL template so switching languages is stable.
    var allSnippets: [SQLSnippet] {
        customSnippets + Self.defaults.filter { snippet in
            !hidden.contains { key in
                key == snippet.sql || key == snippet.title ||
                AppLanguage.translations[key] == snippet.title ||
                AppLanguage.translations[snippet.title] == key
            }
        }
    }
    func restoreDefaults() { hidden = []; UserDefaults.standard.removeObject(forKey: "hiddenBuiltinSQL") }
    var hasHidden: Bool { !hidden.isEmpty }

    init() {
        customSnippets = load()
    }

    func add(title: String, category: String, sql: String) {
        let snippet = SQLSnippet(title: title, category: category.isEmpty ? ui("自定义") : category, sql: sql, builtIn: false)
        customSnippets.insert(snippet, at: 0)
        persist()
    }

    func remove(_ id: UUID) {
        if let item = Self.defaults.first(where: { $0.id == id }) {
            hidden.append(item.sql)
            UserDefaults.standard.set(hidden, forKey: "hiddenBuiltinSQL")
            return
        }
        customSnippets.removeAll { $0.id == id }
        persist()
    }

    private func load() -> [SQLSnippet] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SQLSnippet].self, from: data) else { return [] }
        return decoded
    }

    private func persist() {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(customSnippets) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

final class SQLSnippetsViewModel: ObservableObject {
    @Published var search = ""
    @Published var newTitle = ""
    @Published var newCategory = ui("自定义")
    @Published var newSQL = ""
    @Published var showAdd = false
}

struct SQLSnippetsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store = SQLSnippetStore.shared
    @StateObject private var vm = SQLSnippetsViewModel()
    let onInsert: (String) -> Void

    private var filtered: [SQLSnippet] {
        store.allSnippets.filter {
            vm.search.isEmpty || $0.title.localizedCaseInsensitiveContains(vm.search) || $0.sql.localizedCaseInsensitiveContains(vm.search) || $0.category.localizedCaseInsensitiveContains(vm.search)
        }
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(ui("SQL 代码片段"), systemImage: "text.badge.star").font(.title3.weight(.semibold))
                Spacer()
                TextField(ui("搜索片段"), text: $vm.search).textFieldStyle(.roundedBorder).frame(width: 180)
                if store.hasHidden { Button(ui("恢复内置")) { store.restoreDefaults() } }
                Button(ui("新建片段"), systemImage: "plus") { vm.showAdd.toggle() }
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()
            if vm.showAdd {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField(ui("片段标题"), text: $vm.newTitle).textFieldStyle(.roundedBorder)
                        TextField(ui("分类"), text: $vm.newCategory).textFieldStyle(.roundedBorder).frame(width: 130)
                    }
                    TextEditor(text: $vm.newSQL)
                        .font(.system(.callout, design: .monospaced))
                        .frame(height: 90)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    HStack {
                        Spacer()
                        Button(ui("取消")) { vm.showAdd = false }
                        Button(ui("保存片段")) {
                            store.add(title: vm.newTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                                      category: vm.newCategory.trimmingCharacters(in: .whitespacesAndNewlines),
                                      sql: vm.newSQL)
                            vm.newTitle = ""; vm.newSQL = ""; vm.showAdd = false
                        }
                        .buttonStyle(WorkbenchButtonStyle(primary: true))
                        .disabled(vm.newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.newSQL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
            }
            List(filtered) { snippet in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(snippet.title).font(.headline)
                        Text(snippet.category).font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    Text(snippet.sql)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                    HStack {
                        Button(ui("复制"), systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(snippet.sql, forType: .string)
                        }
                        Button(ui("删除"), systemImage: "trash", role: .destructive) { store.remove(snippet.id) }
                        Button(ui("插入编辑器"), systemImage: "arrow.up.forward.app") {
                            onInsert(snippet.sql)
                            dismiss()
                        }.buttonStyle(WorkbenchButtonStyle())
                    }.buttonStyle(WorkbenchButtonStyle()).controlSize(.small)
                }
                .padding(.vertical, 4)
            }
        }
        .frame(width: 780, height: 540)
    }
}

struct CellInspectorPayload: Identifiable {
    let id = UUID()
    let column: String
    let rowNumber: Int
    let value: String?
}

final class CellInspectorViewModel: ObservableObject {
    @Published var prettyJSON = true
}

struct CellInspectorView: View {
    @Environment(\.dismiss) private var dismiss
    let payload: CellInspectorPayload
    @StateObject private var vm = CellInspectorViewModel()

    private var formattedJSON: String? {
        guard let raw = payload.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("{") || raw.hasPrefix("["),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: pretty, encoding: .utf8) else { return nil }
        return text
    }

    private var displayedText: String {
        if let json = formattedJSON, vm.prettyJSON { return json }
        return payload.value ?? "NULL"
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label((AppLanguage.english ? "Cell · Row \(payload.rowNumber) · \(payload.column)" : "单元格检视 · 第 \(payload.rowNumber) 行 · \(payload.column)"), systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                Spacer()
                if formattedJSON != nil {
                    Toggle(ui("格式化 JSON"), isOn: $vm.prettyJSON).toggleStyle(.switch).controlSize(.small)
                }
                Button(ui("关闭")) { dismiss() }
            }
            ScrollView {
                Text(displayedText)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(payload.value == nil ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            HStack {
                if let val = payload.value {
                    Text((AppLanguage.english ? "\(val.count) characters · \(val.utf8.count) bytes" : "\(val.count) 字符 · \(val.utf8.count) 字节")).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(ui("NULL 值")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(ui("复制内容"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayedText, forType: .string)
                }
                Button(ui("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 620, height: 420)
    }
}
