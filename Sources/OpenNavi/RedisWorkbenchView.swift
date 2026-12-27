import AppKit
import Foundation
import SwiftUI

final class RedisWorkbenchViewModel: ObservableObject {
    @Published var settings = RedisSettings()
    @Published var connected = false
    @Published var dbSize: Int64 = 0
    @Published var searchPattern = "*"
    @Published var keys: [String] = []
    @Published var selectedKey: String?
    @Published var keyType = ""
    @Published var keyTTL: Int64 = -1
    @Published var stringValue = ""
    @Published var hashEntries: [(field: String, value: String)] = []
    @Published var listItems: [String] = []
    @Published var setMembers: [String] = []
    @Published var zsetEntries: [(member: String, score: String)] = []

    @Published var newTTLText = ""
    @Published var addField = ""
    @Published var addValue = ""
    @Published var showNewKey = false
    @Published var newKeyName = ""
    @Published var newKeyKind = "string"
    @Published var newKeyValue = ""

    @Published var cliInput = ""
    @Published var cliOutput = ui("输入任意 Redis 命令（例如 PING、INFO server、SET k v、GET k）后按回车执行。")
    @Published var status = ui("未连接 Redis")
    @Published var errorMessage: String?

    private var client: RedisClient?

    init(settings: RedisSettings = RedisSettings()) {
        self.settings = settings
    }

    func connect() {
        errorMessage = nil
        do {
            let conn = try RedisClient(settings: settings)
            _ = try conn.ping()
            client?.close()
            client = conn
            connected = true
            status = (AppLanguage.english ? "Connected to \(settings.label)" : "已连接 \(settings.label)")
            refreshKeys()
        } catch {
            errorMessage = error.localizedDescription
            connected = false
        }
    }

    func disconnect() {
        client?.close()
        client = nil
        connected = false
        keys = []
        selectedKey = nil
        status = ui("已断开连接")
    }

