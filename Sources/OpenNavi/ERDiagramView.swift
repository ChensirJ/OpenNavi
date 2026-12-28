import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ERColumn: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let type: String
    let isPrimaryKey: Bool
    let isForeignKey: Bool
    let isNotNull: Bool
}

struct ERTable: Identifiable, Hashable {
    var id: String { object.label }
    let object: DatabaseObject
    let columns: [ERColumn]
}

struct ERRelation: Identifiable, Hashable {
    var id: String { "\(fromTableID).\(fromColumn)->\(toTableID).\(toColumn)" }
    let fromTableID: String
    let fromColumn: String
    let toTableID: String
    let toColumn: String
    let name: String
}

struct ERModel: Identifiable {
    let id = UUID()
    let title: String
    let tables: [ERTable]
    let relations: [ERRelation]
}

extension Database {
    func erModel(title: String) throws -> ERModel {
        let objects = try self.objects().filter { !$0.isView }
        var relations: [ERRelation] = []
        var fkColumns: [String: Set<String>] = [:]
        for object in objects {
            let fks = try run("PRAGMA main.foreign_key_list(\(Self.identifier(object.name)))", limit: 1000).rows
            for row in fks {
                guard let toTable = row[2], let fromCol = row[3], let toCol = row[4] else { continue }
                let fromID = object.label
                let toID = "main.\(toTable)"
                fkColumns[fromID, default: []].insert(fromCol)
                relations.append(ERRelation(fromTableID: fromID, fromColumn: fromCol, toTableID: toID, toColumn: toCol, name: "\(fromCol) → \(toCol)"))
            }
        }
        var tables: [ERTable] = []
        for object in objects {
            let fields = try run("PRAGMA main.table_xinfo(\(Self.identifier(object.name)))", limit: 1000).rows
            let fkSet = fkColumns[object.label] ?? []
            let cols = fields.compactMap { row -> ERColumn? in
                guard let name = row[1] else { return nil }
                return ERColumn(name: name, type: row[2] ?? "", isPrimaryKey: (Int(row[5] ?? "0") ?? 0) > 0, isForeignKey: fkSet.contains(name), isNotNull: row[3] == "1")
            }
            tables.append(ERTable(object: object, columns: cols))
        }
        return ERModel(title: title, tables: tables, relations: relations)
    }
}

extension Postgres {
    func erModel(title: String) throws -> ERModel {
        let objects = try self.objects().filter { !$0.isView }
        let fkRows = try run("""
            SELECT
                ns_from.nspname || '.' || tbl_from.relname AS from_table,
                col_from.attname AS from_col,
                ns_to.nspname || '.' || tbl_to.relname AS to_table,
                col_to.attname AS to_col,
                con.conname
            FROM pg_catalog.pg_constraint con
            JOIN pg_catalog.pg_class tbl_from ON tbl_from.oid = con.conrelid
            JOIN pg_catalog.pg_namespace ns_from ON ns_from.oid = tbl_from.relnamespace
            JOIN pg_catalog.pg_class tbl_to ON tbl_to.oid = con.confrelid
            JOIN pg_catalog.pg_namespace ns_to ON ns_to.oid = tbl_to.relnamespace
            JOIN LATERAL unnest(con.conkey, con.confkey) WITH ORDINALITY AS k(from_attnum, to_attnum, ord) ON true
            JOIN pg_catalog.pg_attribute col_from ON col_from.attrelid = con.conrelid AND col_from.attnum = k.from_attnum
            JOIN pg_catalog.pg_attribute col_to ON col_to.attrelid = con.confrelid AND col_to.attnum = k.to_attnum
            WHERE con.contype = 'f'
              AND ns_from.nspname !~ '^pg_' AND ns_from.nspname <> 'information_schema'
            """, limit: 5000).rows

        var relations: [ERRelation] = []
        var fkColumns: [String: Set<String>] = [:]
        for row in fkRows {
            guard let fromTable = row[0], let fromCol = row[1], let toTable = row[2], let toCol = row[3] else { continue }
            fkColumns[fromTable, default: []].insert(fromCol)
            relations.append(ERRelation(fromTableID: fromTable, fromColumn: fromCol, toTableID: toTable, toColumn: toCol, name: row[4] ?? "\(fromCol) → \(toCol)"))
        }

        let colRows = try run("""
            SELECT
                n.nspname || '.' || c.relname AS tbl,
                a.attname,
                pg_catalog.format_type(a.atttypid, a.atttypmod),
                a.attnotnull,
                EXISTS (
                    SELECT 1 FROM pg_catalog.pg_index i
                    WHERE i.indrelid = c.oid AND i.indisprimary AND a.attnum = ANY(i.indkey)
                ) AS is_pk
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p')
              AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY n.nspname, c.relname, a.attnum
            """, limit: 20000).rows

        var groupedCols: [String: [ERColumn]] = [:]
        for row in colRows {
            guard let tbl = row[0], let name = row[1], let type = row[2] else { continue }
            let fkSet = fkColumns[tbl] ?? []
            groupedCols[tbl, default: []].append(ERColumn(name: name, type: type, isPrimaryKey: row[4] == "t", isForeignKey: fkSet.contains(name), isNotNull: row[3] == "t"))
        }

        let tables = objects.map { ERTable(object: $0, columns: groupedCols[$0.label] ?? []) }
        return ERModel(title: title, tables: tables, relations: relations)
    }
}

