import Foundation
import SwiftUI

struct DatabaseUserEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let privilegesSummary: String
    let canLogin: Bool
}

extension Postgres {
    func listUsers() throws -> [DatabaseUserEntry] {
        let rows = try run("""
            SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolcanlogin
            FROM pg_catalog.pg_roles
            WHERE rolname !~ '^pg_'
            ORDER BY rolname
            """, limit: 500).rows
        return rows.compactMap { row in
            guard let name = row[0] else { return nil }
            let flags = [
                row[1] == "t" ? "SUPERUSER" : nil,
                row[2] == "t" ? "CREATEDB" : nil,
                row[3] == "t" ? "CREATEROLE" : nil,
                row[4] == "t" ? "LOGIN" : "NOLOGIN"
            ].compactMap { $0 }.joined(separator: " · ")
            return DatabaseUserEntry(id: name, name: name, host: "local/remote", privilegesSummary: flags, canLogin: row[4] == "t")
        }
    }
}

extension MySQL {
    func listUsers() throws -> [DatabaseUserEntry] {
        let rows = try run("""
            SELECT User, Host, Super_priv, Create_priv, Grant_priv
            FROM mysql.user
            ORDER BY User, Host
            """, limit: 500).rows
        return rows.compactMap { row in
            guard let user = row[0], let host = row[1] else { return nil }
            let flags = [
                row[2] == "Y" ? "SUPER" : nil,
                row[3] == "Y" ? "CREATE" : nil,
                row[4] == "Y" ? "GRANT" : nil
            ].compactMap { $0 }.joined(separator: " · ")
            return DatabaseUserEntry(id: "\(user)@\(host)", name: user, host: host,
                                     privilegesSummary: flags.isEmpty ? "STANDARD" : flags, canLogin: true)
        }
    }
}

final class UserManagerViewModel: ObservableObject {
    @Published var users: [DatabaseUserEntry] = []
    @Published var selectedUser: DatabaseUserEntry?
    @Published var newUsername = ""
    @Published var newHost = "%"
    @Published var newPassword = ""
    @Published var isSuperuser = false
    @Published var grantTarget = ""
    @Published var grantSelect = true
    @Published var grantInsert = false
    @Published var grantUpdate = false
    @Published var grantDelete = false
    @Published var message: String?
    @Published var errorMessage: String?
    @Published var busy = false
}

struct UserManagerView: View {
    @Environment(\.dismiss) private var dismiss
    let engine: WorkbenchState.ConnectionKind
    let loadUsers: @MainActor () async throws -> [DatabaseUserEntry]
    let runSQL: @MainActor (String) async throws -> Void

