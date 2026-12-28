import Foundation

extension Database {
    func structureSnapshot() throws -> SchemaSnapshot {
        try withStructureSnapshot {
            let catalog = try run("""
                SELECT x.name, x.type, x.wr, x.strict, s.sql
                FROM pragma_table_list AS x JOIN main.sqlite_schema AS s ON s.name = x.name
                WHERE x.schema = 'main' AND x.type IN ('table','virtual') AND x.name NOT GLOB 'sqlite_*'
                ORDER BY x.name
                """, limit: Int.max)
            let tables = try catalog.rows.compactMap { row -> SchemaTable? in
                guard let name = row[0] else { return nil }
                let identifier = Self.identifier(name)
                let fields = try run("PRAGMA main.table_xinfo(\(identifier))", limit: Int.max).rows
                let columns = fields.compactMap { column -> SchemaColumn? in
                    guard let field = column[1] else { return nil }
                    let special = column[6] == "0" ? "" : (column[6] == "2" ? "GENERATED VIRTUAL" : column[6] == "3" ? "GENERATED STORED" : "HIDDEN")
                    return SchemaColumn(name: field, type: column[2]?.uppercased() ?? "", notNull: column[3] == "1", defaultSQL: column[4], special: special)
                }
                let keys = fields.compactMap { field -> (Int, String)? in
                    guard let order = Int(field[5] ?? ""), order > 0, let name = field[1] else { return nil }
                    return (order, name)
                }.sorted { $0.0 < $1.0 }.map(\.1)
                let rawIndexes = try run("PRAGMA main.index_list(\(identifier))", limit: Int.max).rows
                var keyStorage: String?
                if let pkIndex = rawIndexes.first(where: { $0[3] == "pk" })?[1] {
                    keyStorage = try run("PRAGMA main.index_xinfo(\(Self.identifier(pkIndex)))", limit: Int.max).rows
                        .filter { $0[5] == "1" }.map { part in
                            "\(part[2] ?? "") COLLATE \(part[4] ?? "BINARY")\(part[3] == "1" ? " DESC" : " ASC")"
                        }.joined(separator: ", ")
                } else if !keys.isEmpty {
                    let keywords = row[4]?.replacingOccurrences(of: #"--[^\r\n]*|/\*[\s\S]*?\*/|'(?:''|[^'])*'|"(?:""|[^"])*"|`(?:``|[^`])*`|\[[^\]]*\]"#,
                                                               with: " ", options: .regularExpression) ?? ""
                    keyStorage = keywords.range(of: #"\bAUTOINCREMENT\b"#, options: [.regularExpression, .caseInsensitive]) == nil
                        ? ui("ROWID 别名") : ui("ROWID 别名 · AUTOINCREMENT")
                }
                let primary = keys.isEmpty ? nil : SchemaKey(name: nil, columns: keys, definition: keyStorage)
                let indexes = try rawIndexes.compactMap { index -> SchemaIndex? in
                    guard let indexName = index[1], index[3] != "pk" else { return nil }
                    let definition = try run("SELECT sql FROM main.sqlite_schema WHERE type = 'index' AND name = \(literal(indexName))").rows.first?[0]
                    let members = try run("PRAGMA main.index_xinfo(\(Self.identifier(indexName)))").rows
                        .filter { $0[5] == "1" }.map { member in
                            "\(member[2] ?? ui("表达式")) COLLATE \(member[4] ?? "BINARY")\(member[3] == "1" ? " DESC" : "")"
                        }.joined(separator: ", ")
                    return SchemaIndex(name: indexName, definition: definition ?? "UNIQUE (\(members))",
                                       targetDefinition: definition, constraintBacked: index[3] != "c")
                }
                let foreignKeys = try run("PRAGMA main.foreign_key_list(\(identifier))", limit: Int.max).rows
                    .map { key in [key[2], key[3], key[4], key[5], key[6], key[7]].map { $0 ?? "" }.joined(separator: " | ") }.sorted()
                let properties = [row[1] == "virtual" ? "VIRTUAL" : nil, row[2] == "1" ? "WITHOUT ROWID" : nil, row[3] == "1" ? "STRICT" : nil]
                    .compactMap { $0 }.joined(separator: " · ")
                return SchemaTable(name: name, columns: columns, primaryKey: primary, indexes: indexes,
                                   otherConstraints: foreignKeys, properties: properties, createSQL: row[4], restricted: row[1] == "virtual")
            }
            return SchemaSnapshot(engine: .sqlite, schema: "main", tables: tables)
        }
    }

    private func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
}

extension Postgres {
    func structureSnapshot(schema: String) throws -> SchemaSnapshot {
        try withStructureSnapshot {
            let check = try executeParameters("SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = $1 AND pg_catalog.has_schema_privilege(oid, 'USAGE')", [schema])
            guard !check.rows.isEmpty else { throw DatabaseError(message: (AppLanguage.english ? "Schema missing or inaccessible: \(schema)" : "Schema 不存在或无权访问：\(schema)")) }
            let catalog = try executeParameters("""
                SELECT c.oid::text, c.relname, c.relkind::text, c.relpersistence::text, c.relispartition,
                       EXISTS (SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhrelid = c.oid),
                       c.relrowsecurity, c.relforcerowsecurity, c.reloptions::text,
                       pg_catalog.pg_get_partkeydef(c.oid), pg_catalog.pg_get_expr(c.relpartbound, c.oid),
                       a.amname, t.spcname
                FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                LEFT JOIN pg_catalog.pg_am a ON a.oid = c.relam
                LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = c.reltablespace
                WHERE n.nspname = $1 AND c.relkind IN ('r','p','f') ORDER BY c.relname
                """, [schema], limit: Int.max)
            let tables = try catalog.rows.compactMap { row -> SchemaTable? in
                guard let oid = row[0], let name = row[1] else { return nil }
                let fields = try executeParameters("""
                    SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
                           pg_catalog.pg_get_expr(d.adbin, d.adrelid), a.attgenerated::text, a.attidentity::text,
                           CASE WHEN a.attcollation <> ty.typcollation AND a.attcollation <> 0 THEN
                               CASE WHEN cn.nspname = 'pg_catalog' THEN pg_catalog.quote_ident(col.collname)
                                    ELSE pg_catalog.quote_ident(cn.nspname) || '.' || pg_catalog.quote_ident(col.collname) END
                           END
                    FROM pg_catalog.pg_attribute a
                    JOIN pg_catalog.pg_type ty ON ty.oid = a.atttypid
                    LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                    LEFT JOIN pg_catalog.pg_collation col ON col.oid = a.attcollation
                    LEFT JOIN pg_catalog.pg_namespace cn ON cn.oid = col.collnamespace
                    WHERE a.attrelid = $1::oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
                    """, [oid], limit: Int.max)
                let columns = fields.rows.compactMap { field -> SchemaColumn? in
                    guard let name = field[0], let type = field[1] else { return nil }
                    let props = [field[4].flatMap { $0.isEmpty ? nil : "GENERATED \($0)" },
                                 field[5].flatMap { $0.isEmpty ? nil : "IDENTITY \($0)" }, field[6].map { "COLLATE \($0)" }]
                        .compactMap { $0 }.joined(separator: " ")
                    return SchemaColumn(name: name, type: type, notNull: field[2] == "t", defaultSQL: field[3], special: props)
                }
                let constraints = try executeParameters("""
                    SELECT co.conname, co.contype::text, pg_catalog.pg_get_constraintdef(co.oid), a.attname
                    FROM pg_catalog.pg_constraint co
                    LEFT JOIN LATERAL unnest(CASE WHEN co.contype = 'p' THEN co.conkey END)
                        WITH ORDINALITY k(attnum, position) ON true
                    LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = co.conrelid AND a.attnum = k.attnum
                    WHERE co.conrelid = $1::oid ORDER BY co.conname, k.position
                    """, [oid], limit: Int.max).rows
                let primaryRows = constraints.filter { $0[1] == "p" }
                let primary = primaryRows.first.map { SchemaKey(name: $0[0], columns: primaryRows.compactMap { $0[3] }, definition: $0[2]) }
                let others = constraints.filter { $0[1] != "p" && $0[1] != "n" }.map { "\($0[0] ?? "") \($0[2] ?? "")" }
                let storedIndexes = try executeParameters("""
                    SELECT ix.relname, i.indisunique, i.indisvalid, pg_catalog.pg_get_indexdef(i.indexrelid),
                           pg_catalog.quote_ident(ix.relname), c.oid::regclass::text,
                           EXISTS (SELECT 1 FROM pg_catalog.pg_constraint co WHERE co.conindid = i.indexrelid AND co.contype IN ('p','u','x'))
                    FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class ix ON ix.oid = i.indexrelid
                    JOIN pg_catalog.pg_class c ON c.oid = i.indrelid
                    WHERE i.indrelid = $1::oid AND NOT i.indisprimary ORDER BY ix.relname
                    """, [oid], limit: Int.max).rows
                let indexes = storedIndexes.compactMap { index -> SchemaIndex? in
                    guard let name = index[0], let definition = index[3], let quotedName = index[4], let tableReference = index[5] else { return nil }
                    let unique = index[1] == "t"
                    let prefix = "CREATE \(unique ? "UNIQUE " : "")INDEX \(quotedName) ON \(tableReference) "
                    let suffix = definition.hasPrefix(prefix) ? String(definition.dropFirst(prefix.count)) : nil
                    let available = index[2] == "t" && suffix?.hasPrefix("USING ") == true
                    return SchemaIndex(name: name, definition: suffix.map { "\(unique ? "UNIQUE " : "")\($0)" } ?? definition,
                                       targetDefinition: nil, constraintBacked: index[6] == "t", postgresSuffix: available ? suffix : nil, unique: unique)
                }
                let restricted = row[2] != "r" || row[3] != "p" || row[4] == "t" || row[5] == "t" || row[6] == "t" || row[7] == "t" ||
                    row[8] != nil || (row[11] != nil && row[11] != "heap") || row[12] != nil
                let properties = Array(row.dropFirst(2)).map { $0 ?? "—" }.joined(separator: " | ")
                return SchemaTable(name: name, columns: columns, primaryKey: primary, indexes: indexes,
                                   otherConstraints: others, properties: properties, createSQL: nil, restricted: restricted)
            }
            return SchemaSnapshot(engine: .postgres, schema: schema, tables: tables)
        }
    }
}