extension MySQL {
    func erModel(title: String) throws -> ERModel {
        let objects = try self.objects().filter { !$0.isView }
        let fkRows = try run("""
            SELECT
                CONCAT(TABLE_SCHEMA, '.', TABLE_NAME),
                COLUMN_NAME,
                CONCAT(REFERENCED_TABLE_SCHEMA, '.', REFERENCED_TABLE_NAME),
                REFERENCED_COLUMN_NAME,
                CONSTRAINT_NAME
            FROM information_schema.KEY_COLUMN_USAGE
            WHERE REFERENCED_TABLE_NAME IS NOT NULL
              AND TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
            """, limit: 5000).rows

        var relations: [ERRelation] = []
        var fkColumns: [String: Set<String>] = [:]
        for row in fkRows {
            guard let fromTable = row[0], let fromCol = row[1], let toTable = row[2], let toCol = row[3] else { continue }
            fkColumns[fromTable, default: []].insert(fromCol)
            relations.append(ERRelation(fromTableID: fromTable, fromColumn: fromCol, toTableID: toTable, toColumn: toCol, name: row[4] ?? "\(fromCol) → \(toCol)"))
        }

        let colRows = try run("""
            SELECT
                CONCAT(TABLE_SCHEMA, '.', TABLE_NAME),
                COLUMN_NAME,
                COLUMN_TYPE,
                COLUMN_KEY,
                IS_NULLABLE
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
            ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION
            """, limit: 20000).rows

        var groupedCols: [String: [ERColumn]] = [:]
        for row in colRows {
            guard let tbl = row[0], let name = row[1], let type = row[2] else { continue }
            let fkSet = fkColumns[tbl] ?? []
            groupedCols[tbl, default: []].append(ERColumn(name: name, type: type, isPrimaryKey: row[3] == "PRI", isForeignKey: fkSet.contains(name), isNotNull: row[4] == "NO"))
        }

        let tables = objects.map { ERTable(object: $0, columns: groupedCols[$0.label] ?? []) }
        return ERModel(title: title, tables: tables, relations: relations)
    }
}

final class ERDiagramViewModel: ObservableObject {
    static let maxCanvasTables = 60
    static let defaultInitialTables = 24

    @Published var positions: [String: CGPoint] = [:]
    @Published var scale: CGFloat = 1.0
    @Published var search: String = ""
    @Published var selectedTableID: String?
    @Published var visibleTableIDs: Set<String> = []
    @Published var schemaFilter: String = ""
    @Published var onlyWithRelations = false
    @Published var showSidebar = true
    var dragStart: [String: CGPoint] = [:]
}

