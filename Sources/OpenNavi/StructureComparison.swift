import Foundation

struct SchemaColumn: Equatable {
    let name: String
    let type: String
    let notNull: Bool
    let defaultSQL: String?
    let special: String

    var summary: String {
        [type.isEmpty ? ui("（无类型声明）") : type, notNull ? "NOT NULL" : nil,
         defaultSQL.map { "DEFAULT \($0)" }, special.isEmpty ? nil : special].compactMap { $0 }.joined(separator: " ")
    }

    func definition(sqlite: Bool = false, mysql: Bool = false) -> String {
        let id = mysql ? MySQL.identifier(name) : Database.identifier(name)
        return [id, type.isEmpty ? nil : (sqlite ? Database.identifier(type) : type), defaultSQL.map { "DEFAULT \($0)" }, notNull ? "NOT NULL" : nil]
            .compactMap { $0 }.joined(separator: " ")
    }
}

struct SchemaKey: Equatable {
    let name: String?
    let columns: [String]
    let definition: String?

    var summary: String { [name, "(\(columns.joined(separator: ", ")))", definition].compactMap { $0 }.joined(separator: " ") }
}

struct SchemaIndex: Equatable {
    let name: String
    let definition: String
    let targetDefinition: String?
    let constraintBacked: Bool
    var postgresSuffix: String? = nil
    var unique = false
}

struct SchemaTable {
    let name: String
    let columns: [SchemaColumn]
    let primaryKey: SchemaKey?
    let indexes: [SchemaIndex]
    let otherConstraints: [String]
    let properties: String
    let createSQL: String?
    let restricted: Bool
}

struct SchemaSnapshot {
    enum Engine: Equatable { case sqlite, postgres, mysql }
    let engine: Engine
    let schema: String
    let tables: [SchemaTable]
}

struct StructureChange: Identifiable {
    struct Step {
        let phase: Int
        let sql: String
    }

    let id = UUID()
    let table: String
    let title: String
    let source: String?
    let target: String?
    let steps: [Step]
    var notice: String? = nil
    var destructive = false
    var requiresNewTable = false
    var createsTable = false
}

enum StructureComparison {
    static func compare(source: SchemaSnapshot, target: SchemaSnapshot) throws -> [StructureChange] {
        guard source.engine == target.engine else { throw DatabaseError(message: ui("只支持同一种数据库引擎之间的结构比较。")) }
        let sourceTables = Dictionary(uniqueKeysWithValues: source.tables.map { ($0.name, $0) })
        let targetTables = Dictionary(uniqueKeysWithValues: target.tables.map { ($0.name, $0) })
        return Set(sourceTables.keys).union(targetTables.keys).sorted().flatMap { name -> [StructureChange] in
            let table = qualified(target.schema, name, mysql: target.engine == .mysql)
            switch (sourceTables[name], targetTables[name]) {
            case (.some(let origin), .none):
                let create = createTable(origin, target: target, sourceSchema: source.schema)
                let addition = StructureChange(table: name, title: ui("新增表"), source: (AppLanguage.english ? "\(origin.columns.count) columns" : "\(origin.columns.count) 个列"), target: nil,
                                               steps: create.map { [step(20, $0)] } ?? [],
                                               notice: create == nil ? ui("此表的定义需要人工迁移。") : nil, createsTable: true)
                // Only offer an index for a missing table when the table has an available creation plan.
                let indexes = origin.indexes.filter { !$0.constraintBacked }.map { index in
                    indexChange(index, nil, table: name, target: target, requiresTable: create != nil, newTable: true)
                }
                return [addition] + indexes
            case (.none, .some(let existing)):
                return [StructureChange(table: name, title: ui("删除目标表"), source: nil, target: (AppLanguage.english ? "\(existing.columns.count) columns" : "\(existing.columns.count) 个列"),
                                        steps: existing.restricted ? [] : [step(90, "DROP TABLE \(table)")],
                                        notice: ui("删除表及其所有数据；请核查依赖关系。"), destructive: true)]
            case (.some(let origin), .some(let existing)):
                return compareTable(origin, existing, source: source, target: target)
            default: return []
            }
        }
    }

    static func preview(_ changes: [StructureChange], selected: Set<UUID>) -> String {
        let picked = changes.filter { selected.contains($0.id) && !$0.steps.isEmpty }
        guard !picked.isEmpty else { return "" }
        let steps = picked.flatMap(\.steps).enumerated().sorted {
            $0.element.phase == $1.element.phase ? $0.offset < $1.offset : $0.element.phase < $1.element.phase
        }.map { $0.element.sql }
        return ([ui("-- 方向：将目标结构调整为源结构。请确认目标连接和依赖关系。"), "BEGIN;"] + steps + ["COMMIT;"])
            .joined(separator: "\n\n") + "\n"
    }

