import SwiftUI

struct ExplainPlanStep: Identifiable {
    let id: Int
    let depth: Int
    let operation: String
    let target: String?
    let friendlyTitle: String
    let explanation: String
    let costStart: Double?
    let costTotal: Double?
    let rows: Int?
    let width: Int?
    let details: [String]
    let severity: Severity

    enum Severity {
        case good, neutral, warning

        var color: Color {
            switch self {
            case .good: return .green
            case .neutral: return .blue
            case .warning: return .orange
            }
        }
    }
}

enum ExplainPlanParser {
    static func isExplainResult(_ result: QueryResult) -> Bool {
        guard !result.rows.isEmpty else { return false }
        if result.columns == ["QUERY PLAN"] { return true }
        if result.columns == ["id", "parent", "notused", "detail"] { return true }
        if result.columns.contains("select_type") && result.columns.contains("table") && result.columns.contains("type") { return true }
        return false
    }

    static func parse(_ result: QueryResult) -> [ExplainPlanStep] {
        if result.columns == ["QUERY PLAN"] {
            return parsePostgres(result.rows.compactMap { $0.first ?? nil })
        }
        if result.columns == ["id", "parent", "notused", "detail"] {
            return result.rows.enumerated().compactMap { idx, row in
                guard row.count >= 4, let detail = row[3] else { return nil }
                let isScan = detail.localizedCaseInsensitiveContains("SCAN") && !detail.localizedCaseInsensitiveContains("INDEX")
                return ExplainPlanStep(
                    id: idx,
                    depth: 0,
                    operation: isScan ? "SCAN" : "SEARCH",
                    target: nil,
                    friendlyTitle: isScan ? ui("全表扫描") : ui("索引查找 / 查询步骤"),
                    explanation: detail,
                    costStart: nil,
                    costTotal: nil,
                    rows: nil,
                    width: nil,
                    details: [],
                    severity: isScan ? .warning : .good
                )
            }
        }
        // MySQL EXPLAIN
        let tableIdx = result.columns.firstIndex(of: "table") ?? 0
        let typeIdx = result.columns.firstIndex(of: "type")
        let keyIdx = result.columns.firstIndex(of: "key")
        let rowsIdx = result.columns.firstIndex(of: "rows")
        let extraIdx = result.columns.firstIndex(of: "Extra")
        return result.rows.enumerated().map { idx, row in
            let tbl = row.indices.contains(tableIdx) ? (row[tableIdx] ?? "—") : "—"
            let access = typeIdx.flatMap { row.indices.contains($0) ? row[$0] : nil } ?? "—"
            let key = keyIdx.flatMap { row.indices.contains($0) ? row[$0] : nil }
            let rowsEst = rowsIdx.flatMap { row.indices.contains($0) ? row[$0].flatMap(Int.init) : nil }
            let extra = extraIdx.flatMap { row.indices.contains($0) ? row[$0] : nil }
            let isFull = access.uppercased() == "ALL"
            var details: [String] = []
            if let key, !key.isEmpty { details.append((AppLanguage.english ? "Key: \(key)" : "使用索引：\(key)")) }
            if let extra, !extra.isEmpty { details.append(extra) }
            return ExplainPlanStep(
                id: idx,
                depth: 0,
                operation: access,
                target: tbl,
                friendlyTitle: isFull ? ui("全表扫描 (ALL)") : (AppLanguage.english ? "Access: \(access)" : "访问方式：\(access)"),
                explanation: isFull ? ui("未命中索引，将扫描整张表，大表建议检查索引。") : ui("已利用索引或高效路径读取数据。"),
                costStart: nil,
                costTotal: nil,
                rows: rowsEst,
                width: nil,
                details: details,
                severity: isFull ? .warning : .good
            )
        }
    }

