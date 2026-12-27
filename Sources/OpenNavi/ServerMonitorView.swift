import Foundation
import SwiftUI

struct ServerMetric: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let value: String
    let icon: String
}

struct ServerProcessRow: Identifiable, Hashable {
    let id: String
    let user: String
    let database: String
    let client: String
    let state: String
    let duration: String
    let query: String
}

struct ServerMonitorSnapshot {
    let engine: WorkbenchState.ConnectionKind
    let title: String
    let metrics: [ServerMetric]
    let processes: [ServerProcessRow]
    let canKillProcesses: Bool
}

extension Database {
    func serverMonitorSnapshot(title: String) throws -> ServerMonitorSnapshot {
        let version = (try? run("SELECT sqlite_version()").rows.first?[0]) ?? "SQLite"
        let pageSize = Int((try? run("PRAGMA page_size").rows.first?[0]) ?? "0") ?? 0
        let pageCount = Int((try? run("PRAGMA page_count").rows.first?[0]) ?? "0") ?? 0
        let freePages = Int((try? run("PRAGMA freelist_count").rows.first?[0]) ?? "0") ?? 0
        let journal = (try? run("PRAGMA journal_mode").rows.first?[0]) ?? "delete"
        let fk = ((try? run("PRAGMA foreign_keys").rows.first?[0]) ?? "0") == "1" ? ui("已启用") : ui("未启用")
        let sizeBytes = pageSize * pageCount
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)

        let metrics = [
            ServerMetric(title: ui("SQLite 版本"), value: version, icon: "cylinder"),
            ServerMetric(title: ui("数据库大小"), value: sizeText, icon: "internaldrive"),
            ServerMetric(title: ui("日志模式"), value: journal.uppercased(), icon: "doc.text"),
            ServerMetric(title: ui("外键约束"), value: fk, icon: "link"),
            ServerMetric(title: ui("空闲页数"), value: "\(freePages) / \(pageCount)", icon: "square.grid.2x2")
        ]

        // Show per-table row counts in the table area for SQLite
        let tables = (try? objects().filter { !$0.isView }) ?? []
        let rows: [ServerProcessRow] = tables.prefix(100).map { obj in
            let count = (try? run("SELECT COUNT(*) FROM \(obj.qualifiedName)").rows.first?[0]) ?? "—"
            return ServerProcessRow(id: obj.name, user: "main", database: title, client: ui("本地文件"),
                                    state: ui("表"), duration: (AppLanguage.english ? "\(count) rows" : "\(count) 行"), query: "SELECT * FROM \(obj.qualifiedName);")
        }
        return ServerMonitorSnapshot(engine: .sqlite, title: title, metrics: metrics, processes: rows, canKillProcesses: false)
    }
}

extension Postgres {
    func serverMonitorSnapshot(title: String) throws -> ServerMonitorSnapshot {
        let info = try run("""
            SELECT current_setting('server_version'),
                   current_database(),
                   pg_size_pretty(pg_database_size(current_database())),
                   (SELECT count(*) FROM pg_stat_activity)::text,
                   (SELECT count(*) FROM pg_stat_activity WHERE state = 'active')::text
            """).rows.first
        let metrics = [
            ServerMetric(title: "PostgreSQL", value: info?[0] ?? "—", icon: "server.rack"),
            ServerMetric(title: ui("当前数据库"), value: info?[1] ?? "—", icon: "cylinder"),
            ServerMetric(title: ui("数据库大小"), value: info?[2] ?? "—", icon: "internaldrive"),
            ServerMetric(title: ui("总连接数"), value: info?[3] ?? "0", icon: "person.2"),
            ServerMetric(title: ui("活跃查询"), value: info?[4] ?? "0", icon: "bolt.fill")
        ]

        let procRows = try run("""
            SELECT pid::text,
                   COALESCE(usename, ''),
                   COALESCE(datname, ''),
                   COALESCE(client_addr::text, 'local'),
                   COALESCE(state, 'unknown'),
                   COALESCE(EXTRACT(EPOCH FROM (now() - query_start))::int::text || 's', '—'),
                   COALESCE(query, '')
            FROM pg_stat_activity
            ORDER BY CASE WHEN state = 'active' THEN 0 ELSE 1 END, query_start DESC NULLS LAST
            LIMIT 200
            """, limit: 200).rows

        let processes = procRows.compactMap { row -> ServerProcessRow? in
            guard let pid = row[0] else { return nil }
            return ServerProcessRow(id: pid, user: row[1] ?? "", database: row[2] ?? "", client: row[3] ?? "",
                                    state: row[4] ?? "", duration: row[5] ?? "—", query: row[6] ?? "")
        }
        return ServerMonitorSnapshot(engine: .postgres, title: title, metrics: metrics, processes: processes, canKillProcesses: true)
    }