    static func missingTables(_ changes: [StructureChange], selected: Set<UUID>) -> [String] {
        let picked = changes.filter { selected.contains($0.id) && !$0.steps.isEmpty }
        let created = Set(picked.filter(\.createsTable).map(\.table))
        return Set(picked.filter(\.requiresNewTable).map(\.table)).subtracting(created).sorted()
    }

    private static func compareTable(_ sourceTable: SchemaTable, _ targetTable: SchemaTable,
                                     source: SchemaSnapshot, target: SchemaSnapshot) -> [StructureChange] {
        let name = targetTable.name
        let table = qualified(target.schema, name, mysql: target.engine == .mysql)
        let restricted = sourceTable.restricted || targetTable.restricted
        let origin = Dictionary(uniqueKeysWithValues: sourceTable.columns.map { ($0.name, $0) })
        let existing = Dictionary(uniqueKeysWithValues: targetTable.columns.map { ($0.name, $0) })
        var result: [StructureChange] = []
        for columnName in sourceTable.columns.map(\.name) + targetTable.columns.map(\.name).filter({ origin[$0] == nil }) {
            let from = origin[columnName]
            let to = existing[columnName]
            guard from != to else { continue }
            let column = Database.identifier(columnName)
            var sql: [StructureChange.Step] = []
            var title: String
            var note: String?
            switch (from, to) {
            case (.some(let desired), .none):
                title = (AppLanguage.english ? "Add column · \(columnName)" : "新增列 · \(columnName)")
                let inPrimaryKey = sourceTable.primaryKey?.columns.contains(columnName) == true
                let sqliteCanAdd = !inPrimaryKey && sqliteCanAddColumn(desired)
                if !restricted, desired.special.isEmpty,
                   (target.engine == .sqlite ? sqliteCanAdd : portableDefault(desired, sourceSchema: source.schema, targetSchema: target.schema)) {
                    sql = [step(30, "ALTER TABLE \(table) ADD COLUMN \(desired.definition(sqlite: target.engine == .sqlite, mysql: target.engine == .mysql))")]
                }
            case (.none, .some(let old)):
                title = (AppLanguage.english ? "Drop target column · \(columnName)" : "删除目标列 · \(columnName)")
                let inPrimaryKey = targetTable.primaryKey?.columns.contains(columnName) == true
                if !restricted, old.special.isEmpty, !(target.engine == .sqlite && inPrimaryKey) {
                    let colId = target.engine == .mysql ? MySQL.identifier(columnName) : column
                    sql = [step(65, "ALTER TABLE \(table) DROP COLUMN \(colId)")]
                    note = ui("此操作会删除该列的数据；目标存在依赖对象时可能失败。")
                }
            case (.some(let desired), .some(let old)):
                title = (AppLanguage.english ? "Alter column · \(columnName)" : "修改列 · \(columnName)")
                if !restricted, target.engine == .mysql, desired.special.isEmpty, old.special.isEmpty {
                    sql = [step(41, "ALTER TABLE \(table) MODIFY COLUMN \(desired.definition(mysql: true))")]
                } else if !restricted, target.engine == .postgres, desired.special.isEmpty, old.special.isEmpty,
                   portableDefault(desired, sourceSchema: source.schema, targetSchema: target.schema) {
                    let prefix = "ALTER TABLE \(table) ALTER COLUMN \(column)"
                    if desired.type != old.type {
                        if old.defaultSQL != nil { sql.append(step(40, "\(prefix) DROP DEFAULT")) }
                        sql.append(step(41, "\(prefix) TYPE \(desired.type)"))
                        note = ui("类型变更依赖 PostgreSQL 的隐式转换，复杂转换需人工添加 USING。")
                    }
                    if desired.defaultSQL != old.defaultSQL || (desired.type != old.type && desired.defaultSQL != nil) {
                        if let value = desired.defaultSQL { sql.append(step(42, "\(prefix) SET DEFAULT \(value)")) }
                        else if desired.type == old.type { sql.append(step(42, "\(prefix) DROP DEFAULT")) }
                    }
                    if desired.notNull != old.notNull { sql.append(step(43, "\(prefix) \(desired.notNull ? "SET" : "DROP") NOT NULL")) }
                }
            default: continue
            }
            if sql.isEmpty { note = target.engine == .sqlite ? ui("此变更需重建表或人工迁移。") : ui("此列定义需要人工迁移。") }
            result.append(StructureChange(table: name, title: title, source: from?.summary, target: to?.summary,
                                          steps: sql, notice: note, destructive: from == nil))
        }
        if sourceTable.primaryKey != targetTable.primaryKey {
            var sql: [StructureChange.Step] = []
            if !restricted, target.engine == .postgres {
                if let key = targetTable.primaryKey?.name { sql.append(step(11, "ALTER TABLE \(table) DROP CONSTRAINT \(Database.identifier(key))")) }
                if let key = sourceTable.primaryKey, let keyName = key.name, let definition = key.definition {
                    sql.append(step(70, "ALTER TABLE \(table) ADD CONSTRAINT \(Database.identifier(keyName)) \(definition)"))
                }
            }
            result.append(StructureChange(table: name, title: ui("主键变更"), source: sourceTable.primaryKey?.summary,
                                          target: targetTable.primaryKey?.summary, steps: sql,
                                          notice: sql.isEmpty ? ui("此主键变更需要人工迁移；SQLite 通常需要重建表。") : ui("请确认主键列及引用约束均已满足。"),
                                          destructive: targetTable.primaryKey != nil))
        }
        let originIndexes = Dictionary(uniqueKeysWithValues: sourceTable.indexes.map { ($0.name, $0) })
        let existingIndexes = Dictionary(uniqueKeysWithValues: targetTable.indexes.map { ($0.name, $0) })
        for index in Set(originIndexes.keys).union(existingIndexes.keys).sorted() {
            let from = originIndexes[index]
            let to = existingIndexes[index]
            if from != to { result.append(indexChange(from, to, table: name, target: target, requiresTable: !restricted)) }
        }
        if sourceTable.otherConstraints != targetTable.otherConstraints || sourceTable.properties != targetTable.properties {
            result.append(StructureChange(table: name, title: ui("表属性或其他约束变更"),
                                          source: ([sourceTable.properties] + sourceTable.otherConstraints).joined(separator: "\n"),
                                          target: ([targetTable.properties] + targetTable.otherConstraints).joined(separator: "\n"),
                                          steps: [], notice: ui("表选项及非主键约束仅供人工核对。")))
        }
        return result
    }