    private static func parsePostgres(_ lines: [String]) -> [ExplainPlanStep] {
        var steps: [ExplainPlanStep] = []
        let costRegex = try? NSRegularExpression(pattern: #"\(cost=([0-9.]+)\.\.([0-9.]+)\s+rows=(\d+)\s+width=(\d+)\)"#)

        for line in lines {
            let leadingSpaces = line.prefix(while: { $0 == " " }).count
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let isNode = steps.isEmpty || trimmed.hasPrefix("->") || trimmed.contains("(cost=")
            if !isNode, !steps.isEmpty {
                let last = steps.removeLast()
                steps.append(ExplainPlanStep(
                    id: last.id, depth: last.depth, operation: last.operation, target: last.target,
                    friendlyTitle: last.friendlyTitle, explanation: last.explanation,
                    costStart: last.costStart, costTotal: last.costTotal, rows: last.rows, width: last.width,
                    details: last.details + [trimmed], severity: last.severity
                ))
                continue
            }

            let withoutArrow = trimmed.hasPrefix("->") ? String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces) : trimmed
            var costStart: Double?
            var costTotal: Double?
            var rowsEst: Int?
            var widthEst: Int?
            var head = withoutArrow

            if let regex = costRegex,
               let match = regex.firstMatch(in: withoutArrow, range: NSRange(withoutArrow.startIndex..., in: withoutArrow)) {
                let ns = withoutArrow as NSString
                costStart = Double(ns.substring(with: match.range(at: 1)))
                costTotal = Double(ns.substring(with: match.range(at: 2)))
                rowsEst = Int(ns.substring(with: match.range(at: 3)))
                widthEst = Int(ns.substring(with: match.range(at: 4)))
                head = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespaces)
            }

            let parts = head.components(separatedBy: " on ")
            let op = parts.first ?? head
            let target = parts.count > 1 ? parts.dropFirst().joined(separator: " on ") : nil
            let meta = describePostgresOp(op)
            let depth = max(0, leadingSpaces / 6)

            steps.append(ExplainPlanStep(
                id: steps.count,
                depth: depth,
                operation: op,
                target: target,
                friendlyTitle: meta.title,
                explanation: meta.desc,
                costStart: costStart,
                costTotal: costTotal,
                rows: rowsEst,
                width: widthEst,
                details: [],
                severity: meta.severity
            ))
        }
        return steps
    }

    private static func describePostgresOp(_ op: String) -> (title: String, desc: String, severity: ExplainPlanStep.Severity) {
        let lower = op.lowercased()
        if lower.contains("seq scan") {
            return (ui("全表扫描"), ui("顺序读取整张表数据；若表较大且有筛选条件，建议添加索引。"), .warning)
        }
        if lower.contains("index only scan") {
            return (ui("覆盖索引扫描"), ui("直接从索引返回结果，无需回表，性能最佳。"), .good)
        }
        if lower.contains("index scan") {
            return (ui("索引扫描"), ui("通过索引快速定位记录并读取数据行，效率高。"), .good)
        }
        if lower.contains("bitmap") {
            return (ui("位图索引扫描"), ui("先用索引收集行位置再批量读取数据页，适合中等比例筛选。"), .good)
        }
        if lower.contains("hash join") {
            return (ui("哈希连接"), ui("构建哈希表完成多表关联，适合大数据量等值连接。"), .neutral)
        }
        if lower.contains("nested loop") {
            return (ui("嵌套循环连接"), ui("逐行匹配关联表，适合小结果集或内表有索引的场景。"), .neutral)
        }
        if lower.contains("merge join") {
            return (ui("归并连接"), ui("按排序顺序合并两张表的数据，适合已排序结果。"), .neutral)
        }
        if lower.contains("sort") {
            return (ui("排序"), ui("对结果集按 ORDER BY 字段排序。"), .neutral)
        }
        if lower.contains("aggregate") || lower.contains("group") {
            return (ui("分组聚合"), ui("执行 COUNT / SUM / GROUP BY 等统计计算。"), .neutral)
        }
        if lower.contains("limit") {
            return (ui("限制行数"), ui("只取前 N 条结果后提前停止扫描。"), .good)
        }
        if lower == "result" {
            return (ui("常量计算"), ui("无需读取任何数据表，直接计算并返回结果。"), .good)
        }
        return (op, ui("数据库查询执行节点。"), .neutral)
    }
}

struct ExplainPlanView: View {
    let result: QueryResult
    @State private var showRaw = false

    var body: some View {
        let steps = ExplainPlanParser.parse(result)
        let maxCost = steps.compactMap(\.costTotal).max() ?? 1
        let hasSeqScan = steps.contains { $0.severity == .warning }
        let totalCost = steps.first?.costTotal
        let topRows = steps.first?.rows

        VStack(spacing: 0) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(hasSeqScan ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                    Text(hasSeqScan ? ui("包含全表扫描（大表建议检查索引）") : ui("执行路径健康"))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                if let totalCost {
                    statChip(label: ui("预估总成本"), value: String(format: "%.2f", totalCost))
                }
                if let topRows {
                    statChip(label: ui("预估返回行数"), value: "\(topRows)")
                }
                statChip(label: ui("执行步骤"), value: "\(steps.count)")
                Spacer()
                Button(showRaw ? ui("可视化视图") : ui("原始文本"), systemImage: showRaw ? "list.bullet.indent" : "doc.plaintext") {
                    showRaw.toggle()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.primary.opacity(0.025))
            Divider()

            if showRaw {
                ScrollView {
                    Text(result.rows.map { $0.compactMap { $0 }.joined(separator: "  |  ") }.joined(separator: "\n"))
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(WorkbenchPalette.canvas)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(steps) { step in
                            stepCard(step, maxCost: maxCost)
                                .padding(.leading, CGFloat(min(step.depth, 6)) * 22)
                        }
                    }
                    .padding(14)
                }
                .background(WorkbenchPalette.canvas)
            }
        }
    }

    private func statChip(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
    }

    private func stepCard(_ step: ExplainPlanStep, maxCost: Double) -> some View {
        let ratio = maxCost > 0 ? min(1, max(0.04, (step.costTotal ?? 0) / maxCost)) : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(step.friendlyTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(step.severity.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(step.severity.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                Text(step.operation)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let target = step.target {
                    Text(target)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                }
                Spacer()
                if let rows = step.rows {
                    Text((AppLanguage.english ? "\(rows) rows" : "约 \(rows) 行"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let total = step.costTotal {
                    Text((AppLanguage.english ? "Cost \(String(format: "%.2f", total))" : "成本 \(String(format: "%.2f", total))"))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                }
            }

            Text(step.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)

            if step.costTotal != nil {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.07))
                        RoundedRectangle(cornerRadius: 2).fill(step.severity.color.opacity(0.75))
                            .frame(width: geo.size.width * ratio)
                    }
                }
                .frame(height: 4)
            }

            if !step.details.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(step.details, id: \.self) { detail in
                        Text(detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(11)
        .background(Color.primary.opacity(0.028), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.07), lineWidth: 1))
    }
}
