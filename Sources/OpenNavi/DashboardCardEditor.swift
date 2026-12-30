import SwiftUI

struct ChartSource: Codable, Equatable {
    var schema: String?
    var table: String
    var category: String
    var metric: String
    var view: Bool

    var object: DatabaseObject { DatabaseObject(schema: schema, name: table, isView: view) }
    func query(mysql: Bool, aggregate: DashboardCard.Aggregate) -> String {
        let quote = mysql ? MySQL.identifier : Database.identifier
        let target = mysql ? MySQL.qualified(object) : object.qualifiedName
        let fn: String
        switch aggregate {
        case .count: fn = "COUNT(*)"
        case .sum: fn = "SUM(" + quote(metric) + ")"
        case .average: fn = "AVG(" + quote(metric) + ")"
        case .minimum: fn = "MIN(" + quote(metric) + ")"
        case .maximum: fn = "MAX(" + quote(metric) + ")"
        }
        return "SELECT \(quote(category)) AS chart_category, \(fn) AS chart_value\nFROM \(target)\nGROUP BY 1 ORDER BY 1 LIMIT 100"
    }
}

struct DashboardCardEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var card: DashboardCard
    @State private var guided: Bool
    @State private var table: DatabaseObject?
    @State private var fields: [String] = []
    @State private var category: String
    @State private var metric: String
    @State private var error = ""
    let objects: [DatabaseObject]
    let mysql: Bool
    let run: @MainActor (String) async throws -> QueryResult
    let save: (DashboardCard) -> Void
    let remove: () -> Void

    init(card: DashboardCard, objects: [DatabaseObject], mysql: Bool, run: @escaping @MainActor (String) async throws -> QueryResult, save: @escaping (DashboardCard) -> Void, remove: @escaping () -> Void) {
        _card = State(initialValue: card)
        _guided = State(initialValue: card.source != nil)
        _table = State(initialValue: card.source?.object ?? objects.first)
        _category = State(initialValue: card.source?.category ?? "")
        _metric = State(initialValue: card.source?.metric ?? "")
        self.objects = objects; self.mysql = mysql; self.run = run; self.save = save; self.remove = remove
    }

    private var source: ChartSource? {
        guard let table, objects.contains(table), fields.contains(category),
              card.aggregate == .count || fields.contains(metric) else { return nil }
        return ChartSource(schema: table.schema, table: table.name, category: category, metric: metric, view: table.isView)
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(ui("配置图表"), systemImage: "chart.bar.fill").font(.title2.bold())
            Form {
                WorkbenchField(ui("标题"), text: $card.title)
                WorkbenchChoice(ui("图表"), selection: $card.kind, display: { Label(card.kind.caption, systemImage: card.kind.symbol) }) {
                    ForEach(DashboardCard.Kind.allCases, id: \.self) { kind in
                        Label(kind.caption, systemImage: kind.symbol).tag(kind)
                    }
                }
                WorkbenchChoice(ui("聚合"), selection: $card.aggregate, display: { Text(card.aggregateLabel) }) {
                    Text(ui("求和")).tag(DashboardCard.Aggregate.sum)
                    Text(ui("平均")).tag(DashboardCard.Aggregate.average)
                    Text(ui("计数")).tag(DashboardCard.Aggregate.count)
                    Text(ui("最小值")).tag(DashboardCard.Aggregate.minimum)
                    Text(ui("最大值")).tag(DashboardCard.Aggregate.maximum)
                }
                LabeledContent(ui("数据源")) {
                WorkbenchSegments(ui("数据源"), selection: $guided, items: [false,true]) { $0 ? ui("选择表与字段") : ui("手写 SQL") }
                    .frame(width: 255)
                }
                if guided {
                    WorkbenchChoice(ui("表 / 视图"), selection: $table, display: { Text(table?.label ?? "—") }) {
                        ForEach(objects, id: \.self) { item in Text(item.label).tag(Optional(item)) }
                    }
                    WorkbenchChoice(ui("分类列"), selection: $category, display: { Text(category) }) {
                        ForEach(fields, id: \.self) { Text($0).tag($0) }
                    }
                    if card.aggregate != .count {
                        WorkbenchChoice(ui("数值列"), selection: $metric, display: { Text(metric) }) {
                            ForEach(fields, id: \.self) { Text($0).tag($0) }
                        }
                    }
                } else {
                    WorkbenchField(ui("分类列"), text: $card.categoryColumn, prompt: ui("默认第一列"))
                    WorkbenchField(ui("数值列"), text: $card.valueColumn, prompt: ui("默认第二列"))
                }
                WorkbenchField(ui("筛选文本"), text: $card.filter, prompt: ui("可选"))
            }
            if guided {
                Text(error.isEmpty ? ui("数据库按分类聚合，最多显示 100 类") : error).foregroundStyle(.secondary)
                Text(source?.query(mysql: mysql, aggregate: card.aggregate) ?? "").textSelection(.enabled).font(.body.monospaced())
            } else {
                TextEditor(text: $card.sql).font(.body.monospaced()).frame(minHeight: 125)
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Button(ui("删除图表"), role: .destructive) { remove(); dismiss() }
                Spacer()
                Button(ui("取消")) { dismiss() }
                Button(ui("保存")) {
                    var result = card
                    result.source = guided ? source : nil
                    if let source = result.source {
                        result.sql = source.query(mysql: mysql, aggregate: card.aggregate)
                        result.categoryColumn = "chart_category"; result.valueColumn = "chart_value"
                    }
                    save(result); dismiss()
                }.buttonStyle(WorkbenchButtonStyle(primary: true)).disabled(guided ? source == nil : card.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 590, height: 570)
        .task(id: guided ? table : nil) {
            guard guided else { return }
            fields = []
            guard let table, objects.contains(table) else { error = ui("请连接数据库并选择一张可用的表"); return }
            error = ""
            do {
                let name = mysql ? MySQL.qualified(table) : table.qualifiedName
                let columns = try await run("SELECT * FROM " + name + " LIMIT 0").columns
                guard !Task.isCancelled else { return }
                fields = columns
                if !fields.contains(category) { category = fields.first ?? "" }
                if !fields.contains(metric) { metric = fields.dropFirst().first ?? category }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
