import Foundation

// Opt-in application commands for the disposable desktop acceptance fixture.
@MainActor enum OpenNaviAutomation {
    private static var claimed = false
    private static let fixture = DatabaseObject(schema: "opennavi_gui_acceptance", name: "gui_grid_workflow", isView: false)

    private struct Request: Decodable {
        let action: String
        var column: String?
        var text: String?
        var direction: String?
        var row: Int?
        var value: String?
        var rankOrNull: Bool?
    }

    static func serveIfEnabled(_ model: WorkbenchState) async {
        let args = CommandLine.arguments
        guard !claimed, let flag = args.firstIndex(of: "--mcp-directory"), args.indices.contains(flag + 1),
              args[flag + 1].hasPrefix("/"),
              let password = ProcessInfo.processInfo.environment["OPENNAVI_MCP_TEST_PASSWORD"] else { return }
        let directory = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              attributes[.posixPermissions] as? Int == 0o700 else { return }
        claimed = true
        let settings = PostgresSettings(host: "127.0.0.1", port: "15432", database: "postgres", user: "postgres",
                                       password: password, sslMode: "disable")
        while !Task.isCancelled {
            let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])) ?? []
            for requestURL in entries where requestURL.pathExtension == "request" {
                let id = requestURL.deletingPathExtension().lastPathComponent
                guard UUID(uuidString: id) != nil,
                      let info = try? requestURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 16_384 else { continue }
                let reply: [String: Any]
                do {
                    let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: requestURL))
                    try FileManager.default.removeItem(at: requestURL)
                    try await execute(request, on: model, settings: settings)
                    reply = ["state": await snapshot(model, settings: settings)]
                } catch {
                    try? FileManager.default.removeItem(at: requestURL)
                    reply = ["error": error.localizedDescription, "state": await snapshot(model, settings: settings)]
                }
                if let data = try? JSONSerialization.data(withJSONObject: reply) {
                    try? data.write(to: directory.appendingPathComponent("\(id).response"), options: .atomic)
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func execute(_ request: Request, on model: WorkbenchState, settings: PostgresSettings) async throws {
        guard !model.busy, model.gridEdit?.saving != true, model.tabToClose == nil,
              model.columnFilterDraft == nil, model.tableEditor == nil else { throw DatabaseError(message: (AppLanguage.english ? "OpenNavi is busy or has an open dialog." : "OpenNavi 当前忙碌或有对话框。")) }
        if request.action == "state" { return }
        if request.action == "open_fixture" {
            guard model.gridEdit == nil else { throw DatabaseError(message: (AppLanguage.english ? "Save or discard drafts first." : "请先保存或取消草稿。")) }
            if model.connectionLabel != nil, !(await model.session.matchesAutomationConnection(settings)) {
                model.newBlankQueryTab()
            }
            model.busy = true
            defer { model.busy = false }
            if !(await model.session.matchesAutomationConnection(settings)) {
                guard model.connectionLabel == nil else { throw DatabaseError(message: (AppLanguage.english ? "This tab is already connected." : "当前标签已有其他连接。")) }
                model.objects = try await model.session.open(settings)
                model.updateConnectionLabel(settings.label)
            }
            try await model.loadTablePage(fixture)
            return
        }
        guard model.pagedTable == fixture, await model.session.matchesAutomationConnection(settings) else {
            throw DatabaseError(message: (AppLanguage.english ? "Open the acceptance-test table first." : "请先打开专用验收表。"))
        }
        switch request.action {
        case "stage":
            guard let row = request.row, row > 0, model.result.rows.indices.contains(row - 1),
                  let column = model.result.columns.firstIndex(of: "title"),
                  let cell = model.gridCell(row: row - 1, column: column), let value = request.value else {
                throw DatabaseError(message: (AppLanguage.english ? "Enter a valid row number on this page and a draft title." : "请输入当前页有效的行号和 title 草稿。"))
            }
            await model.beginGridEdit(row: row - 1, column: column)
            guard model.gridEdit?.active == cell else { throw DatabaseError(message: model.gridEdit?.error ?? model.failure ?? (AppLanguage.english ? "This record cannot be edited." : "无法编辑该记录。")) }
            model.setGridValue(value)
        case "commit":
            guard model.gridEdit?.hasChanges == true else { throw DatabaseError(message: (AppLanguage.english ? "No pending drafts." : "没有待提交的草稿。")) }
            await model.saveGridEdit()
            if let error = model.gridEdit?.error { throw DatabaseError(message: error) }
        case "discard": model.discardGridEdit()
        case "page", "filter", "sort":
            model.busy = true
            defer { model.busy = false }
            if request.action == "page" {
                let backwards = request.direction == "previous"
                guard model.resultMode == .table,
                      backwards ? model.hasPreviousTablePage : request.direction == "next" && model.result.truncated else {
                    throw DatabaseError(message: (AppLanguage.english ? "No page in this direction." : "该方向不可翻页。"))
                }
                try await model.turnTablePage(fixture, backwards: backwards)
                return
            }
            guard model.gridEdit == nil else { throw DatabaseError(message: (AppLanguage.english ? "Save or discard drafts first." : "请先保存或取消草稿。")) }
            if request.action == "sort" {
                guard let column = request.column, model.result.columns.contains(column),
                      let direction = request.direction, ["asc", "desc"].contains(direction) else { throw DatabaseError(message: (AppLanguage.english ? "Invalid sort column or direction." : "无效的排序列或方向。")) }
                try await model.applyTableSort([.init(column: column, ascending: direction == "asc")])
            } else {
                let rankFilter = Postgres.ColumnFilter(match: .any, conditions: [
                    .init(column: "rank", comparison: .equal, value: "2"), .init(column: "rank", comparison: .isNull)
                ])
                try await model.loadTablePage(fixture, filter: request.text ?? "", sort: model.tableSort,
                                              columnFilter: request.rankOrNull == true ? rankFilter : .init())
            }
        default: throw DatabaseError(message: (AppLanguage.english ? "Unknown app command." : "未知应用命令。"))
        }
    }

    private static func snapshot(_ model: WorkbenchState, settings: PostgresSettings) async -> [String: Any] {
        guard await model.session.matchesAutomationConnection(settings), model.pagedTable == fixture else {
            return ["fixtureOpen": false, "status": (AppLanguage.english ? "Test table not open" : "验收表未打开")]
        }
        let rows = model.result.rows
        let samples = Array(rows.indices.prefix(3)) + (rows.count > 3 ? [rows.count - 1] : [])
        let visible: [[String: Any]] = samples.map { index in
            let original = rows[index].map { ($0.map { String($0.prefix(160)) } as Any?) ?? NSNull() }
            let title = model.result.columns.firstIndex(of: "title")
            let cell = title.flatMap { model.gridCell(row: index, column: $0) }
            let draft = cell.flatMap { model.gridEdit?.value(at: $0) }
            return ["row": index + 1, "values": original, "draftTitle": draft.map { String($0.prefix(160)) } as Any? ?? NSNull()]
        }
        return ["fixtureOpen": true, "page": model.resultPage + 1, "previous": model.hasPreviousTablePage, "next": model.result.truncated,
                "columns": model.result.columns, "samples": visible,
                "rowCount": rows.count, "filter": model.appliedTableFilter, "conditions": model.columnFilter.allConditions.count,
                "sort": model.tableSort.map { ["column": $0.column, "direction": $0.ascending ? "asc" : "desc"] },
                "draftRows": model.gridEdit?.changes.count ?? 0, "status": model.status]
    }
}
