import Charts
import Foundation
import SwiftUI

struct DashboardCard: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable { case bar, line, area, donut, pie, scatter, horizontal }
    enum Aggregate: String, Codable, CaseIterable { case sum, average, count, minimum, maximum }
    var id = UUID()
    var title = ui("新图表")
    var sql = "SELECT 1 AS category, 0 AS value;"
    var kind: Kind = .bar
    var categoryColumn = ""
    var valueColumn = ""
    var aggregate: Aggregate = .sum
    var aggregateLabel: String {
        switch aggregate {
        case .sum: return ui("求和")
        case .average: return ui("平均")
        case .count: return ui("计数")
        case .minimum: return ui("最小值")
        case .maximum: return ui("最大值")
        }
    }
    var filter = ""
    var source: ChartSource?
}

struct Dashboard: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ui("新仪表板")
    var cards: [DashboardCard] = []
}

final class DashboardStore {
    static let shared = DashboardStore()
    private let url = OpenNaviStorage.location("Dashboards.json")

    func load() -> [Dashboard] {
        guard let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode([Dashboard].self, from: data) else { return [] }
        return value
    }

    func save(_ dashboards: [Dashboard]) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(dashboards).write(to: url, options: .atomic)
    }
}

struct DashboardPoint: Identifiable {
    let id = UUID()
    let category: String
    let value: Double
}

enum DashboardData {
    static func points(_ result: QueryResult, card: DashboardCard) -> [DashboardPoint] {
        guard !result.columns.isEmpty else { return [] }
        let categoryIndex = result.columns.firstIndex(of: card.categoryColumn) ?? 0
        let valueIndex = result.columns.firstIndex(of: card.valueColumn) ?? (result.columns.count > 1 ? 1 : 0)
        let values = result.rows.filter { row in
            card.filter.isEmpty || row.contains { ($0 ?? "").localizedCaseInsensitiveContains(card.filter) }
        }
        let grouped = Dictionary(grouping: values) { row in row.indices.contains(categoryIndex) ? (row[categoryIndex] ?? "NULL") : "NULL" }
        return grouped.keys.sorted().prefix(100).compactMap { category in
            let rows = grouped[category] ?? []
            let numbers = rows.compactMap { $0.indices.contains(valueIndex) ? Double($0[valueIndex] ?? "") : nil }
            let value: Double?
            switch card.source == nil ? card.aggregate : .sum {
            case .sum: value = numbers.isEmpty ? nil : numbers.reduce(0, +)
            case .average: value = numbers.isEmpty ? nil : numbers.reduce(0, +) / Double(numbers.count)
            case .count: value = Double(rows.count)
            case .minimum: value = numbers.min()
            case .maximum: value = numbers.max()
            }
            return value.map { DashboardPoint(category: category, value: $0) }
        }
    }
}

final class DashboardState: ObservableObject {
    @Published var dashboards: [Dashboard] = DashboardStore.shared.load()
    @Published var selectedID: UUID?
    @Published var editing: DashboardCard?
    @Published var results: [UUID: QueryResult] = [:]
    @Published var cardErrors: [UUID: String] = [:]
    @Published var message = ""

    var selected: Dashboard? { dashboards.first { $0.id == selectedID } }

    func select(_ dashboard: Dashboard?) { selectedID = dashboard?.id }
    func add() {
        let dashboard = Dashboard(name: (AppLanguage.english ? "Dashboard \(dashboards.count + 1)" : "仪表板 \(dashboards.count + 1)"), cards: [DashboardCard()])
        dashboards.append(dashboard); selectedID = dashboard.id; persist()
    }
    func addCard() {
        guard let index = dashboards.firstIndex(where: { $0.id == selectedID }) else { return }
        let card = DashboardCard(); dashboards[index].cards.append(card); persist(); editing = card
    }
    func update(_ card: DashboardCard) {
        guard let dashboardIndex = dashboards.firstIndex(where: { $0.id == selectedID }),
              let cardIndex = dashboards[dashboardIndex].cards.firstIndex(where: { $0.id == card.id }) else { return }
        dashboards[dashboardIndex].cards[cardIndex] = card; persist()
    }
    func arrange(_ card: DashboardCard, offset: Int) {
        guard let i = dashboards.firstIndex(where: { $0.id == selectedID }),
              let j = dashboards[i].cards.firstIndex(where: { $0.id == card.id }) else { return }
        if offset == 0 {
            var copy = card
            copy.id = UUID()
            copy.title += ui(" 副本")
            dashboards[i].cards.insert(copy, at: j + 1)
            results[copy.id] = results[card.id]
        } else if dashboards[i].cards.indices.contains(j + offset) {
            dashboards[i].cards.swapAt(j, j + offset)
        } else { return }
        persist()
    }
    func removeCard(_ id: UUID) {
        guard let index = dashboards.firstIndex(where: { $0.id == selectedID }) else { return }
        dashboards[index].cards.removeAll { $0.id == id }; results[id] = nil; persist()
    }
    func rename(_ name: String) {
        guard let index = dashboards.firstIndex(where: { $0.id == selectedID }) else { return }
        dashboards[index].name = name; persist()
    }
    func persist() { try? DashboardStore.shared.save(dashboards) }
}

