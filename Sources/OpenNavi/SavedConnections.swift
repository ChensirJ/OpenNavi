import SwiftUI

struct SavedConnections: View {
    @ObservedObject var model: WorkbenchState
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(ui("已保存的连接"), isExpanded: $expanded) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.postgresProfiles, id: \.profileID) { item in
                        row("PG", item.profileDisplayName, item.profileColor) {
                            var profile = item
                            profile.password = password("postgres", item.profileIdentifier)
                            model.postgres = profile
                            model.rememberPostgres = false
                            model.connectionKind = .postgres
                            Task { await model.connectPostgresDraft(direct: true) }
                        }
                    }
                    ForEach(model.mysqlProfiles, id: \.profileID) { item in
                        row("MySQL", item.profileDisplayName, item.profileColor) {
                            var profile = item
                            profile.password = password("mysql", item.profileIdentifier)
                            model.mysql = profile
                            model.connectionKind = .mysql
                            Task { await model.connectMySQLDraft(direct: true) }
                        }
                    }
                    ForEach(model.redisProfiles, id: \.profileIdentifier) { item in
                        row("Redis", item.profileName ?? item.label, .red) {
                            model.redis = item
                            model.redis.password = password("redis", item.profileIdentifier)
                            model.redisAutoConnect = true
                            model.showRedis = true
                        }
                    }
                    ForEach(model.sqliteFiles, id: \.self) { url in
                        row("SQLite", url.lastPathComponent, nil) {
                            model.connectionKind = .sqlite
                            Task { await model.connectSQLiteFile(url, direct: true) }
                        }
                    }
                }
            }.frame(height: CGFloat(min(5, max(1, count))) * 28)
        }
        .padding(10)
        .disabled(model.busy || model.gridEdit != nil || model.testingPostgres)
        .onAppear { model.reloadSaved() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.reloadSaved() }
    }

    private var count: Int { model.postgresProfiles.count + model.mysqlProfiles.count + model.redisProfiles.count + model.sqliteFiles.count }

    private func password(_ engine: String, _ id: UUID?) -> String {
        let saved = id.flatMap { ConnectionKeychain.load(engine: engine, profileID: $0.uuidString) }
        model.savePasswordToKeychain = saved != nil
        return saved ?? ""
    }

    private func row(_ engine: String, _ name: String, _ color: ConnectionColor?, action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color?.swiftUIColor ?? .secondary).frame(width: 7,height: 7)
            Text(engine).font(.caption).foregroundStyle(.secondary)
            Text(name).lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 26).contentShape(Rectangle()).onTapGesture(count: 2, perform: action)
        .help(ui("双击连接 · ") + name).accessibilityAddTraits(.isButton).accessibilityAction { action() }
    }
}
