import Foundation

enum ExtraObjectKind: String, CaseIterable, Hashable, Sendable {
    case function = "函数/过程"
    case trigger = "触发器"
    case index = "索引"
    case sequence = "序列"

    var icon: String {
        switch self {
        case .function: "function"
        case .trigger: "bolt.circle"
        case .index: "list.number"
        case .sequence: "number.circle"
        }
    }
}

struct ExtraDatabaseObject: Identifiable, Hashable, Sendable {
    var id: String { "\(kind.rawValue):\(schema ?? "").\(name)" }
    let schema: String?
    let name: String
    let kind: ExtraObjectKind
    let tableName: String?
    let definition: String?

    var label: String { schema.map { "\($0).\(name)" } ?? name }
}

extension Database {
    func extraObjects() throws -> [ExtraDatabaseObject] {
        let rows = try run("""
            SELECT type, name, tbl_name, sql
            FROM main.sqlite_schema
            WHERE type IN ('trigger', 'index')
              AND name NOT GLOB 'sqlite_*'
            ORDER BY type, name COLLATE NOCASE
            """, limit: 5000).rows
        return rows.compactMap { row in
            guard let type = row[0], let name = row[1] else { return nil }
            let kind: ExtraObjectKind = type == "trigger" ? .trigger : .index
            return ExtraDatabaseObject(schema: "main", name: name, kind: kind, tableName: row[2], definition: row[3])
        }
    }
}

extension Postgres {
    func extraObjects() throws -> [ExtraDatabaseObject] {
        var result: [ExtraDatabaseObject] = []

        // Functions & Procedures
        if let funcs = try? run("""
            SELECT n.nspname, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')',
                   pg_catalog.pg_get_functiondef(p.oid)
            FROM pg_catalog.pg_proc p
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
              AND p.prokind IN ('f', 'p')
              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
            ORDER BY n.nspname, p.proname
            """, limit: 2000).rows {
            for row in funcs {
                guard let schema = row[0], let name = row[1] else { continue }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .function, tableName: nil, definition: row[2]))
            }
        }

        // Triggers
        if let triggers = try? run("""
            SELECT n.nspname, t.tgname, c.relname, pg_catalog.pg_get_triggerdef(t.oid, true)
            FROM pg_catalog.pg_trigger t
            JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal
              AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
            ORDER BY n.nspname, c.relname, t.tgname
            """, limit: 2000).rows {
            for row in triggers {
                guard let schema = row[0], let name = row[1] else { continue }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .trigger, tableName: row[2], definition: row[3]))
            }
        }

        // Indexes
        if let indexes = try? run("""
            SELECT schemaname, indexname, tablename, indexdef
            FROM pg_catalog.pg_indexes
            WHERE schemaname !~ '^pg_' AND schemaname <> 'information_schema'
            ORDER BY schemaname, tablename, indexname
            """, limit: 3000).rows {
            for row in indexes {
                guard let schema = row[0], let name = row[1] else { continue }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .index, tableName: row[2], definition: row[3]))
            }
        }

        // Sequences
        if let seqs = try? run("""
            SELECT schemaname, sequencename,
                   'CREATE SEQUENCE ' || quote_ident(schemaname) || '.' || quote_ident(sequencename)
                   || ' START ' || start_value || ' INCREMENT ' || increment_by || ';'
            FROM pg_catalog.pg_sequences
            WHERE schemaname !~ '^pg_' AND schemaname <> 'information_schema'
            ORDER BY schemaname, sequencename
            """, limit: 1000).rows {
            for row in seqs {
                guard let schema = row[0], let name = row[1] else { continue }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .sequence, tableName: nil, definition: row[2]))
            }
        }

        return result
    }
}

