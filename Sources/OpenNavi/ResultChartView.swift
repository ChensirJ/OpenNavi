import Charts
import SwiftUI

struct ChartPoint: Identifiable {
    let id: Int
    let category: String
    let value: Double
}

struct ResultChartView: View {
    let result: QueryResult
    @Binding var chartKind: ChartKind

    enum ChartKind: String, CaseIterable {
        case bar = "柱状图", line = "折线图", area = "面积图", scatter = "散点图", pie = "饼图", ring = "环形图", horizontal = "条形图"
        var symbol: String {
            switch self {
            case .bar: return "chart.bar.fill"
            case .line: return "chart.xyaxis.line"
            case .area: return "waveform.path.ecg.rectangle"
            case .scatter: return "circle.grid.3x3.fill"
            case .pie: return "chart.pie.fill"
            case .ring: return "circle.circle"
            case .horizontal: return "chart.bar.xaxis"
            }
        }
    }
    @State private var metric = -1
    @State private var category = 0

    static func canChart(_ result: QueryResult) -> Bool {
        guard result.columns.count >= 2, !result.rows.isEmpty else { return false }
        return result.columns.indices.contains { i in
            result.rows.prefix(100).contains { row in
                row.indices.contains(i) && Double(row[i] ?? "")?.isFinite == true
            }
        }
    }

    private var numeric: [Int] {
        result.columns.indices.filter { i in
            result.rows.prefix(100).contains { row in
                row.indices.contains(i) && Double(row[i] ?? "")?.isFinite == true
            }
        }
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        let options = numeric
        let x = result.columns.indices.contains(category) ? category : 0
        let y = options.contains(metric) ? metric : options.first(where: { $0 != x }) ?? options.first ?? -1
        let data = result.rows.prefix(100).enumerated().compactMap { i, row -> ChartPoint? in
            guard row.indices.contains(y), row.indices.contains(x), let value = Double(row[y] ?? ""), value.isFinite else { return nil }
            return ChartPoint(id: i, category: row[x] ?? "NULL", value: value)
        }
        VStack(spacing: 12) {
            if result.columns.count < 2 || options.isEmpty {
                ContentUnavailableView(ui("没有可绘制的数值列"), systemImage: "chart.bar.xaxis", description: Text(ui("结果至少需要两列，并且包含数字列。")))
            } else {
                HStack {
                    WorkbenchChoice(ui("分类"), selection: Binding(get: { x }, set: { category = $0 }), display: { Text(result.columns[x]) }) {
                        ForEach(result.columns.indices, id: \.self) { i in Text(result.columns[i]).tag(i) }
                    }
                    WorkbenchChoice(ui("数值"), selection: Binding(get: { y }, set: { metric = $0 }), display: { Text(y >= 0 ? result.columns[y] : "—") }) {
                        ForEach(options, id: \.self) { i in Text(result.columns[i]).tag(i) }
                    }
                    WorkbenchChoice(ui("图表类型"), selection: $chartKind, showTitle: false, display: { Label(ui(chartKind.rawValue), systemImage: chartKind.symbol) }) {
                        ForEach(ChartKind.allCases, id: \.self) { Label(ui($0.rawValue), systemImage: $0.symbol).tag($0) }
                    }.labelsHidden().frame(width: 120)
                }.frame(maxWidth: 480).frame(maxWidth: .infinity, alignment: .leading)
                if (chartKind == .pie || chartKind == .ring) && (data.contains { $0.value < 0 } || !data.contains { $0.value > 0 }) {
                    Text(ui("占比图需要非负数值，且合计大于零。"))
                } else { WorkbenchPlot(data: data, chartKind: chartKind) }
                if result.rows.count > 100 { Text(ui("图表仅使用前 100 行")).font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}

struct WorkbenchPlot: View {
    let data: [ChartPoint]
    let chartKind: ResultChartView.ChartKind

    var body: some View {
        Chart(data) { point in
            let x = PlottableValue.value(ui("分类"), point.category)
            let y = PlottableValue.value(ui("数值"), point.value)
            switch chartKind {
            case .bar: BarMark(x: x, y: y).foregroundStyle(Color.blue)
            case .horizontal: BarMark(x: y, y: x).foregroundStyle(Color.blue)
            case .line:
                LineMark(x: x, y: y).foregroundStyle(Color.blue)
                PointMark(x: x, y: y).foregroundStyle(Color.blue)
            case .area:
                AreaMark(x: x, y: y).foregroundStyle(Color.blue.opacity(0.22))
                LineMark(x: x, y: y).foregroundStyle(Color.blue)
            case .scatter: PointMark(x: x, y: y).foregroundStyle(Color.blue)
            case .pie, .ring:
                SectorMark(angle: y, innerRadius: .ratio(chartKind == .ring ? 0.58 : 0))
                    .foregroundStyle(by: x)
            }
        }
    }
}