struct DashboardView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: DashboardState

    init(objects: [DatabaseObject], mysql: Bool, model: @autoclosure @escaping () -> DashboardState = DashboardState(),
         run: @escaping @MainActor (String) async throws -> QueryResult) {
        self.objects = objects
        self.mysql = mysql
        _model = StateObject(wrappedValue: model())
        self.run = run
    }
    @State private var pendingDelete: Dashboard?
    let objects: [DatabaseObject]
    let mysql: Bool
    let run: @MainActor (String) async throws -> QueryResult

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(ui("BI 仪表板"), systemImage: "rectangle.3.group.fill").font(.title2.bold())
                Spacer()
                if let selected = model.selected { Text(selected.name).foregroundStyle(.secondary) }
                Button(ui("新增仪表板"), systemImage: "plus") { model.add() }
                Button(ui("关闭")) { dismiss() }
            }.padding(16).background(WorkbenchPalette.canvas)
            Divider()
            if model.dashboards.isEmpty {
                ContentUnavailableView(ui("创建第一个仪表板"), systemImage: "rectangle.3.group",
                                       description: Text(ui("选择数据表或编写 SQL，组合多个图表卡片。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List {
                        Section(ui("我的仪表板")) {
                            ForEach(model.dashboards) { dashboard in
                                let active = model.selectedID == dashboard.id
                                Button {
                                    model.select(dashboard)
                                } label: {
                                    Label(dashboard.name, systemImage: "rectangle.3.group")
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(7)
                                        .background(Color.accentColor.opacity(active ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                    }.listStyle(.sidebar).frame(minWidth: 185, idealWidth: 215, maxWidth: 245)
                    dashboardContent
                }
            }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.red).lineLimit(2).padding(8) }
        }.frame(width: 980, height: 640, alignment: .top)
            .alert(item: $pendingDelete) { board in
                Alert(title: Text((AppLanguage.english ? "Delete “\(board.name)” and all its charts?" : "删除「\(board.name)」和其中的图表？")), primaryButton: .destructive(Text(ui("删除"))) {
                    model.dashboards.removeAll { $0.id == board.id }
                    model.select(model.dashboards.first)
                    model.persist()
                }, secondaryButton: .cancel(Text(ui("取消"))))
            }
            .onAppear {
                if model.selectedID == nil { model.select(model.dashboards.first) }
                if let dashboard = model.dashboards.first { dashboard.cards.forEach(refresh) }
            }
            .sheet(item: $model.editing) { card in
                DashboardCardEditor(card: card, objects: objects, mysql: mysql, run: run, save: { model.update($0); refresh($0) }, remove: { model.removeCard(card.id) })
            }
    }

    @ViewBuilder private var dashboardContent: some View {
        if let dashboard = model.selected {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField(ui("仪表板名称"), text: Binding(get: { dashboard.name }, set: { model.rename($0) }))
                        .font(.title3.bold()).textFieldStyle(.plain)
                    Spacer()
                    Button(ui("删除仪表板"), systemImage: "trash", role: .destructive) { pendingDelete = dashboard }
                    Button(ui("刷新全部"), systemImage: "arrow.clockwise") { refresh(dashboard) }
                    Button(ui("添加图表"), systemImage: "chart.bar.doc.horizontal") { model.addCard() }
                }.padding(.horizontal, 16).padding(.top, 14)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 14)], spacing: 14) {
                        ForEach(dashboard.cards) { card in cardView(card) }
                    }.padding(16)
                }
            }
        } else { ContentUnavailableView(ui("选择仪表板"), systemImage: "rectangle.3.group") }
    }

    private func cardView(_ card: DashboardCard) -> some View {
        let result = model.results[card.id]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(card.title, systemImage: card.kind.symbol).font(.headline)
                Spacer()
                WorkbenchPopoverMenu(width: 145, showChevron: false, items: [
                    WorkbenchPopoverItem(ui("复制图表"), icon: "doc.on.doc") { model.arrange(card, offset: 0) },
                    WorkbenchPopoverItem(ui("前移"), icon: "arrow.left", disabled: model.selected?.cards.first?.id == card.id) { model.arrange(card, offset: -1) },
                    WorkbenchPopoverItem(ui("后移"), icon: "arrow.right", disabled: model.selected?.cards.last?.id == card.id) { model.arrange(card, offset: 1) }
                ]) {
                    Image(systemName: "ellipsis.circle")
                }.fixedSize()
                Button(ui("配置"), systemImage: "slider.horizontal.3") { model.editing = card }.labelStyle(.iconOnly)
                Button(ui("刷新"), systemImage: "arrow.clockwise") { refresh(card) }.labelStyle(.iconOnly)
            }
            if let result, !DashboardData.points(result, card: card).isEmpty {
                let points = DashboardData.points(result, card: card)
                if let peak = points.max(by: { $0.value < $1.value }) {
                    Text((AppLanguage.english ? "\(points.count) categories · Highest: \(peak.category)  \(peak.value.formatted())" : "共 \(points.count) 类 · 最高：\(peak.category)  \(peak.value.formatted())"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                WorkbenchPlot(data: points.enumerated().map { index, point in
                    ChartPoint(id: index, category: point.category, value: point.value)
                }, chartKind: card.kind.chart)
                .frame(height: 230)
            } else if let err = model.cardErrors[card.id] {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 12)
                    Button(ui("重新配置数据源")) { model.editing = card }
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity, minHeight: 230, maxHeight: 230)
            } else { ContentUnavailableView(ui("暂无图表数据"), systemImage: "chart.bar.xaxis").frame(height: 230) }
            Text("\(card.aggregateLabel) · \(card.filter.isEmpty ? ui("无筛选") : card.filter)")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(14).background(WorkbenchPalette.canvas, in: RoundedRectangle(cornerRadius: WorkbenchPalette.radius))
            .overlay(RoundedRectangle(cornerRadius: WorkbenchPalette.radius).stroke(.quaternary))
    }

    private func refresh(_ card: DashboardCard) {
        if let src = card.source {
            let exists = objects.contains { obj in
                (obj.schema ?? "") == (src.schema ?? "") && obj.name == src.table
            }
            if !exists {
                let targetName = [src.schema, src.table].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ".")
                model.results[card.id] = nil
                model.cardErrors[card.id] = AppLanguage.english
                    ? "Table “\(targetName)” does not exist in the current database. Reconfigure this chart’s data source."
                    : "当前数据库中不存在表「\(targetName)」（可能已切换数据库），请点击下方重新选择数据源表。"
                return
            }
        }
        Task { @MainActor in
            do {
                model.message = ""
                model.cardErrors[card.id] = nil
                model.results[card.id] = try await run(card.sql)
            } catch {
                let raw = error.localizedDescription
                if raw.localizedCaseInsensitiveContains("does not exist") || raw.localizedCaseInsensitiveContains("no such table") {
                    model.cardErrors[card.id] = AppLanguage.english
                        ? "Referenced table not found in this database. Click Reconfigure to pick a table."
                        : "该图表引用的表在当前数据库中不存在（可能是之前在其他库保存的仪表板），请重新配置数据源。"
                } else {
                    model.cardErrors[card.id] = raw
                }
            }
        }
    }
    private func refresh(_ dashboard: Dashboard) { dashboard.cards.forEach(refresh) }
}

extension DashboardCard.Kind {
    var chart: ResultChartView.ChartKind {
        switch self {
        case .bar: return .bar
        case .line: return .line
        case .area: return .area
        case .donut: return .ring
        case .pie: return .pie
        case .scatter: return .scatter
        case .horizontal: return .horizontal
        }
    }
    var caption: String { ui(chart.rawValue) }
    var symbol: String { chart.symbol }
}