extension MySQL {
    func extraObjects() throws -> [ExtraDatabaseObject] {
        var result: [ExtraDatabaseObject] = []

        // Routines (Functions & Procedures)
        if let routines = try? run("""
            SELECT ROUTINE_SCHEMA, ROUTINE_NAME, ROUTINE_TYPE, ROUTINE_DEFINITION
            FROM information_schema.ROUTINES
            WHERE ROUTINE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
            ORDER BY ROUTINE_SCHEMA, ROUTINE_NAME
            """, limit: 2000).rows {
            for row in routines {
                guard let schema = row[0], let name = row[1] else { continue }
                let typeLabel = row[2] ?? "ROUTINE"
                let def = row[3].map { "-- \(typeLabel) \(schema).\(name)\n\($0)" }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .function, tableName: nil, definition: def))
            }
        }

        // Triggers
        if let triggers = try? run("""
            SELECT TRIGGER_SCHEMA, TRIGGER_NAME, EVENT_OBJECT_TABLE,
                   CONCAT('CREATE TRIGGER `', TRIGGER_NAME, '` ', ACTION_TIMING, ' ', EVENT_MANIPULATION,
                          ' ON `', EVENT_OBJECT_TABLE, '` FOR EACH ROW\n', ACTION_STATEMENT, ';')
            FROM information_schema.TRIGGERS
            WHERE TRIGGER_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
            ORDER BY TRIGGER_SCHEMA, TRIGGER_NAME
            """, limit: 2000).rows {
            for row in triggers {
                guard let schema = row[0], let name = row[1] else { continue }
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .trigger, tableName: row[2], definition: row[3]))
            }
        }

        // Indexes
        if let indexes = try? run("""
            SELECT TABLE_SCHEMA, INDEX_NAME, TABLE_NAME,
                   MIN(NON_UNIQUE),
                   GROUP_CONCAT(CONCAT('`', COLUMN_NAME, '`') ORDER BY SEQ_IN_INDEX SEPARATOR ', ')
            FROM information_schema.STATISTICS
            WHERE TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
              AND INDEX_NAME <> 'PRIMARY'
            GROUP BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME
            ORDER BY TABLE_SCHEMA, TABLE_NAME, INDEX_NAME
            """, limit: 3000).rows {
            for row in indexes {
                guard let schema = row[0], let name = row[1], let table = row[2], let cols = row[4] else { continue }
                let unique = row[3] == "0"
                let def = "CREATE \(unique ? "UNIQUE " : "")INDEX `\(name)` ON `\(schema)`.`\(table)` (\(cols));"
                result.append(ExtraDatabaseObject(schema: schema, name: name, kind: .index, tableName: table, definition: def))
            }
        }

        return result
    }

    func structureSnapshot(schema: String) throws -> SchemaSnapshot {
        let escapedSchema = schema.replacingOccurrences(of: "'", with: "''")
        let tableRows = try run("""
            SELECT TABLE_NAME, ENGINE, TABLE_COLLATION
            FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = '\(escapedSchema)' AND TABLE_TYPE = 'BASE TABLE'
            ORDER BY TABLE_NAME
            """, limit: 2000).rows

        let colRows = try run("""
            SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, EXTRA
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = '\(escapedSchema)'
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """, limit: 20000).rows
        let colsByTable = Dictionary(grouping: colRows) { $0[0] ?? "" }

        let pkRows = try run("""
            SELECT TABLE_NAME, COLUMN_NAME
            FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = '\(escapedSchema)' AND CONSTRAINT_NAME = 'PRIMARY'
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """, limit: 5000).rows
        let pkByTable = Dictionary(grouping: pkRows) { $0[0] ?? "" }

        let idxRows = try run("""
            SELECT TABLE_NAME, INDEX_NAME, MIN(NON_UNIQUE),
                   GROUP_CONCAT(CONCAT('`', COLUMN_NAME, '`') ORDER BY SEQ_IN_INDEX SEPARATOR ', ')
            FROM information_schema.STATISTICS
            WHERE TABLE_SCHEMA = '\(escapedSchema)' AND INDEX_NAME <> 'PRIMARY'
            GROUP BY TABLE_NAME, INDEX_NAME
            ORDER BY TABLE_NAME, INDEX_NAME
            """, limit: 5000).rows
        let idxByTable = Dictionary(grouping: idxRows) { $0[0] ?? "" }

        let tables: [SchemaTable] = tableRows.compactMap { row in
            guard let name = row[0] else { return nil }
            let columns: [SchemaColumn] = (colsByTable[name] ?? []).compactMap { col in
                guard let colName = col[1], let colType = col[2] else { return nil }
                let extra = col[5] ?? ""
                return SchemaColumn(name: colName, type: colType, notNull: col[3] == "NO", defaultSQL: col[4], special: extra)
            }
            let pkCols = (pkByTable[name] ?? []).compactMap { $0[1] }
            let primary = pkCols.isEmpty ? nil : SchemaKey(name: "PRIMARY", columns: pkCols, definition: "PRIMARY KEY (\(pkCols.map(MySQL.identifier).joined(separator: ", ")))")
            let indexes: [SchemaIndex] = (idxByTable[name] ?? []).compactMap { idx in
                guard let idxName = idx[1], let cols = idx[3] else { return nil }
                let unique = idx[2] == "0"
                let def = "CREATE \(unique ? "UNIQUE " : "")INDEX \(MySQL.identifier(idxName)) ON \(MySQL.identifier(schema)).\(MySQL.identifier(name)) (\(cols))"
                return SchemaIndex(name: idxName, definition: "\(unique ? "UNIQUE " : "")(\(cols))", targetDefinition: def, constraintBacked: false, unique: unique)
            }
            let properties = [row[1], row[2]].compactMap { $0 }.joined(separator: " · ")
            let ddl = try? tableDDL(DatabaseObject(schema: schema, name: name, isView: false))
            return SchemaTable(name: name, columns: columns, primaryKey: primary, indexes: indexes,
                               otherConstraints: [], properties: properties, createSQL: ddl, restricted: false)
        }
        return SchemaSnapshot(engine: .mysql, schema: schema, tables: tables)
    }
}