struct ERDiagramView: View {
    @Environment(\.dismiss) private var dismiss
    let model: ERModel
    var focusTable: DatabaseObject? = nil
    let onSelectTable: (DatabaseObject) -> Void

    @State private var pinchStart: CGFloat?
    @StateObject private var vm = ERDiagramViewModel()

    private let cardWidth: CGFloat = 230
    private let headerHeight: CGFloat = 34
    private let rowHeight: CGFloat = 22

    private var allSchemas: [String] {
        Array(Set(model.tables.compactMap { $0.object.schema })).sorted()
    }

    private var relatedTableIDs: Set<String> {
        var ids = Set<String>()
        for r in model.relations {
            ids.insert(r.fromTableID)
            ids.insert(r.toTableID)
        }
        return ids
    }

    private var sidebarTables: [ERTable] {
        let query = vm.search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.tables.filter { table in
            let schemaMatch = vm.schemaFilter.isEmpty || table.object.schema == vm.schemaFilter
            let relMatch = !vm.onlyWithRelations || relatedTableIDs.contains(table.id)
            let searchMatch = query.isEmpty || table.object.name.localizedCaseInsensitiveContains(query) ||
                (table.object.comment?.localizedCaseInsensitiveContains(query) == true)
            return schemaMatch && relMatch && searchMatch
        }
    }

    private var visibleTables: [ERTable] {
        model.tables.filter { vm.visibleTableIDs.contains($0.id) }
    }

    private var visibleRelations: [ERRelation] {
        model.relations.filter { vm.visibleTableIDs.contains($0.fromTableID) && vm.visibleTableIDs.contains($0.toTableID) }
    }

    private func cardHeight(for table: ERTable) -> CGFloat {
        headerHeight + CGFloat(max(1, min(table.columns.count, 16))) * rowHeight + 10
    }

    private func initializeSelection() {
        if model.tables.count <= ERDiagramViewModel.defaultInitialTables {
            vm.visibleTableIDs = Set(model.tables.map(\.id))
            vm.showSidebar = false
        } else {
            vm.showSidebar = true
            var picked: [String] = []
            var pickedSet = Set<String>()
            func add(_ id: String) {
                guard picked.count < ERDiagramViewModel.defaultInitialTables, !pickedSet.contains(id) else { return }
                picked.append(id)
                pickedSet.insert(id)
            }
            if let focus = focusTable, let match = model.tables.first(where: { $0.object == focus }) {
                add(match.id)
                for r in model.relations where r.fromTableID == match.id || r.toTableID == match.id {
                    add(r.fromTableID)
                    add(r.toTableID)
                }
            }
            // Next prioritize tables with the most foreign key connections
            var degree: [String: Int] = [:]
            for r in model.relations {
                degree[r.fromTableID, default: 0] += 1
                degree[r.toTableID, default: 0] += 1
            }
            let byDegree = model.tables.sorted { (degree[$0.id] ?? 0) > (degree[$1.id] ?? 0) }
            for table in byDegree where picked.count < ERDiagramViewModel.defaultInitialTables {
                add(table.id)
            }
            vm.visibleTableIDs = pickedSet
        }
        autoLayout()
    }

    private func expandNeighbors(of tableID: String) {
        var next = vm.visibleTableIDs
        for r in model.relations where r.fromTableID == tableID || r.toTableID == tableID {
            if next.count >= ERDiagramViewModel.maxCanvasTables { break }
            next.insert(r.fromTableID)
            if next.count >= ERDiagramViewModel.maxCanvasTables { break }
            next.insert(r.toTableID)
        }
        vm.visibleTableIDs = next
        autoLayout()
    }

