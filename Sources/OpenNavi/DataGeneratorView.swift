import Foundation
import SwiftUI

enum GeneratorRuleKind: String, CaseIterable, Identifiable {
    case skip = "跳过（使用默认/自增）"
    case sequence = "递增整数"
    case randomInt = "随机整数"
    case randomDecimal = "随机小数"
    case randomName = "随机姓名"
    case randomEmail = "随机邮箱"
    case uuid = "UUID"
    case timestamp = "随机时间戳"
    case enumList = "枚举列表"
    case constant = "固定值"

    var id: String { rawValue }
}

struct ColumnGeneratorConfig: Identifiable, Equatable {
    let id = UUID()
    let columnName: String
    let dataType: String
    var rule: GeneratorRuleKind
    var parameter: String
    var nullPercent: Int = 0

    static func smartDefault(for column: TableDesignColumn) -> ColumnGeneratorConfig {
        let lowerName = column.name.lowercased()
        let lowerType = column.dataType.lowercased()
        if column.autoIncrement || lowerType.contains("serial") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .skip, parameter: "")
        }
        if lowerName.contains("email") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .randomEmail, parameter: "example.com")
        }
        if lowerName.contains("uuid") || lowerType.contains("uuid") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .uuid, parameter: "")
        }
        if lowerName.contains("name") || lowerName.contains("user") || lowerName.contains("title") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .randomName, parameter: "")
        }
        if lowerName.contains("time") || lowerName.contains("date") || lowerType.contains("time") || lowerType.contains("date") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .timestamp, parameter: "30")
        }
        if lowerName.contains("status") || lowerName.contains("state") || lowerName.contains("type") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .enumList, parameter: "active,pending,closed")
        }
        if lowerType.contains("bool") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .enumList, parameter: "true,false")
        }
        if lowerType.contains("int") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: column.primaryKey ? .sequence : .randomInt, parameter: column.primaryKey ? "1000" : "1..1000")
        }
        if lowerType.contains("dec") || lowerType.contains("num") || lowerType.contains("real") || lowerType.contains("double") || lowerType.contains("float") {
            return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .randomDecimal, parameter: "10..999")
        }
        return ColumnGeneratorConfig(columnName: column.name, dataType: column.dataType, rule: .constant, parameter: "sample")
    }
}

enum DataGeneratorEngine {
    private static let firstNames = ["陈", "林", "王", "张", "李", "刘", "周", "吴", "赵", "孙", "杨", "黄"]
    private static let givenNames = ["浩", "明", "宇", "晨", "欣", "婷", "嘉", "伟", "杰", "雪", "帆", "宁"]
    private static let englishPrefixes = ["alex", "emma", "liam", "olivia", "noah", "ava", "lucas", "mia", "ethan", "sophia"]

    static func generateRows(configs: [ColumnGeneratorConfig], count: Int) -> (columns: [String], rows: [[String?]]) {
        let active = configs.filter { $0.rule != .skip }
        let columns = active.map(\.columnName)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withSpaceBetweenDateAndTime, .withColonSeparatorInTime]