    @StateObject private var vm = UserManagerViewModel()

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label((AppLanguage.english ? "Users & Privileges (\(engine.rawValue))" : "用户与权限管理（\(engine.rawValue)）"), systemImage: "person.badge.key").font(.title3.weight(.semibold))
                Spacer()
                Button(ui("刷新"), systemImage: "arrow.clockwise") { refresh() }
                Button(ui("关闭")) { dismiss() }
            }
            .padding(16).background(WorkbenchPalette.canvas)
            Divider()

            if engine == .sqlite {
                ContentUnavailableView(ui("SQLite 为单文件嵌入式数据库"), systemImage: "person.slash",
                                       description: Text(ui("SQLite 不包含服务端用户角色体系；请连接 PostgreSQL 或 MySQL 管理账号与权限。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(vm.users, selection: $vm.selectedUser) { user in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(engine == .mysql ? "\(user.name)@\(user.host)" : user.name, systemImage: "person.circle")
                                .font(.callout.weight(.medium))
                            Text(user.privilegesSummary).font(.caption2).foregroundStyle(.secondary)
                        }
                        .tag(user)
                    }.frame(minWidth: 230, idealWidth: 265)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            GroupBox(ui("新建账号 / 角色")) {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 10) {
                                        Text(ui("用户名"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 64, alignment: .trailing)
                                        TextField(ui("输入用户名"), text: $vm.newUsername)
                                    }
                                    if engine == .mysql {
                                        HStack(spacing: 10) {
                                            Text(ui("允许主机"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 64, alignment: .trailing)
                                            TextField(ui("允许主机（如 % 或 localhost）"), text: $vm.newHost)
                                        }
                                    }
                                    HStack(spacing: 10) {
                                        Text(ui("密码"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 64, alignment: .trailing)
                                        SecureField(ui("输入密码"), text: $vm.newPassword)
                                    }
                                    if engine == .postgres {
                                        HStack(spacing: 10) {
                                            Color.clear.frame(width: 64, height: 1)
                                            Toggle(ui("授予 SUPERUSER（谨慎）"), isOn: $vm.isSuperuser)
                                                .font(.callout)
                                        }
                                    }
                                    HStack {
                                        Spacer()
                                        Button(ui("创建账号"), systemImage: "person.badge.plus") { createUser() }
                                            .buttonStyle(WorkbenchButtonStyle(primary: true))
                                            .disabled(vm.busy || vm.newUsername.trimmingCharacters(in: .whitespaces).isEmpty)
                                    }
                                }.padding(.top, 4)
                            }

                            if let sel = vm.selectedUser {
                                GroupBox((AppLanguage.english ? "Grant / Revoke · \(engine == .mysql ? "\(sel.name)@\(sel.host)" : sel.name)" : "权限授予 / 撤销 · \(engine == .mysql ? "\(sel.name)@\(sel.host)" : sel.name)")) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        TextField(engine == .mysql ? ui("目标对象（如 mydb.* 或 mydb.orders）") : ui("目标表或 ALL TABLES IN SCHEMA public"),
                                                  text: $vm.grantTarget)
                                        HStack(spacing: 14) {
                                            Toggle("SELECT", isOn: $vm.grantSelect)
                                            Toggle("INSERT", isOn: $vm.grantInsert)
                                            Toggle("UPDATE", isOn: $vm.grantUpdate)
                                            Toggle("DELETE", isOn: $vm.grantDelete)
                                        }
                                        HStack {
                                            Button(ui("授予 GRANT"), systemImage: "checkmark.shield") { applyGrant(revoke: false, user: sel) }
                                                .buttonStyle(WorkbenchButtonStyle(primary: true))
                                            Button(ui("撤销 REVOKE"), systemImage: "xmark.shield") { applyGrant(revoke: true, user: sel) }
                                            Spacer()
                                            Button(ui("删除账号"), role: .destructive) { dropUser(sel) }
                                        }
                                        .disabled(vm.busy || vm.grantTarget.trimmingCharacters(in: .whitespaces).isEmpty && false)
                                    }.padding(8)
                                }
                            }

                            if let msg = vm.message {
                                Label(msg, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                            }
                            if let err = vm.errorMessage {
                                Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                            }
                        }.padding(16)
                    }
                }
            }
        }
        .frame(width: 860, height: 560)
        .onAppear { if engine != .sqlite { refresh() } }
    }

    private func refresh() {
        vm.busy = true; vm.errorMessage = nil
        Task { @MainActor in
            defer { vm.busy = false }
            do { vm.users = try await loadUsers() }
            catch { vm.errorMessage = error.localizedDescription }
        }
    }

    private func createUser() {
        let name = vm.newUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = vm.newPassword.replacingOccurrences(of: "'", with: "''")
        let sql: String
        if engine == .postgres {
            let roleId = Database.identifier(name)
            let superClause = vm.isSuperuser ? "SUPERUSER " : ""
            sql = "CREATE ROLE \(roleId) WITH LOGIN \(superClause)PASSWORD '\(pwd)';"
        } else {
            let escapedUser = name.replacingOccurrences(of: "'", with: "''")
            let escapedHost = vm.newHost.replacingOccurrences(of: "'", with: "''")
            sql = "CREATE USER '\(escapedUser)'@'\(escapedHost)' IDENTIFIED BY '\(pwd)';"
        }
        execute(sql, success: (AppLanguage.english ? "Created user \(name)." : "已创建账号 \(name)。")) {
            vm.newUsername = ""; vm.newPassword = ""
        }
    }

    private func applyGrant(revoke: Bool, user: DatabaseUserEntry) {
        let target = vm.grantTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { vm.errorMessage = ui("请填写目标对象（表或库）。"); return }
        let privs = [vm.grantSelect ? "SELECT" : nil, vm.grantInsert ? "INSERT" : nil, vm.grantUpdate ? "UPDATE" : nil, vm.grantDelete ? "DELETE" : nil].compactMap { $0 }
        guard !privs.isEmpty else { vm.errorMessage = ui("请至少选择一项权限。"); return }
        let action = revoke ? "REVOKE" : "GRANT"
        let prep = revoke ? "FROM" : "TO"
        let grantee: String
        if engine == .postgres {
            grantee = Database.identifier(user.name)
        } else {
            grantee = "'\(user.name.replacingOccurrences(of: "'", with: "''"))'@'\(user.host.replacingOccurrences(of: "'", with: "''"))'"
        }
        let sql = "\(action) \(privs.joined(separator: ", ")) ON \(target) \(prep) \(grantee);"
        execute(sql, success: (AppLanguage.english ? "Executed: \(sql)" : "已执行：\(sql)"))
    }

    private func dropUser(_ user: DatabaseUserEntry) {
        let sql: String
        if engine == .postgres {
            sql = "DROP ROLE \(Database.identifier(user.name));"
        } else {
            sql = "DROP USER '\(user.name.replacingOccurrences(of: "'", with: "''"))'@'\(user.host.replacingOccurrences(of: "'", with: "''"))';"
        }
        execute(sql, success: (AppLanguage.english ? "Deleted user \(user.name)." : "已删除账号 \(user.name)。")) {
            vm.selectedUser = nil
        }
    }

    private func execute(_ sql: String, success: String, after: (() -> Void)? = nil) {
        vm.busy = true; vm.errorMessage = nil; vm.message = nil
        Task { @MainActor in
            defer { vm.busy = false }
            do {
                try await runSQL(sql)
                vm.message = success
                after?()
                vm.users = try await loadUsers()
            } catch {
                vm.errorMessage = error.localizedDescription
            }
        }
    }
}