    private func autoLayout() {
        let tables = visibleTables
        let colsPerRow = max(2, Int(ceil(sqrt(Double(max(1, tables.count))))))
        let horizontalGap: CGFloat = 70
        let verticalGap: CGFloat = 60
        var newPositions: [String: CGPoint] = [:]
        var yCursor: CGFloat = 60
        var rowMaxHeight: CGFloat = 0

        for (index, table) in tables.enumerated() {
            let col = index % colsPerRow
            if col == 0 && index > 0 {
                yCursor += rowMaxHeight + verticalGap
                rowMaxHeight = 0
            }
            let h = cardHeight(for: table)
            rowMaxHeight = max(rowMaxHeight, h)
            let x = 60 + CGFloat(col) * (cardWidth + horizontalGap) + cardWidth / 2
            let y = yCursor + h / 2
            newPositions[table.id] = CGPoint(x: x, y: y)
        }
        vm.positions = newPositions
    }

    private var canvasSize: CGSize {
        let activePositions = visibleTables.compactMap { vm.positions[$0.id] }
        let maxX = (activePositions.map(\.x).max() ?? 700) + cardWidth
        let maxY = (activePositions.map(\.y).max() ?? 520) + 300
        return CGSize(width: min(12000, max(900, maxX)), height: min(12000, max(620, maxY)))
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if model.tables.isEmpty {
                ContentUnavailableView(ui("当前数据库没有表"), systemImage: "square.grid.2x2",
                                       description: Text(ui("创建表后即可在此查看实体关系图。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    if vm.showSidebar {
                        tablePickerSidebar
                            .frame(minWidth: 230, idealWidth: 255, maxWidth: 320)
                    }
                    Group {
                        if visibleTables.isEmpty {
                            ContentUnavailableView(ui("画布为空"), systemImage: "square.grid.2x2",
                                                   description: Text(ui("请在左侧勾选要展示的表，最多同时显示 60 张表。")))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScrollView([.horizontal, .vertical]) {
                                diagramCanvas
                                    .frame(width: canvasSize.width * vm.scale, height: canvasSize.height * vm.scale, alignment: .topLeading)
                                    .simultaneousGesture(MagnifyGesture().onChanged { value in
                                        let base = pinchStart ?? vm.scale
                                        pinchStart = base
                                        vm.scale = min(2, max(0.35, base * value.magnification))
                                    }.onEnded { _ in pinchStart = nil })
                            }
                            .background(Color(nsColor: .underPageBackgroundColor))
                        }
                    }
                }
            }
            Divider()
            footer
        }
        .frame(width: 1120, height: 740)
        .onAppear { initializeSelection() }
    }

    private var tablePickerSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField(ui("搜索表名或备注…"), text: $vm.search)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !vm.search.isEmpty {
                    Button { vm.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))