    func cancelBackend(pid: String, terminate: Bool) throws {
        guard let num = Int32(pid) else { throw DatabaseError(message: (AppLanguage.english ? "Invalid process PID: \(pid)" : "无效的进程 PID：\(pid)")) }
        let fn = terminate ? "pg_terminate_backend" : "pg_cancel_backend"
        _ = try run("SELECT pg_catalog.\(fn)(\(num))")
    }
}

extension MySQL {
    func serverMonitorSnapshot(title: String) throws -> ServerMonitorSnapshot {
        let info = try run("""
            SELECT VERSION(),
                   COALESCE(DATABASE(), '—'),
                   (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Threads_connected'),
                   (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Threads_running')
            """).rows.first
        let sizeRow = try? run("""
            SELECT CONCAT(ROUND(SUM(data_length + index_length) / 1024 / 1024, 2), ' MB')
            FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE()
            """).rows.first
        let metrics = [
            ServerMetric(title: ui("MySQL 版本"), value: info?[0] ?? "—", icon: "cylinder.split.1x2"),
            ServerMetric(title: ui("当前数据库"), value: info?[1] ?? "—", icon: "cylinder"),
            ServerMetric(title: ui("当前库大小"), value: sizeRow?[0] ?? "0 MB", icon: "internaldrive"),
            ServerMetric(title: ui("总连接数"), value: info?[2] ?? "0", icon: "person.2"),
            ServerMetric(title: ui("运行中线程"), value: info?[3] ?? "0", icon: "bolt.fill")
        ]

        let procRows = try run("SHOW FULL PROCESSLIST", limit: 200).rows
        let processes = procRows.compactMap { row -> ServerProcessRow? in
            guard row.count >= 8, let id = row[0] else { return nil }
            return ServerProcessRow(id: id, user: row[1] ?? "", database: row[3] ?? "—", client: row[2] ?? "",
                                    state: row[4] ?? (row[6] ?? ""), duration: (row[5] ?? "0") + "s", query: row[7] ?? "")
        }
        return ServerMonitorSnapshot(engine: .mysql, title: title, metrics: metrics, processes: processes, canKillProcesses: true)
    }

    func killProcess(id: String, queryOnly: Bool) throws {
        guard let num = Int64(id) else { throw DatabaseError(message: (AppLanguage.english ? "Invalid MySQL thread ID: \(id)" : "无效的 MySQL 线程 ID：\(id)")) }
        _ = try run(queryOnly ? "KILL QUERY \(num)" : "KILL \(num)")
    }
}

final class ServerMonitorViewModel: ObservableObject {
    @Published var snapshot: ServerMonitorSnapshot?
    @Published var loading = false
    @Published var autoRefresh = false
    @Published var message: String?
    @Published var error: String?
}

