import AppKit
import Foundation
import SwiftUI

struct TableDesignColumn: Identifiable, Equatable {
    let id = UUID()
    var originalName: String?
    var name: String = ""
    var dataType: String = "TEXT"
    var notNull: Bool = false
    var primaryKey: Bool = false
    var autoIncrement: Bool = false
    var unique: Bool = false
    var defaultValue: String = ""
    var comment: String = ""

    var isNew: Bool { originalName == nil }
}

struct TableDesignIndex: Identifiable, Equatable {
    let id = UUID()
    var name: String = ""
    var columns: String = ""
    var unique: Bool = false
}

struct TableDesignForeignKey: Identifiable, Equatable {
    let id = UUID()
    var column: String = ""
    var referencedTable: String = ""
    var referencedColumn: String = "id"
    var onDelete: String = "NO ACTION"
    var onUpdate: String = "NO ACTION"
}

struct TableDesignerState: Identifiable {
    let id = UUID()
    let engine: WorkbenchState.ConnectionKind
    let existingObject: DatabaseObject?
    var schema: String
    var tableName: String
    var tableComment: String = ""
    let originalTableComment: String
    var columns: [TableDesignColumn]
    let originalColumns: [TableDesignColumn]
    var indexes: [TableDesignIndex] = []
    var foreignKeys: [TableDesignForeignKey] = []

    var isCreateMode: Bool { existingObject == nil }

    static func newTable(engine: WorkbenchState.ConnectionKind, defaultSchema: String?) -> TableDesignerState {
        let idType: String
        switch engine {
        case .sqlite, .redis: idType = "INTEGER"
        case .postgres: idType = "BIGSERIAL"
        case .mysql: idType = "BIGINT"
        }
        let defaultCols = [
            TableDesignColumn(name: "id", dataType: idType, notNull: true, primaryKey: true, autoIncrement: engine != .postgres),
            TableDesignColumn(name: "name", dataType: engine == .mysql ? "VARCHAR(255)" : "TEXT", notNull: true),
            TableDesignColumn(name: "created_at", dataType: engine == .sqlite ? "TEXT" : "TIMESTAMP", notNull: false, defaultValue: engine == .sqlite ? "CURRENT_TIMESTAMP" : "CURRENT_TIMESTAMP")
        ]
        return TableDesignerState(engine: engine, existingObject: nil, schema: defaultSchema ?? (engine == .postgres ? "public" : ""),
                                  tableName: "new_table", tableComment: "", originalTableComment: "", columns: defaultCols, originalColumns: [])
    }

    static func editTable(engine: WorkbenchState.ConnectionKind, object: DatabaseObject, columns: [TableDesignColumn]) -> TableDesignerState {
        let comment = object.comment ?? ""
        return TableDesignerState(engine: engine, existingObject: object, schema: object.schema ?? "", tableName: object.name,
                                  tableComment: comment, originalTableComment: comment, columns: columns, originalColumns: columns)
    }

    static func commonTypes(for engine: WorkbenchState.ConnectionKind) -> [String] {
        switch engine {
        case .sqlite, .redis:
            return ["INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC", "BOOLEAN", "DATETIME"]
        case .postgres:
            return ["BIGSERIAL", "SERIAL", "BIGINT", "INTEGER", "SMALLINT", "TEXT", "VARCHAR(255)", "BOOLEAN", "NUMERIC(12,2)", "DOUBLE PRECISION", "DATE", "TIMESTAMP", "TIMESTAMPTZ", "JSONB", "UUID", "BYTEA"]
        case .mysql:
            return ["BIGINT", "INT", "SMALLINT", "TINYINT(1)", "VARCHAR(255)", "TEXT", "MEDIUMTEXT", "DECIMAL(12,2)", "DOUBLE", "DATE", "DATETIME", "TIMESTAMP", "JSON", "BLOB"]
        }
    }

    static func commonDefaults(for engine: WorkbenchState.ConnectionKind) -> [String] {
        switch engine {
        case .sqlite, .redis:
            return ["CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME", "0", "1", "''", "NULL"]
        case .postgres:
            return ["CURRENT_TIMESTAMP", "NOW()", "CURRENT_DATE", "gen_random_uuid()", "0", "1", "''", "TRUE", "FALSE", "NULL"]
        case .mysql:
            return ["CURRENT_TIMESTAMP", "0", "1", "''", "TRUE", "FALSE", "NULL"]
        }
    }