        var rows: [[String?]] = []
        rows.reserveCapacity(count)
        for idx in 0..<count {
            var row: [String?] = []
            for cfg in active {
                if cfg.nullPercent > 0 && Int.random(in: 1...100) <= cfg.nullPercent {
                    row.append(nil)
                    continue
                }
                row.append(value(for: cfg, rowIndex: idx, formatter: formatter))
            }
            rows.append(row)
        }
        return (columns, rows)
    }

    private static func value(for cfg: ColumnGeneratorConfig, rowIndex: Int, formatter: ISO8601DateFormatter) -> String {
        switch cfg.rule {
        case .skip:
            return ""
        case .sequence:
            let start = Int(cfg.parameter.trimmingCharacters(in: .whitespaces)) ?? 1
            return "\(start + rowIndex)"
        case .randomInt:
            let (low, high) = parseRange(cfg.parameter, defaultLow: 1, defaultHigh: 1000)
            return "\(Int.random(in: low...high))"
        case .randomDecimal:
            let (low, high) = parseRange(cfg.parameter, defaultLow: 1, defaultHigh: 1000)
            let val = Double.random(in: Double(low)...Double(high))
            return String(format: "%.2f", val)
        case .randomName:
            return (firstNames.randomElement() ?? "张") + (givenNames.randomElement() ?? "明")
        case .randomEmail:
            let domain = cfg.parameter.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = domain.isEmpty ? "example.com" : domain
            return "\(englishPrefixes.randomElement() ?? "user")\(Int.random(in: 100...9999))@\(suffix)"
        case .uuid:
            return UUID().uuidString.lowercased()
        case .timestamp:
            let days = max(1, Int(cfg.parameter.trimmingCharacters(in: .whitespaces)) ?? 30)
            let offset = -Double.random(in: 0...(Double(days) * 86400))
            return formatter.string(from: Date().addingTimeInterval(offset))
        case .enumList:
            let items = cfg.parameter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return items.randomElement() ?? "value"
        case .constant:
            return cfg.parameter
        }
    }

    private static func parseRange(_ text: String, defaultLow: Int, defaultHigh: Int) -> (Int, Int) {
        let parts = text.replacingOccurrences(of: "..", with: ",").replacingOccurrences(of: "-", with: ",")
            .split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if parts.count >= 2 {
            return (min(parts[0], parts[1]), max(parts[0], parts[1]))
        }
        return (defaultLow, defaultHigh)
    }

    static func buildInsertSQL(table: DatabaseObject, engine: WorkbenchState.ConnectionKind, columns: [String], rows: [[String?]]) -> String {
        guard !columns.isEmpty, !rows.isEmpty else { return "" }
        let isMySQL = engine == .mysql
        let quoteId: (String) -> String = isMySQL ? MySQL.identifier : Database.identifier
        let target = isMySQL ? MySQL.qualified(table) : table.qualifiedName
        let colList = columns.map(quoteId).joined(separator: ", ")
        let statements = rows.map { row in
            let vals = row.map { ResultExporter.sqlLiteral($0) }.joined(separator: ", ")
            return "INSERT INTO \(target) (\(colList)) VALUES (\(vals));"
        }
        let begin = isMySQL ? "START TRANSACTION;" : "BEGIN;"
        return ([begin] + statements + ["COMMIT;"]).joined(separator: "\n")
    }
}

struct DataGeneratorPayload: Identifiable {
    let id = UUID()
    let engine: WorkbenchState.ConnectionKind
    let table: DatabaseObject
    let configs: [ColumnGeneratorConfig]
}

final class DataGeneratorViewModel: ObservableObject {
    @Published var configs: [ColumnGeneratorConfig]
    @Published var rowCount: Int = 50
    @Published var previewRows: [[String?]] = []
    @Published var previewColumns: [String] = []
    @Published var running = false
    @Published var errorMessage: String?

    init(configs: [ColumnGeneratorConfig]) {
        self.configs = configs
        regeneratePreview()
    }

    func regeneratePreview() {
        let sample = DataGeneratorEngine.generateRows(configs: configs, count: 5)
        previewColumns = sample.columns
        previewRows = sample.rows
    }
}

struct DataGeneratorView: View {
    @Environment(\.dismiss) private var dismiss
    let payload: DataGeneratorPayload
    @StateObject private var vm: DataGeneratorViewModel
    let executeSQL: @MainActor (String, Int) async throws -> Void

