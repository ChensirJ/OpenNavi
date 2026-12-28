import SwiftUI

struct SavedConnections: View {
    @ObservedObject var model: WorkbenchState
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(ui("已保存的连接"), isExpanded: $expanded) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.postgresProfiles, id: \.profileID) { item in
                        row("PG", item.profileDisplayName, item.profileColor, action: {
                            var profile = item
                            profile.password = password("postgres", item.profileIdentifier)
                            model.postgres = profile
                            model.rememberPostgres = false
                            model.connectionKind = .postgres
                            Task { await model.connectPostgresDraft(direct: true) }
                        }, remove: {
                            model.removeProfile(item)
                        })
                    }
                    ForEach(model.mysqlProfiles, id: \.profileID) { item in
                        row("MySQL", item.profileDisplayName, item.profileColor, action: {
                            var profile = item
                            profile.password = password("mysql", item.profileIdentifier)
                            model.mysql = profile
                            model.connectionKind = .mysql
                            Task { await model.connectMySQLDraft(direct: true) }
                        }, remove: {
                            model.removeMySQLProfile(item)
                        })
                    }
                    ForEach(model.redisProfiles, id: \.profileIdentifier) { item in
                        row("Redis", item.profileName ?? item.label, .red, action: {
                            model.redis = item
                            model.redis.password = password("redis", item.profileIdentifier)
                            model.redisAutoConnect = true
                            model.showRedis = true
                        }, remove: {
                            model.removeRedisProfile(item)
                        })
                    }
                    ForEach(model.sqliteFiles, id: \.self) { url in
                        row("SQLite", url.lastPathComponent, nil, action: {
                            model.connectionKind = .sqlite
                            Task { await model.connectSQLiteFile(url, direct: true) }
                        }, remove: {
                            model.forgetSQLiteFile(url)
                        })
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
        return saved ?? ""
    }

    private func row(_ engine: String, _ name: String, _ color: ConnectionColor?, action: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(color?.swiftUIColor ?? .secondary)
                .frame(width: 7, height: 7)
            Text(engine)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .center)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            Text(name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ui("移除"))
        }
        .padding(.horizontal, 4)
        .frame(height: 26)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: action)
        .contextMenu {
            Button(ui("连接")) { action() }
            Divider()
            Button(ui("移除"), role: .destructive) { remove() }
        }
        .help(ui("双击连接 · ") + name)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }
}