    static func isValidDataType(_ raw: String, for engine: WorkbenchState.ConnectionKind) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let upper = trimmed.uppercased()
        // Extract base type name before optional "(...)" or trailing modifiers like UNSIGNED
        let base = upper.split(separator: "(").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? upper
        let allowed: Set<String>
        switch engine {
        case .sqlite, .redis:
            allowed = ["INT", "INTEGER", "TINYINT", "SMALLINT", "MEDIUMINT", "BIGINT", "TEXT", "VARCHAR", "CHAR", "CLOB",
                       "REAL", "DOUBLE", "DOUBLE PRECISION", "FLOAT", "NUMERIC", "DECIMAL", "BOOLEAN", "BOOL", "BLOB", "DATE", "DATETIME", "TIMESTAMP"]
        case .postgres:
            allowed = ["SMALLINT", "INT", "INT2", "INT4", "INT8", "INTEGER", "BIGINT", "SMALLSERIAL", "SERIAL", "BIGSERIAL",
                       "DECIMAL", "NUMERIC", "REAL", "FLOAT4", "FLOAT8", "DOUBLE PRECISION", "MONEY",
                       "CHAR", "CHARACTER", "CHARACTER VARYING", "VARCHAR", "TEXT", "BYTEA",
                       "TIMESTAMP", "TIMESTAMPTZ", "TIMESTAMP WITH TIME ZONE", "TIMESTAMP WITHOUT TIME ZONE", "DATE", "TIME", "TIMETZ", "INTERVAL",
                       "BOOLEAN", "BOOL", "UUID", "JSON", "JSONB", "XML", "INET", "CIDR", "MACADDR"]
        case .mysql:
            allowed = ["TINYINT", "SMALLINT", "MEDIUMINT", "INT", "INTEGER", "BIGINT", "DECIMAL", "DEC", "NUMERIC", "FLOAT", "DOUBLE", "BIT",
                       "CHAR", "VARCHAR", "BINARY", "VARBINARY", "TINYBLOB", "BLOB", "MEDIUMBLOB", "LONGBLOB",
                       "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT", "ENUM", "SET", "JSON",
                       "DATE", "TIME", "DATETIME", "TIMESTAMP", "YEAR", "BOOLEAN", "BOOL",
                       "INT UNSIGNED", "BIGINT UNSIGNED", "SMALLINT UNSIGNED", "TINYINT UNSIGNED"]
        }
        return allowed.contains(base)
    }

    func validationErrors() -> [String] {
        var errors: [String] = []
        if tableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append(ui("表名不能为空。"))
        }
        if columns.isEmpty {
            errors.append(ui("表至少需要一列。"))
        }
        var seenNames = Set<String>()
        for (idx, col) in columns.enumerated() {
            let name = col.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty {
                errors.append((AppLanguage.english ? "Column \(idx + 1) needs a name." : "第 \(idx + 1) 列名称不能为空。"))
            } else if !seenNames.insert(name.lowercased()).inserted {
                errors.append((AppLanguage.english ? "Duplicate column “\(name)”." : "列名「\(name)」重复。"))
            }
            if !Self.isValidDataType(col.dataType, for: engine) {
                errors.append((AppLanguage.english ? "Column \(idx + 1) “\(name.isEmpty ? "#\(idx + 1)" : name)” has invalid type “\(col.dataType)”." : "第 \(idx + 1) 列「\(name.isEmpty ? "#\(idx + 1)" : name)」的数据类型「\(col.dataType)」无效。"))
            }
        }
        return errors
    }

    private func quote(_ identifier: String) -> String {
        engine == .mysql ? MySQL.identifier(identifier) : Database.identifier(identifier)
    }

    private var qualifiedTargetName: String {
        let cleanTable = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSchema = schema.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanSchema.isEmpty || engine == .sqlite {
            return quote(cleanTable)
        }
        return "\(quote(cleanSchema)).\(quote(cleanTable))"
    }

    func generateDDL() -> String {
        let validCols = columns.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !tableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !validCols.isEmpty else {
            return ui("-- 请填写表名并至少保留一列")
        }
        if isCreateMode {
            return generateCreateDDL(validCols)
        } else {
            return generateAlterDDL(validCols)
        }
    }

    private func columnDefinition(_ col: TableDesignColumn, inlinePrimaryKey: Bool) -> String {
        var parts = [quote(col.name.trimmingCharacters(in: .whitespacesAndNewlines)), col.dataType.trimmingCharacters(in: .whitespacesAndNewlines)]
        if col.notNull && !inlinePrimaryKey { parts.append("NOT NULL") }
        if inlinePrimaryKey {
            parts.append("PRIMARY KEY")
            if col.autoIncrement && engine == .sqlite && col.dataType.uppercased() == "INTEGER" {
                parts.append("AUTOINCREMENT")
            }
        }
        if col.autoIncrement && engine == .mysql {
            parts.append("AUTO_INCREMENT")
        }
        if col.unique && !col.primaryKey {
            parts.append("UNIQUE")
        }
        let def = col.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !def.isEmpty {
            parts.append("DEFAULT \(def)")
        }
        let colComment = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if engine == .mysql && !colComment.isEmpty {
            parts.append("COMMENT \(sqlCommentLiteral(colComment))")
        }
        return parts.joined(separator: " ")
    }

    private func sqlCommentLiteral(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func generateCreateDDL(_ validCols: [TableDesignColumn]) -> String {
        let primaryKeys = validCols.filter(\.primaryKey)
        let inlinePK = primaryKeys.count == 1 && engine == .sqlite && primaryKeys[0].autoIncrement && primaryKeys[0].dataType.uppercased() == "INTEGER"
        var lines = validCols.map { "    " + columnDefinition($0, inlinePrimaryKey: inlinePK && $0.id == primaryKeys.first?.id) }
        if !inlinePK && !primaryKeys.isEmpty {
            let pkCols = primaryKeys.map { quote($0.name.trimmingCharacters(in: .whitespacesAndNewlines)) }.joined(separator: ", ")
            lines.append("    PRIMARY KEY (\(pkCols))")
        }
        for fk in foreignKeys where !fk.column.isEmpty && !fk.referencedTable.isEmpty && !fk.referencedColumn.isEmpty {
            var clause = "    FOREIGN KEY (\(quote(fk.column))) REFERENCES \(quote(fk.referencedTable)) (\(quote(fk.referencedColumn)))"
            if fk.onDelete != "NO ACTION" { clause += " ON DELETE \(fk.onDelete)" }
            if fk.onUpdate != "NO ACTION" { clause += " ON UPDATE \(fk.onUpdate)" }
            lines.append(clause)
        }
        let cleanTableComment = tableComment.trimmingCharacters(in: .whitespacesAndNewlines)
        let mysqlTableComment = (engine == .mysql && !cleanTableComment.isEmpty) ? " COMMENT=\(sqlCommentLiteral(cleanTableComment))" : ""
        let suffix = engine == .mysql ? " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4\(mysqlTableComment);" : ";"
        var statements = ["CREATE TABLE \(qualifiedTargetName) (\n\(lines.joined(separator: ",\n"))\n)\(suffix)"]
        if engine == .postgres {
            if !cleanTableComment.isEmpty {
                statements.append("COMMENT ON TABLE \(qualifiedTargetName) IS \(sqlCommentLiteral(cleanTableComment));")
            }
            for col in validCols {
                let c = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                if !c.isEmpty {
                    statements.append("COMMENT ON COLUMN \(qualifiedTargetName).\(quote(col.name.trimmingCharacters(in: .whitespacesAndNewlines))) IS \(sqlCommentLiteral(c));")
                }
            }
        }
        for idx in indexes where !idx.name.trimmingCharacters(in: .whitespaces).isEmpty && !idx.columns.trimmingCharacters(in: .whitespaces).isEmpty {
            let colList = idx.columns.split(separator: ",").map { quote($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
            statements.append("CREATE \(idx.unique ? "UNIQUE " : "")INDEX \(quote(idx.name.trimmingCharacters(in: .whitespaces))) ON \(qualifiedTargetName) (\(colList));")
        }
        return statements.joined(separator: "\n")
    }

    private func generateAlterDDL(_ validCols: [TableDesignColumn]) -> String {
        var statements: [String] = []
        let target = qualifiedTargetName
        let currentOrigNames = Set(validCols.compactMap(\.originalName))

        // Dropped columns
        for orig in originalColumns {
            if let origName = orig.originalName, !currentOrigNames.contains(origName) {
                statements.append("ALTER TABLE \(target) DROP COLUMN \(quote(origName));")
            }
        }

        let orderChanged = !isCreateMode && originalColumns.map(\.originalName) != validCols.map(\.originalName)
        if engine == .sqlite && orderChanged {
            return generateSQLiteRebuildDDL(validCols)
        }

        // Added & modified columns
        for col in validCols {
            let name = col.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let origName = col.originalName, let orig = originalColumns.first(where: { $0.originalName == origName }) {
                if name != origName {
                    if engine == .mysql {
                        statements.append("ALTER TABLE \(target) RENAME COLUMN \(quote(origName)) TO \(quote(name));")
                    } else {
                        statements.append("ALTER TABLE \(target) RENAME COLUMN \(quote(origName)) TO \(quote(name));")
                    }
                }
                let typeChanged = col.dataType != orig.dataType
                let nullChanged = col.notNull != orig.notNull
                let defChanged = col.defaultValue != orig.defaultValue
                let commentChanged = col.comment != orig.comment
                if typeChanged || nullChanged || defChanged || commentChanged {
                    switch engine {
                    case .postgres:
                        if typeChanged {
                            statements.append("ALTER TABLE \(target) ALTER COLUMN \(quote(name)) TYPE \(col.dataType);")
                        }
                        if nullChanged {
                            statements.append("ALTER TABLE \(target) ALTER COLUMN \(quote(name)) \(col.notNull ? "SET" : "DROP") NOT NULL;")
                        }
                        if defChanged {
                            let def = col.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            statements.append(def.isEmpty ? "ALTER TABLE \(target) ALTER COLUMN \(quote(name)) DROP DEFAULT;" : "ALTER TABLE \(target) ALTER COLUMN \(quote(name)) SET DEFAULT \(def);")
                        }
                        if commentChanged {
                            let c = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                            statements.append("COMMENT ON COLUMN \(target).\(quote(name)) IS \(c.isEmpty ? "NULL" : sqlCommentLiteral(c));")
                        }
                    case .mysql:
                        statements.append("ALTER TABLE \(target) MODIFY COLUMN \(columnDefinition(col, inlinePrimaryKey: false));")
                    case .sqlite, .redis:
                        if typeChanged || nullChanged || defChanged {
                            return generateSQLiteRebuildDDL(validCols)
                        }
                    }
                }
            } else {
                statements.append("ALTER TABLE \(target) ADD COLUMN \(columnDefinition(col, inlinePrimaryKey: false));")
                let c = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                if engine == .postgres && !c.isEmpty {
                    statements.append("COMMENT ON COLUMN \(target).\(quote(name)) IS \(sqlCommentLiteral(c));")
                }
            }
        }

        if tableComment != originalTableComment {
            let c = tableComment.trimmingCharacters(in: .whitespacesAndNewlines)
            if engine == .postgres {
                statements.append("COMMENT ON TABLE \(target) IS \(c.isEmpty ? "NULL" : sqlCommentLiteral(c));")
            } else if engine == .mysql {
                statements.append("ALTER TABLE \(target) COMMENT = \(sqlCommentLiteral(c));")
            }
        }

        for idx in indexes where !idx.name.trimmingCharacters(in: .whitespaces).isEmpty && !idx.columns.trimmingCharacters(in: .whitespaces).isEmpty {
            let colList = idx.columns.split(separator: ",").map { quote($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
            statements.append("CREATE \(idx.unique ? "UNIQUE " : "")INDEX \(quote(idx.name.trimmingCharacters(in: .whitespaces))) ON \(target) (\(colList));")
        }

        return statements.isEmpty ? ui("-- 未检测到结构变更") : statements.joined(separator: "\n")
    }

    private func generateSQLiteRebuildDDL(_ validCols: [TableDesignColumn]) -> String {
        let cleanTable = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        let tempName = "__opennavi_rebuild_\(cleanTable)"
        var tempDraft = self
        tempDraft.tableName = tempName
        let createTemp = tempDraft.generateCreateDDL(validCols)
        let keptPairs: [(old: String, new: String)] = validCols.compactMap { col in
            guard let old = col.originalName else { return nil }
            return (old, col.name.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let insertCols = keptPairs.map { quote($0.new) }.joined(separator: ", ")
        let selectCols = keptPairs.map { quote($0.old) }.joined(separator: ", ")
        var steps = [
            "PRAGMA foreign_keys = OFF;",
            "BEGIN TRANSACTION;",
            createTemp
        ]
        if !keptPairs.isEmpty {
            steps.append("INSERT INTO \(quote(tempName)) (\(insertCols)) SELECT \(selectCols) FROM \(quote(cleanTable));")
        }
        steps.append("DROP TABLE \(quote(cleanTable));")
        steps.append("ALTER TABLE \(quote(tempName)) RENAME TO \(quote(cleanTable));")
        steps.append("COMMIT;")
        steps.append("PRAGMA foreign_keys = ON;")
        return steps.joined(separator: "\n")
    }
}

final class TableDesignerViewModel: ObservableObject {
    enum Tab: String, CaseIterable { case columns = "列定义", indexes = "索引", foreignKeys = "外键" }
    @Published var draft: TableDesignerState
    @Published var activeTab: Tab = .columns
    @Published var running = false
    @Published var errorMessage: String?

    init(_ draft: TableDesignerState) { self.draft = draft }
}

struct TableDesignerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm: TableDesignerViewModel
    let execute: @MainActor (String) async throws -> Void

    init(draft: TableDesignerState, execute: @escaping @MainActor (String) async throws -> Void) {
        _vm = StateObject(wrappedValue: TableDesignerViewModel(draft))
        self.execute = execute
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        let ddl = vm.draft.generateDDL()
        let validationErrors = vm.draft.validationErrors()
        let executable = validationErrors.isEmpty && !ddl.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("--")
        VStack(spacing: 0) {
            header
            Divider()
            tableMetaBar
            Divider()
            VSplitView {
                Group {
                    switch vm.activeTab {
                    case .columns: columnsEditor
                    case .indexes: indexesEditor
                    case .foreignKeys: foreignKeysEditor
                    }
                }.frame(minHeight: 280).clipped()
                ddlPreview(ddl).frame(minHeight: 88, idealHeight: 112, maxHeight: 220).clipped()
            }
            Divider()
            footer(ddl: ddl, validationErrors: validationErrors, executable: executable)
        }
        .frame(width: 1080, height: 660)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Label(vm.draft.isCreateMode ? ui("新建表") : (AppLanguage.english ? "Design Table · \(vm.draft.tableName)" : "设计表 · \(vm.draft.tableName)"), systemImage: "tablecells.badge.ellipsis")
                .font(.system(size: 15, weight: .semibold))
            Text(vm.draft.engine.rawValue)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
                .foregroundStyle(Color.accentColor)
            Spacer()
            WorkbenchSegments("", selection: $vm.activeTab, items: TableDesignerViewModel.Tab.allCases) { ui($0.rawValue) }
                .frame(width: AppLanguage.english ? 285 : 210)
            switch vm.activeTab {
            case .columns:
                Button(ui("添加列"), systemImage: "plus") {
                    vm.draft.columns.append(TableDesignColumn(name: "column_\(vm.draft.columns.count + 1)",
                                                              dataType: vm.draft.engine == .mysql ? "VARCHAR(255)" : "TEXT"))
                }
            case .indexes:
                Button(ui("添加索引"), systemImage: "plus") {
                    vm.draft.indexes.append(TableDesignIndex(name: "idx_\(vm.draft.tableName)_\(vm.draft.indexes.count + 1)",
                                                             columns: vm.draft.columns.first?.name ?? ""))
                }
            case .foreignKeys:
                Button(ui("添加外键"), systemImage: "plus") {
                    vm.draft.foreignKeys.append(TableDesignForeignKey(column: vm.draft.columns.first?.name ?? ""))
                }
            }
            Button(ui("关闭")) { dismiss() }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(WorkbenchPalette.canvas)
    }

    private func flatMetaField(_ placeholder: String, text: Binding<String>, width: CGFloat? = nil, disabled: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .padding(.horizontal, 8)
            .frame(width: width, height: 25)
            .background(Color.primary.opacity(disabled ? 0.03 : 0.055), in: RoundedRectangle(cornerRadius: 5))
            .disabled(disabled)
            .foregroundStyle(disabled ? .secondary : .primary)
    }

    private var tableMetaBar: some View {
        HStack(spacing: 14) {
            if vm.draft.engine != .sqlite {
                HStack(spacing: 6) {
                    Text("Schema").font(.caption).foregroundStyle(.secondary)
                    flatMetaField("public", text: $vm.draft.schema, width: 120, disabled: !vm.draft.isCreateMode)
                }
            }
            HStack(spacing: 6) {
                Text(ui("表名")).font(.caption).foregroundStyle(.secondary)
                flatMetaField("table_name", text: $vm.draft.tableName, width: 190, disabled: !vm.draft.isCreateMode)
            }
            if vm.draft.engine != .sqlite {
                HStack(spacing: 6) {
                    Text(ui("表备注")).font(.caption).foregroundStyle(.secondary)
                    flatMetaField(ui("可选备注"), text: $vm.draft.tableComment)
                        .frame(minWidth: 180, maxWidth: 280)
                }
            }
            Spacer()
            Text((AppLanguage.english ? "\(vm.draft.columns.count) columns · \(vm.draft.columns.filter(\.primaryKey).count) key columns" : "共 \(vm.draft.columns.count) 列 · 主键 \(vm.draft.columns.filter(\.primaryKey).count) 列"))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.primary.opacity(0.025))
    }

    private var gridDivider: some View {
        Rectangle().fill(Color.primary.opacity(0.07)).frame(width: 1)
    }

    private var columnsEditor: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(ui("顺序")).frame(width: 48, alignment: .center)
                gridDivider
                Text(ui("列名")).padding(.horizontal, 8).frame(width: 155, alignment: .leading)
                gridDivider
                Text(ui("数据类型")).padding(.horizontal, 8).frame(width: 200, alignment: .leading)
                gridDivider
                Text(ui("非空")).frame(width: 40, alignment: .center)
                gridDivider
                Text(AppLanguage.english ? "PK" : ui("主键")).frame(width: 40, alignment: .center)
                gridDivider
                Text(ui("自增")).frame(width: 40, alignment: .center)
                gridDivider
                Text(ui("唯一")).frame(width: 40, alignment: .center)
                gridDivider
                Text(ui("默认值")).padding(.horizontal, 8).frame(width: 185, alignment: .leading)
                gridDivider
                Text(ui("备注")).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                gridDivider
                Text(ui("删除")).frame(width: 40, alignment: .center)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(height: 28)
            .background(Color.primary.opacity(0.035))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(vm.draft.columns.indices), id: \.self) { index in
                        columnRow(index: index)
                        Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
                    }
                }
            }
            .background(WorkbenchPalette.canvas)
        }
    }

    private func columnRow(index: Int) -> some View {
        let col = $vm.draft.columns[index]
        let typeValid = TableDesignerState.isValidDataType(col.dataType.wrappedValue, for: vm.draft.engine)
        return HStack(spacing: 0) {
            HStack(spacing: 2) {
                Button {
                    guard index > 0 else { return }
                    vm.draft.columns.swapAt(index, index - 1)
                } label: {
                    Image(systemName: "chevron.up").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).frame(width: 18, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                .opacity(index == 0 ? 0.3 : 1)
                .help(ui("上移此列"))

                Button {
                    guard index + 1 < vm.draft.columns.count else { return }
                    vm.draft.columns.swapAt(index, index + 1)
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).frame(width: 18, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(index + 1 >= vm.draft.columns.count)
                .opacity(index + 1 >= vm.draft.columns.count ? 0.3 : 1)
                .help(ui("下移此列"))
            }.frame(width: 48)

            gridDivider

            TextField(ui("列名"), text: col.name)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .padding(.horizontal, 8)
                .frame(width: 155, height: 32, alignment: .leading)

            gridDivider

            HStack(spacing: 2) {
                TextField(ui("类型"), text: col.dataType)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                WorkbenchPopoverMenu(width: 170, showChevron: false, plainTrigger: true, items: TableDesignerState.commonTypes(for: vm.draft.engine).map { typeName in
                    WorkbenchPopoverItem(typeName) { col.dataType.wrappedValue = typeName }
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 22)
                }
                .fixedSize()
                .help(ui("选择常用数据类型"))
            }
            .padding(.leading, 8).padding(.trailing, 4)
            .frame(width: 200, height: 32)
            .background(typeValid ? Color.clear : Color.red.opacity(0.08))
            .overlay(Rectangle().stroke(typeValid ? Color.clear : Color.red.opacity(0.65), lineWidth: 1))

            gridDivider
            Toggle("", isOn: col.notNull).labelsHidden().controlSize(.small).frame(width: 40)
            gridDivider
            Toggle("", isOn: col.primaryKey).labelsHidden().controlSize(.small).frame(width: 40).disabled(!vm.draft.isCreateMode)
            gridDivider
            Toggle("", isOn: col.autoIncrement).labelsHidden().controlSize(.small).frame(width: 40).disabled(!vm.draft.isCreateMode)
            gridDivider
            Toggle("", isOn: col.unique).labelsHidden().controlSize(.small).frame(width: 40).disabled(!vm.draft.isCreateMode)
            gridDivider

            HStack(spacing: 2) {
                TextField(ui("手写或选择默认值"), text: col.defaultValue)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                WorkbenchPopoverMenu(width: 190, showChevron: false, plainTrigger: true, items: [
                    WorkbenchPopoverItem(ui("清空默认值")) { col.defaultValue.wrappedValue = "" },
                    .divider
                ] + TableDesignerState.commonDefaults(for: vm.draft.engine).map { defVal in
                    WorkbenchPopoverItem(defVal) { col.defaultValue.wrappedValue = defVal }
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 22)
                }
                .fixedSize()
                .help(ui("选择常用默认值"))
            }
            .padding(.leading, 8).padding(.trailing, 4)
            .frame(width: 185, height: 32)

            gridDivider

            TextField(ui("可选备注"), text: col.comment)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
                .disabled(vm.draft.engine == .sqlite)

            gridDivider

            Button(role: .destructive) {
                vm.draft.columns.remove(at: index)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 40, height: 32)
            .disabled(vm.draft.columns.count <= 1)
            .opacity(vm.draft.columns.count <= 1 ? 0.3 : 0.8)
        }
        .frame(height: 32)
        .background(Color(nsColor: .alternatingContentBackgroundColors[index % 2]))
    }

    private var indexesEditor: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(ui("索引名")).padding(.horizontal, 10).frame(width: 220, alignment: .leading)
                gridDivider
                Text(ui("列名（逗号分隔）")).padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
                gridDivider
                Text(ui("唯一")).frame(width: 56, alignment: .center)
                gridDivider
                Text(ui("操作")).frame(width: 48, alignment: .center)
            }
            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            .frame(height: 28)
            .background(Color.primary.opacity(0.035))
            Divider()
            if vm.draft.indexes.isEmpty {
                ContentUnavailableView(ui("暂无自定义索引"), systemImage: "list.number", description: Text(ui("点击右上角「添加索引」为表创建普通或唯一索引。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(vm.draft.indexes.indices), id: \.self) { index in
                            let idx = $vm.draft.indexes[index]
                            HStack(spacing: 0) {
                                TextField("idx_name", text: idx.name)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .padding(.horizontal, 10)
                                    .frame(width: 220, height: 32)
                                gridDivider
                                TextField("col1, col2", text: idx.columns)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .padding(.horizontal, 10)
                                    .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
                                gridDivider
                                Toggle("", isOn: idx.unique).labelsHidden().controlSize(.small).frame(width: 56)
                                gridDivider
                                Button(role: .destructive) {
                                    vm.draft.indexes.remove(at: index)
                                } label: { Image(systemName: "trash").font(.system(size: 11.5)).foregroundStyle(.secondary) }
                                .buttonStyle(.plain).frame(width: 48, height: 32)
                            }
                            .frame(height: 32)
                            .background(Color(nsColor: .alternatingContentBackgroundColors[index % 2]))
                            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
                        }
                    }
                }
                .background(WorkbenchPalette.canvas)
            }
        }
    }

    private var foreignKeysEditor: some View {
        let actions = ["NO ACTION", "CASCADE", "SET NULL", "RESTRICT"]
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(ui("本表列")).padding(.horizontal, 10).frame(width: 150, alignment: .leading)
                gridDivider
                Text(ui("引用表")).padding(.horizontal, 10).frame(width: 180, alignment: .leading)
                gridDivider
                Text(ui("引用列")).padding(.horizontal, 10).frame(width: 140, alignment: .leading)
                gridDivider
                Text("ON DELETE").padding(.horizontal, 10).frame(width: 140, alignment: .leading)
                gridDivider
                Text("ON UPDATE").padding(.horizontal, 10).frame(width: 140, alignment: .leading)
                Spacer()
                gridDivider
                Text(ui("操作")).frame(width: 48, alignment: .center)
            }
            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            .frame(height: 28)
            .background(Color.primary.opacity(0.035))
            Divider()
            if vm.draft.foreignKeys.isEmpty {
                ContentUnavailableView(ui("暂无外键约束"), systemImage: "link", description: Text(ui("点击右上角「添加外键」定义外键关联与级联策略。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(vm.draft.foreignKeys.indices), id: \.self) { index in
                            let fk = $vm.draft.foreignKeys[index]
                            HStack(spacing: 0) {
                                TextField("dept_id", text: fk.column)
                                    .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced))
                                    .padding(.horizontal, 10).frame(width: 150, height: 32)
                                gridDivider
                                TextField("departments", text: fk.referencedTable)
                                    .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced))
                                    .padding(.horizontal, 10).frame(width: 180, height: 32)
                                gridDivider
                                TextField("id", text: fk.referencedColumn)
                                    .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced))
                                    .padding(.horizontal, 10).frame(width: 140, height: 32)
                                gridDivider
                                WorkbenchChoice("", selection: fk.onDelete, display: { Text(fk.onDelete.wrappedValue) }) { ForEach(actions, id: \.self) { Text($0).tag($0) } }
                                    .labelsHidden().padding(.horizontal, 6).frame(width: 140)
                                gridDivider
                                WorkbenchChoice("", selection: fk.onUpdate, display: { Text(fk.onUpdate.wrappedValue) }) { ForEach(actions, id: \.self) { Text($0).tag($0) } }
                                    .labelsHidden().padding(.horizontal, 6).frame(width: 140)
                                Spacer()
                                gridDivider
                                Button(role: .destructive) {
                                    vm.draft.foreignKeys.remove(at: index)
                                } label: { Image(systemName: "trash").font(.system(size: 11.5)).foregroundStyle(.secondary) }
                                .buttonStyle(.plain).frame(width: 48, height: 32)
                            }
                            .frame(height: 32)
                            .background(Color(nsColor: .alternatingContentBackgroundColors[index % 2]))
                            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
                        }
                    }
                }
                .background(WorkbenchPalette.canvas)
            }
        }
    }

    private func ddlPreview(_ ddl: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(ui("DDL 预览"), systemImage: "doc.text")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(ui("复制 DDL"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ddl, forType: .string)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Color.primary.opacity(0.025))
            Divider()
            ScrollView {
                Text(ddl)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .background(WorkbenchPalette.canvas)
        }
    }

    private func footer(ddl: String, validationErrors: [String], executable: Bool) -> some View {
        HStack {
            if let firstError = validationErrors.first ?? vm.errorMessage {
                Label(firstError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
                    .lineLimit(2)
            }
            Spacer()
            if vm.running { ProgressView().controlSize(.small) }
            Button(ui("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(vm.draft.isCreateMode ? ui("执行建表") : ui("保存变更"), systemImage: "checkmark.circle.fill") {
                vm.running = true
                vm.errorMessage = nil
                Task { @MainActor in
                    defer { vm.running = false }
                    do {
                        try await execute(ddl)
                        dismiss()
                    } catch {
                        vm.errorMessage = error.localizedDescription
                    }
                }
            }
            .buttonStyle(WorkbenchButtonStyle(primary: true))
            .disabled(vm.running || !executable)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(WorkbenchPalette.canvas)
    }
}

struct TableDDLPayload: Identifiable {
    let id = UUID()
    let object: DatabaseObject
    let ddl: String
}

struct TableDDLView: View {
    @Environment(\.dismiss) private var dismiss
    let payload: TableDDLPayload
    let sendToEditor: (String) -> Void

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label((AppLanguage.english ? "Object DDL · \(payload.object.label)" : "对象 DDL · \(payload.object.label)"), systemImage: "doc.plaintext")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(ui("关闭")) { dismiss() }
            }
            ScrollView {
                Text(payload.ddl)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            HStack {
                Button(ui("复制 DDL"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(payload.ddl, forType: .string)
                }
                Button(ui("发送到 SQL 编辑器"), systemImage: "arrow.up.forward.app") {
                    sendToEditor(payload.ddl)
                    dismiss()
                }
                Spacer()
                Button(ui("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 480)
    }
}