    init(payload: DataGeneratorPayload, executeSQL: @escaping @MainActor (String, Int) async throws -> Void) {
        self.payload = payload
        _vm = StateObject(wrappedValue: DataGeneratorViewModel(configs: payload.configs))
        self.executeSQL = executeSQL
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label((AppLanguage.english ? "Data Generator · \(payload.table.label)" : "数据生成器 · \(payload.table.label)"), systemImage: "wand.and.stars").font(.title3.weight(.semibold))
                Spacer()
                HStack(spacing: 6) {
                    Text(ui("生成行数")).font(.caption).foregroundStyle(.secondary)
                    WorkbenchChoice(ui("行数"), selection: $vm.rowCount, showTitle: false, display: { Text(String(vm.rowCount)) }) {
                        Text(ui("10 行")).tag(10)
                        Text(ui("50 行")).tag(50)
                        Text(ui("100 行")).tag(100)
                        Text(ui("500 行")).tag(500)
                        Text(ui("1000 行")).tag(1000)
                    }.labelsHidden().frame(width: 100)
                }
                Button(ui("刷新预览"), systemImage: "arrow.clockwise") { vm.regeneratePreview() }
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()

            VSplitView {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(ui("列名")).frame(width: 150, alignment: .leading)
                        Text(ui("类型")).frame(width: 120, alignment: .leading)
                        Text(ui("生成规则")).frame(width: 185, alignment: .leading)
                        Text(ui("参数（范围 / 枚举 / 域名 / 起始值）")).frame(maxWidth: .infinity, alignment: .leading)
                        Text("NULL%").frame(width: 65, alignment: .center)
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach($vm.configs) { $cfg in
                                HStack(spacing: 8) {
                                    Text(cfg.columnName).font(.system(.callout, design: .monospaced)).frame(width: 150, alignment: .leading).lineLimit(1)
                                    Text(cfg.dataType).font(.caption).foregroundStyle(.secondary).frame(width: 120, alignment: .leading).lineLimit(1)
                                    WorkbenchChoice("", selection: $cfg.rule, showTitle: false, display: { Text(ui(cfg.rule.rawValue)) }) {
                                        ForEach(GeneratorRuleKind.allCases) { rule in
                                            Text(ui(rule.rawValue)).tag(rule)
                                        }
                                    }.labelsHidden().frame(width: 185)
                                    TextField(ui("规则参数"), text: $cfg.parameter)
                                        .textFieldStyle(.roundedBorder)
                                        .disabled(cfg.rule == .skip || cfg.rule == .uuid || cfg.rule == .randomName)
                                    TextField("0", value: $cfg.nullPercent, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 65)
                                        .disabled(cfg.rule == .skip)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 6)
                                Divider()
                            }
                        }
                    }
                }.frame(minHeight: 220)

                VStack(alignment: .leading, spacing: 6) {
                    Text(ui("前 5 行样例预览")).font(.headline)
                    ScrollView([.horizontal, .vertical]) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                ForEach(vm.previewColumns, id: \.self) { col in
                                    Text(col).font(.caption.weight(.semibold))
                                        .padding(.horizontal, 8).frame(width: 145, height: 24, alignment: .leading)
                                    Divider()
                                }
                            }.background(Color(nsColor: .controlBackgroundColor))
                            Divider()
                            ForEach(vm.previewRows.indices, id: \.self) { rIdx in
                                HStack(spacing: 0) {
                                    ForEach(vm.previewRows[rIdx].indices, id: \.self) { cIdx in
                                        Text(vm.previewRows[rIdx][cIdx] ?? "NULL")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(vm.previewRows[rIdx][cIdx] == nil ? .secondary : .primary)
                                            .lineLimit(1)
                                            .padding(.horizontal, 8).frame(width: 145, height: 22, alignment: .leading)
                                        Divider()
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                }
                .padding(14)
                .frame(minHeight: 150, idealHeight: 185)
            }
            Divider()
            HStack {
                if let err = vm.errorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                if vm.running { ProgressView().controlSize(.small) }
                Button(ui("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button((AppLanguage.english ? "Generate and insert \(vm.rowCount) rows" : "生成并写入 \(vm.rowCount) 行"), systemImage: "play.fill") {
                    vm.running = true
                    vm.errorMessage = nil
                    let generated = DataGeneratorEngine.generateRows(configs: vm.configs, count: vm.rowCount)
                    let sql = DataGeneratorEngine.buildInsertSQL(table: payload.table, engine: payload.engine, columns: generated.columns, rows: generated.rows)
                    Task { @MainActor in
                        defer { vm.running = false }
                        do {
                            try await executeSQL(sql, generated.rows.count)
                            dismiss()
                        } catch {
                            vm.errorMessage = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(WorkbenchButtonStyle(primary: true))
                .disabled(vm.running || vm.configs.allSatisfy { $0.rule == .skip })
            }
            .padding(16).background(WorkbenchPalette.canvas)
        }
        .frame(width: 920, height: 640)
    }
}