            if allSchemas.count > 1 {
                Picker("Schema", selection: $vm.schemaFilter) {
                    Text(ui("全部 Schema")).tag("")
                    ForEach(allSchemas, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().controlSize(.small)
            }

            HStack(spacing: 8) {
                Toggle(ui("仅看有外键"), isOn: $vm.onlyWithRelations)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                Button(ui("清空")) {
                    vm.visibleTableIDs = []
                    vm.positions = [:]
                }.buttonStyle(.borderless).font(.caption)
            }

            Text(AppLanguage.english
                 ? "Showing \(vm.visibleTableIDs.count)/\(model.tables.count) tables (max \(ERDiagramViewModel.maxCanvasTables))"
                 : "画布已选 \(vm.visibleTableIDs.count) / 共 \(model.tables.count) 张（上限 \(ERDiagramViewModel.maxCanvasTables)）")
                .font(.caption2).foregroundStyle(.secondary)

            Divider()

            List(sidebarTables) { table in
                let checked = vm.visibleTableIDs.contains(table.id)
                let disabledAdd = !checked && vm.visibleTableIDs.count >= ERDiagramViewModel.maxCanvasTables
                HStack(spacing: 6) {
                    Toggle("", isOn: Binding(
                        get: { checked },
                        set: { on in
                            if on {
                                guard vm.visibleTableIDs.count < ERDiagramViewModel.maxCanvasTables else { return }
                                vm.visibleTableIDs.insert(table.id)
                            } else {
                                vm.visibleTableIDs.remove(table.id)
                            }
                            autoLayout()
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(disabledAdd)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(table.object.name).font(.system(size: 12)).lineLimit(1)
                        if let comment = table.object.comment {
                            Text(comment).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 2)
                    if relatedTableIDs.contains(table.id) {
                        Image(systemName: "link").font(.caption2).foregroundStyle(.blue)
                    }
                }
            }.listStyle(.plain)
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { vm.showSidebar.toggle() } label: {
                Image(systemName: "sidebar.left")
            }.help(ui("切换表选择器"))
            Label((AppLanguage.english ? "ER Diagram · \(model.title)" : "ER 关系图 · \(model.title)"), systemImage: "point.3.connected.trianglepath.dotted")
                .font(.title3.weight(.semibold))
            Text((AppLanguage.english
                  ? "\(visibleTables.count)/\(model.tables.count) tables · \(visibleRelations.count) relations"
                  : "已显示 \(visibleTables.count)/\(model.tables.count) 张表 · \(visibleRelations.count) 条外键"))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let selID = vm.selectedTableID {
                Button(ui("展开关联表"), systemImage: "link.badge.plus") {
                    expandNeighbors(of: selID)
                }.controlSize(.small)
            }
            HStack(spacing: 4) {
                Button { vm.scale = max(0.35, vm.scale - 0.15) } label: { Image(systemName: "minus.magnifyingglass") }
                Text("\(Int(vm.scale * 100))%").font(.caption.monospacedDigit()).frame(width: 42)
                Button { vm.scale = min(2.0, vm.scale + 0.15) } label: { Image(systemName: "plus.magnifyingglass") }
                Button(ui("重置布局")) { vm.scale = 1.0; autoLayout() }
            }
            Button(ui("导出 PNG…"), systemImage: "square.and.arrow.up") { exportPNG() }
                .disabled(visibleTables.isEmpty)
            Button(ui("关闭")) { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(WorkbenchPalette.canvas)
    }

    private var diagramCanvas: some View {
        ZStack(alignment: .topLeading) {
            // Lightweight grid + foreign key curves
            Canvas { context, size in
                let step: CGFloat = 32
                var grid = Path()
                var x: CGFloat = step
                while x < size.width {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    x += step
                }
                var y: CGFloat = step
                while y < size.height {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                context.stroke(grid, with: .color(.secondary.opacity(0.08)), lineWidth: 0.75)

                // Draw foreign key relations among visible tables
                for relation in visibleRelations {
                    guard let fromPos = vm.positions[relation.fromTableID],
                          let toPos = vm.positions[relation.toTableID] else { continue }
                    let highlighted = vm.selectedTableID == relation.fromTableID || vm.selectedTableID == relation.toTableID
                    let startX = fromPos.x < toPos.x ? fromPos.x + cardWidth / 2 : fromPos.x - cardWidth / 2
                    let endX = fromPos.x < toPos.x ? toPos.x - cardWidth / 2 : toPos.x + cardWidth / 2
                    let start = CGPoint(x: startX, y: fromPos.y)
                    let end = CGPoint(x: endX, y: toPos.y)
                    let controlOffset = max(50, abs(end.x - start.x) * 0.45)
                    let c1 = CGPoint(x: start.x + (fromPos.x < toPos.x ? controlOffset : -controlOffset), y: start.y)
                    let c2 = CGPoint(x: end.x + (fromPos.x < toPos.x ? -controlOffset : controlOffset), y: end.y)

                    var curve = Path()
                    curve.move(to: start)
                    curve.addCurve(to: end, control1: c1, control2: c2)
                    context.stroke(curve,
                                   with: .color(highlighted ? .accentColor : .secondary.opacity(0.65)),
                                   lineWidth: highlighted ? 2.2 : 1.4)

                    // End dot at referenced table
                    let dot = Path(ellipseIn: CGRect(x: end.x - 4, y: end.y - 4, width: 8, height: 8))
                    context.fill(dot, with: .color(highlighted ? .accentColor : .secondary))
                }
            }
            .frame(width: canvasSize.width, height: canvasSize.height)

            ForEach(visibleTables) { table in
                let center = vm.positions[table.id] ?? CGPoint(x: 200, y: 200)
                let matched = !vm.search.isEmpty && table.object.name.localizedCaseInsensitiveContains(vm.search)
                let isSelected = vm.selectedTableID == table.id
                tableCard(table, matched: matched, selected: isSelected)
                    .position(center)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                if vm.dragStart[table.id] == nil {
                                    vm.dragStart[table.id] = vm.positions[table.id] ?? center
                                }
                                let origin = vm.dragStart[table.id] ?? center
                                vm.positions[table.id] = CGPoint(x: max(cardWidth / 2 + 20, origin.x + value.translation.width),
                                                                 y: max(80, origin.y + value.translation.height))
                            }
                            .onEnded { _ in
                                vm.dragStart[table.id] = nil
                            }
                    )
                    .onTapGesture(count: 2) {
                        onSelectTable(table.object)
                        dismiss()
                    }
                    .onTapGesture {
                        vm.selectedTableID = table.id
                    }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .scaleEffect(vm.scale, anchor: .topLeading)
    }

    private func tableCard(_ table: ERTable, matched: Bool, selected: Bool) -> some View {
        let visibleCols = Array(table.columns.prefix(16))
        let remaining = max(0, table.columns.count - visibleCols.count)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "tablecells.fill").font(.caption).foregroundStyle(.white.opacity(0.9))
                Text(table.object.name).font(.callout.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer()
                if let schema = table.object.schema, schema != "main", schema != "public" {
                    Text(schema).font(.caption2).foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: headerHeight)
            .background(matched ? Color.orange : (selected ? Color.accentColor : Color.accentColor.opacity(0.82)))

            VStack(spacing: 0) {
                ForEach(visibleCols) { col in
                    HStack(spacing: 6) {
                        if col.isPrimaryKey {
                            Image(systemName: "key.fill").font(.caption2).foregroundStyle(.orange).frame(width: 14)
                        } else if col.isForeignKey {
                            Image(systemName: "link").font(.caption2).foregroundStyle(.blue).frame(width: 14)
                        } else {
                            Circle().fill(col.isNotNull ? Color.primary.opacity(0.55) : Color.secondary.opacity(0.25))
                                .frame(width: 5, height: 5).frame(width: 14)
                        }
                        Text(col.name)
                            .font(.system(.caption, design: .monospaced))
                            .fontWeight(col.isPrimaryKey ? .semibold : .regular)
                            .lineLimit(1)
                        Spacer()
                        Text(col.type)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: rowHeight)
                }
                if remaining > 0 {
                    Text((AppLanguage.english ? "… \(remaining) more columns" : "… 其余 \(remaining) 列"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 3)
                }
            }
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: cardWidth)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(matched ? Color.orange : (selected ? Color.accentColor : Color.secondary.opacity(0.35)), lineWidth: matched || selected ? 2 : 1))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }

    private var footer: some View {
        HStack(spacing: 16) {
            Label(ui("主键"), systemImage: "key.fill").foregroundStyle(.orange)
            Label(ui("外键"), systemImage: "link").foregroundStyle(.blue)
            Text(ui("拖拽卡片可调整位置 · 双击表卡片直接浏览数据")).foregroundStyle(.secondary)
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @MainActor
    private func exportPNG() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "ER-Diagram.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let renderer = ImageRenderer(content: diagramCanvas.background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2.0
        if let cgImage = renderer.cgImage {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url, options: .atomic)
            }
        }
    }
}