struct ServerMonitorView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm = ServerMonitorViewModel()
    let loadSnapshot: @MainActor () async throws -> ServerMonitorSnapshot
    let killProcess: @MainActor (String, Bool) async throws -> Void
    let sqliteMaintain: @MainActor (String) async throws -> String

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(ui("服务器监控"), systemImage: "waveform.path.ecg").font(.title3.weight(.semibold))
                if let snap = vm.snapshot {
                    Text("\(snap.engine.rawValue) · \(snap.title)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(ui("每 3 秒自动刷新"), isOn: $vm.autoRefresh).toggleStyle(.switch).controlSize(.small)
                Button(ui("刷新"), systemImage: "arrow.clockwise") { refresh() }.disabled(vm.loading)
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()

            if let snap = vm.snapshot {
                VStack(spacing: 12) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 10)], spacing: 10) {
                        ForEach(snap.metrics) { metric in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(metric.title, systemImage: metric.icon).font(.caption).foregroundStyle(.secondary)
                                Text(metric.value).font(.headline.monospacedDigit()).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 12)

                    if snap.engine == .sqlite {
                        HStack(spacing: 10) {
                            Button(ui("执行 VACUUM（回收空间）"), systemImage: "sparkles") { runMaintenance("VACUUM") }
                            Button(ui("完整性检查 (integrity_check)"), systemImage: "checkmark.shield") { runMaintenance("PRAGMA integrity_check") }
                            Spacer()
                            if let msg = vm.message { Text(msg).font(.caption).foregroundStyle(.green) }
                        }
                        .padding(.horizontal, 16)
                    } else if let msg = vm.message {
                        HStack {
                            Text(msg).font(.caption).foregroundStyle(.green)
                            Spacer()
                        }.padding(.horizontal, 16)
                    }

                    if let err = vm.error {
                        HStack {
                            Label(err, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                            Spacer()
                        }.padding(.horizontal, 16)
                    }

                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Text(snap.engine == .sqlite ? ui("表名") : "PID / ID").frame(width: 90, alignment: .leading)
                            Text(snap.engine == .sqlite ? "Schema" : ui("用户")).frame(width: 85, alignment: .leading)
                            Text(ui("数据库")).frame(width: 95, alignment: .leading)
                            Text(ui("状态")).frame(width: 85, alignment: .leading)
                            Text(snap.engine == .sqlite ? ui("行数") : ui("耗时")).frame(width: 65, alignment: .leading)
                            Text(snap.engine == .sqlite ? ui("预览 SQL") : ui("当前 SQL / Info")).frame(maxWidth: .infinity, alignment: .leading)
                            if snap.canKillProcesses {
                                Text(ui("操作")).frame(width: 110, alignment: .center)
                            }
                        }
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .background(Color(nsColor: .controlBackgroundColor))
                        Divider()
                        List(snap.processes) { row in
                            HStack(spacing: 8) {
                                Text(row.id).font(.system(.caption, design: .monospaced)).frame(width: 90, alignment: .leading).lineLimit(1)
                                Text(row.user).font(.caption).frame(width: 85, alignment: .leading).lineLimit(1)
                                Text(row.database).font(.caption).frame(width: 95, alignment: .leading).lineLimit(1)
                                Text(row.state).font(.caption).foregroundStyle(row.state == "active" || row.state == "Query" ? .green : .secondary)
                                    .frame(width: 85, alignment: .leading).lineLimit(1)
                                Text(row.duration).font(.caption.monospacedDigit()).frame(width: 65, alignment: .leading).lineLimit(1)
                                Text(row.query.isEmpty ? "—" : row.query.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(.caption, design: .monospaced)).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .help(row.query)
                                if snap.canKillProcesses {
                                    HStack(spacing: 4) {
                                        Button(ui("取消查询")) { terminate(row.id, terminateConnection: false) }.font(.caption2)
                                        Button(ui("断开"), role: .destructive) { terminate(row.id, terminateConnection: true) }.font(.caption2)
                                    }.frame(width: 110)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView(ui("正在读取服务器状态…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 960, height: 620)
        .onAppear { refresh() }
        .task(id: vm.autoRefresh) {
            guard vm.autoRefresh else { return }
            while !Task.isCancelled && vm.autoRefresh {
                try? await Task.sleep(for: .seconds(3))
                if !vm.loading { refresh() }
            }
        }
    }

    private func refresh() {
        vm.loading = true
        vm.error = nil
        Task { @MainActor in
            defer { vm.loading = false }
            do {
                vm.snapshot = try await loadSnapshot()
            } catch {
                vm.error = error.localizedDescription
            }
        }
    }

    private func terminate(_ id: String, terminateConnection: Bool) {
        vm.error = nil
        Task { @MainActor in
            do {
                try await killProcess(id, terminateConnection)
                vm.message = terminateConnection ? (AppLanguage.english ? "Disconnect requested (ID: \(id))." : "已发送断开会话请求（ID: \(id)）。") : (AppLanguage.english ? "Query cancellation requested (ID: \(id))." : "已发送取消查询请求（ID: \(id)）。")
                refresh()
            } catch {
                vm.error = error.localizedDescription
            }
        }
    }

    private func runMaintenance(_ sql: String) {
        vm.error = nil
        Task { @MainActor in
            do {
                vm.message = try await sqliteMaintain(sql)
                refresh()
            } catch {
                vm.error = error.localizedDescription
            }
        }
    }
}