    func switchDatabase(_ db: Int) {
        settings.database = db
        guard let client else { return }
        do {
            try client.select(db: db)
            selectedKey = nil
            refreshKeys()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshKeys() {
        guard let client else { return }
        errorMessage = nil
        do {
            dbSize = try client.dbSize()
            keys = try client.scanKeys(pattern: searchPattern, limit: 500)
            status = (AppLanguage.english ? "DB \(settings.database) · \(dbSize) keys (\(keys.count) shown)" : "DB \(settings.database) · 共 \(dbSize) 个 Key（显示 \(keys.count) 个）")
            if let sel = selectedKey, keys.contains(sel) {
                loadKey(sel)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadKey(_ key: String) {
        guard let client else { return }
        selectedKey = key
        errorMessage = nil
        do {
            keyType = try client.keyType(key)
            keyTTL = try client.ttl(key)
            newTTLText = keyTTL > 0 ? String(keyTTL) : ""
            switch keyType {
            case "string": stringValue = try client.get(key) ?? ""
            case "hash": hashEntries = try client.hgetall(key)
            case "list": listItems = try client.lrange(key)
            case "set": setMembers = try client.smembers(key)
            case "zset": zsetEntries = try client.zrangeWithScores(key)
            default: break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveString() {
        guard let client, let key = selectedKey else { return }
        do {
            try client.set(key, value: stringValue, ttlSeconds: keyTTL > 0 ? keyTTL : nil)
            status = (AppLanguage.english ? "Saved key “\(key)”." : "已保存 Key「\(key)」。")
        } catch { errorMessage = error.localizedDescription }
    }

    func updateTTL() {
        guard let client, let key = selectedKey else { return }
        do {
            let trimmed = newTTLText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "-1" {
                try client.persist(key)
                keyTTL = -1
                status = (AppLanguage.english ? "“\(key)” will not expire." : "已将「\(key)」设为永不过期。")
            } else if let sec = Int64(trimmed), sec > 0 {
                try client.expire(key, seconds: sec)
                keyTTL = sec
                status = (AppLanguage.english ? "Updated “\(key)” TTL to \(sec)s." : "已更新「\(key)」TTL 为 \(sec)s。")
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func deleteSelectedKey() {
        guard let client, let key = selectedKey else { return }
        do {
            try client.delete(key)
            selectedKey = nil
            refreshKeys()
            status = (AppLanguage.english ? "Deleted key “\(key)”." : "已删除 Key「\(key)」。")
        } catch { errorMessage = error.localizedDescription }
    }

    func addCollectionItem() {
        guard let client, let key = selectedKey else { return }
        do {
            switch keyType {
            case "hash": try client.hset(key, field: addField, value: addValue)
            case "list": try client.rpush(key, value: addValue)
            case "set": try client.sadd(key, member: addValue)
            case "zset": try client.zadd(key, score: addField.isEmpty ? "0" : addField, member: addValue)
            default: break
            }
            addField = ""; addValue = ""
            loadKey(key)
        } catch { errorMessage = error.localizedDescription }
    }

    func deleteHashField(_ field: String) {
        guard let client, let key = selectedKey else { return }
        do {
            try client.hdel(key, field: field)
            loadKey(key)
        } catch { errorMessage = error.localizedDescription }
    }

    func createNewKey() {
        guard let client else { return }
        let name = newKeyName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            switch newKeyKind {
            case "string": try client.set(name, value: newKeyValue)
            case "hash": try client.hset(name, field: "field1", value: newKeyValue.isEmpty ? "value1" : newKeyValue)
            case "list": try client.rpush(name, value: newKeyValue.isEmpty ? "item1" : newKeyValue)
            case "set": try client.sadd(name, member: newKeyValue.isEmpty ? "member1" : newKeyValue)
            case "zset": try client.zadd(name, score: "1", member: newKeyValue.isEmpty ? "member1" : newKeyValue)
            default: break
            }
            showNewKey = false; newKeyName = ""; newKeyValue = ""
            refreshKeys()
            loadKey(name)
        } catch { errorMessage = error.localizedDescription }
    }

    func runCLI() {
        guard let client else { return }
        let args = RedisClient.parseCommandLine(cliInput)
        guard !args.isEmpty else { return }
        do {
            let reply = try client.command(args)
            cliOutput = "> \(cliInput)\n\(reply.display)"
            cliInput = ""
            refreshKeys()
        } catch {
            cliOutput = "> \(cliInput)\n\(error.localizedDescription)"
        }
    }
}

struct RedisWorkbenchView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm: RedisWorkbenchViewModel
    private let autoConnect: Bool

    #if WORKBENCH_DATABASE_TEST
    init(snapshot: RedisWorkbenchViewModel) {
        _vm = StateObject(wrappedValue: snapshot)
        autoConnect = false
    }
    #endif

    init(initialSettings: RedisSettings = RedisSettings(), autoConnect: Bool = false) {
        _vm = StateObject(wrappedValue: RedisWorkbenchViewModel(settings: initialSettings))
        self.autoConnect = autoConnect
    }

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(spacing: 0) {
            connectionBar
            Divider()
            if vm.connected {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        keySidebar.frame(width: 305).frame(maxHeight: .infinity, alignment: .top)
                        Divider()
                        valueInspector.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.frame(maxHeight: .infinity)
                    Divider()
                    cliConsole.frame(height: 190)
                }
            } else {
                ContentUnavailableView(ui("连接到 Redis 服务器"), systemImage: "bolt.horizontal.circle",
                                       description: Text(ui("输入主机、端口和密码后点击「连接」即可浏览 Key、编辑数据并执行 Redis CLI 命令。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                if let err = vm.errorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                } else {
                    Text(vm.status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: 1020, height: 680)
        .onAppear {
            if autoConnect && !vm.connected { vm.connect() }
        }
        .onDisappear { vm.disconnect() }
    }

    private var connectionBar: some View {
        HStack(spacing: 8) {
            Label("Redis", systemImage: "bolt.horizontal.circle.fill").font(.headline).foregroundStyle(.red)
            TextField(ui("主机"), text: $vm.settings.host).textFieldStyle(.roundedBorder).frame(width: 125)
            TextField(ui("端口"), text: $vm.settings.port).textFieldStyle(.roundedBorder).frame(width: 65)
            SecureField(ui("密码（可选）"), text: $vm.settings.password).textFieldStyle(.roundedBorder).frame(width: AppLanguage.english ? 150 : 110)
            WorkbenchChoice("DB", selection: Binding(get: { vm.settings.database }, set: { vm.switchDatabase($0) }), showTitle: false, display: { Text("DB \(vm.settings.database)") }) {
                ForEach(0..<16, id: \.self) { db in Text("DB \(db)").tag(db) }
            }.labelsHidden().frame(width: 78)
            if vm.connected {
                Button(ui("断开")) { vm.disconnect() }
                Button(ui("新建 Key"), systemImage: "plus") { vm.showNewKey.toggle() }
            } else {
                Button(ui("连接"), systemImage: "bolt.fill") { vm.connect() }.buttonStyle(WorkbenchButtonStyle(primary: true))
            }
            Spacer()
            Button(ui("关闭")) { dismiss() }
        }
        .padding(12).background(WorkbenchPalette.canvas)
    }

    private var keySidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField(ui("搜索模式（如 user:*）"), text: $vm.searchPattern)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { vm.refreshKeys() }
                Button("", systemImage: "arrow.clockwise") { vm.refreshKeys() }
                    .labelStyle(.iconOnly)
            }.padding(8)
            if vm.showNewKey {
                VStack(spacing: 6) {
                    TextField(ui("新 Key 名称"), text: $vm.newKeyName).textFieldStyle(.roundedBorder)
                    HStack {
                        WorkbenchChoice(ui("类型"), selection: $vm.newKeyKind, showTitle: false, display: { Text(vm.newKeyKind.capitalized) }) {
                            Text("String").tag("string"); Text("Hash").tag("hash")
                            Text("List").tag("list"); Text("Set").tag("set"); Text("ZSet").tag("zset")
                        }.labelsHidden()
                        Button(ui("创建")) { vm.createNewKey() }.buttonStyle(WorkbenchButtonStyle(primary: true))
                    }
                    TextField(ui("初始值"), text: $vm.newKeyValue).textFieldStyle(.roundedBorder)
                }.padding(8).background(Color(nsColor: .controlBackgroundColor))
            }
            Divider()
            List(vm.keys, id: \.self, selection: Binding(get: { vm.selectedKey }, set: { if let k = $0 { vm.loadKey(k) } })) { key in
                Label(key, systemImage: "key").font(.system(.callout, design: .monospaced)).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var valueInspector: some View {
        if let key = vm.selectedKey {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(vm.keyType.uppercased())
                        .font(.caption.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.red.opacity(0.85), in: Capsule())
                    Text(key).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    TextField(ui("TTL (秒)"), text: $vm.newTTLText).textFieldStyle(.roundedBorder).frame(width: 85)
                    Button(ui("设 TTL")) { vm.updateTTL() }
                    Button(ui("删除"), role: .destructive) { vm.deleteSelectedKey() }
                }
                Divider()
                switch vm.keyType {
                case "string":
                    TextEditor(text: $vm.stringValue)
                        .font(.system(.body, design: .monospaced))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    HStack {
                        Spacer()
                        Button(ui("保存 String 值"), systemImage: "checkmark.circle.fill") { vm.saveString() }
                            .buttonStyle(WorkbenchButtonStyle(primary: true))
                    }
                case "hash":
                    HStack {
                        TextField("Field", text: $vm.addField).textFieldStyle(.roundedBorder)
                        TextField("Value", text: $vm.addValue).textFieldStyle(.roundedBorder)
                        Button(ui("写入 HSET")) { vm.addCollectionItem() }.disabled(vm.addField.isEmpty)
                    }
                    List(vm.hashEntries, id: \.field) { entry in
                        HStack {
                            Text(entry.field).font(.system(.callout, design: .monospaced)).frame(width: 160, alignment: .leading)
                            Text(entry.value).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Button(role: .destructive) { vm.deleteHashField(entry.field) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                        }
                    }
                case "list":
                    HStack {
                        TextField(ui("新元素"), text: $vm.addValue).textFieldStyle(.roundedBorder)
                        Button(ui("追加 RPUSH")) { vm.addCollectionItem() }.disabled(vm.addValue.isEmpty)
                    }
                    List(Array(vm.listItems.enumerated()), id: \.offset) { idx, item in
                        HStack {
                            Text("#\(idx)").font(.caption).foregroundStyle(.secondary).frame(width: 36, alignment: .leading)
                            Text(item).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                case "set":
                    HStack {
                        TextField(ui("新成员"), text: $vm.addValue).textFieldStyle(.roundedBorder)
                        Button(ui("添加 SADD")) { vm.addCollectionItem() }.disabled(vm.addValue.isEmpty)
                    }
                    List(vm.setMembers, id: \.self) { member in
                        Text(member).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                case "zset":
                    HStack {
                        TextField("Score", text: $vm.addField).textFieldStyle(.roundedBorder).frame(width: 80)
                        TextField("Member", text: $vm.addValue).textFieldStyle(.roundedBorder)
                        Button(ui("添加 ZADD")) { vm.addCollectionItem() }.disabled(vm.addValue.isEmpty)
                    }
                    List(vm.zsetEntries, id: \.member) { entry in
                        HStack {
                            Text(entry.score).font(.system(.callout, design: .monospaced)).foregroundStyle(.orange).frame(width: 80, alignment: .leading)
                            Text(entry.member).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                default:
                    Text((AppLanguage.english ? "No visual editor for type: \(vm.keyType)" : "暂不支持可视化编辑的类型：\(vm.keyType)")).foregroundStyle(.secondary)
                }
            }.padding(14)
        } else {
            ContentUnavailableView(ui("选择左侧 Key 查看内容"), systemImage: "key")
        }
    }

    private var cliConsole: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Redis CLI", systemImage: "terminal").font(.caption.weight(.semibold))
                Menu(ui("命令模板")) {
                    ForEach(["PING","INFO server","INFO memory","INFO stats","DBSIZE","TIME","SCAN 0 MATCH * COUNT 100","TYPE key","TTL key","GET key","STRLEN key","HGETALL key","HLEN key","LRANGE key 0 49","SMEMBERS key","ZRANGE key 0 49 WITHSCORES","XLEN key","XRANGE key - + COUNT 20","SET demo:message hello EX 60","HSET demo:hash name OpenNavi","LPUSH demo:list hello","SADD demo:set apple","ZADD demo:rank 100 alice"], id: \.self) { command in
                        Button(command) {
                            vm.cliInput = command.replacingOccurrences(of: " key", with: " " + (vm.selectedKey ?? "key"))
                        }
                    }
                }.fixedSize()
                Button(ui("清空")) { vm.cliOutput = "" }
                Spacer()
            }
            ScrollView {
                Text(vm.cliOutput)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                RedisCommandField(text: $vm.cliInput, submit: vm.runCLI).frame(height: 26)
                Button(ui("执行")) { vm.runCLI() }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct RedisCommandField: NSViewRepresentable {
    @Binding var text: String
    let submit: () -> Void
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: RedisCommandField
        init(_ owner: RedisCommandField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { owner.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            owner.text = textView.string
            owner.submit()
            textView.string = owner.text
            return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.placeholderString = ui("输入 Redis 命令，按回车执行")
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text { field.stringValue = text }
    }
}