    private static func indexChange(_ source: SchemaIndex?, _ existing: SchemaIndex?, table: String,
                                    target: SchemaSnapshot, requiresTable: Bool, newTable: Bool = false) -> StructureChange {
        let name = source?.name ?? existing?.name ?? ""
        var sql: [StructureChange.Step] = []
        let constraintBacked = source?.constraintBacked == true || existing?.constraintBacked == true
        let creation = source.flatMap { index -> String? in
            if let suffix = index.postgresSuffix {
                return "CREATE \(index.unique ? "UNIQUE " : "")INDEX \(Database.identifier(index.name)) ON \(qualified(target.schema, table)) \(suffix)"
            }
            return index.targetDefinition
        }
        if requiresTable, !constraintBacked, source == nil || creation != nil {
            if existing != nil { sql.append(step(10, "DROP INDEX \(qualified(target.schema, name))")) }
            if let creation { sql.append(step(80, creation)) }
        }
        let prefix = existing == nil ? ui("新增索引") : (source == nil ? ui("删除目标索引") : ui("修改索引"))
        return StructureChange(table: table, title: "\(prefix) · \(name)", source: source?.definition, target: existing?.definition,
                               steps: sql, notice: sql.isEmpty ? ui("依赖约束或索引定义不能自动生成。") : (newTable ? ui("同时勾选对应的新增表。") : nil),
                               requiresNewTable: newTable)
    }

    private static func createTable(_ table: SchemaTable, target: SchemaSnapshot, sourceSchema: String) -> String? {
        guard !table.restricted else { return nil }
        if target.engine == .sqlite || target.engine == .mysql { return table.createSQL }
        guard table.otherConstraints.isEmpty,
              table.columns.allSatisfy({ $0.special.isEmpty && portableDefault($0, sourceSchema: sourceSchema, targetSchema: target.schema) }) else { return nil }
        var definitions = table.columns.map { $0.definition() }
        if let key = table.primaryKey, let name = key.name, let definition = key.definition {
            definitions.append("CONSTRAINT \(Database.identifier(name)) \(definition)")
        }
        return "CREATE TABLE \(qualified(target.schema, table.name)) (\n    \(definitions.joined(separator: ",\n    "))\n)"
    }

    private static func portableDefault(_ column: SchemaColumn, sourceSchema: String, targetSchema: String) -> Bool {
        guard let value = column.defaultSQL else { return true }
        return !value.lowercased().contains("nextval(") && (sourceSchema == targetSchema || !value.contains("."))
    }

    private static func sqliteCanAddColumn(_ column: SchemaColumn) -> Bool {
        guard let value = column.defaultSQL else { return !column.notNull }
        let literal = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if literal.uppercased() == "NULL" { return !column.notNull }
        return literal.range(of: #"^(?:'(?:[^']|'')*'|[xX]'(?:[a-fA-F0-9]{2})*'|[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)$"#,
                             options: .regularExpression) != nil || ["TRUE", "FALSE"].contains(literal.uppercased())
    }

    private static func qualified(_ schema: String, _ name: String, mysql: Bool = false) -> String {
        [schema, name].map(mysql ? MySQL.identifier : Database.identifier).joined(separator: ".")
    }

    private static func step(_ phase: Int, _ sql: String) -> StructureChange.Step {
        StructureChange.Step(phase: phase, sql: sql.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";") ? sql : sql + ";")
    }
}
