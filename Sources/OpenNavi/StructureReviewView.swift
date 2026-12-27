import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class StructureReviewState: ObservableObject, Identifiable {
    let id = UUID()
    let source: String
    let target: String
    let changes: [StructureChange]
    @Published var selection: Set<UUID> = []
    @Published var details: UUID?
    @Published var showingDDL = false
    @Published var status = ""

    init(source: String, target: String, changes: [StructureChange]) {
        self.source = source
        self.target = target
        self.changes = changes
        details = changes.first?.id
    }

    var script: String { StructureComparison.preview(changes, selected: selection) }
    var missingTables: [String] { StructureComparison.missingTables(changes, selected: selection) }

    func toggle(_ id: UUID, selected: Bool) {
        if selected { selection.insert(id) } else { selection.remove(id) }
        details = id
    }
}

struct StructureReviewView: View {
    @ObservedObject var model: StructureReviewState
    @Environment(\.dismiss) private var dismiss

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("结构比较")).font(.title2)
            HStack(alignment: .top, spacing: 18) {
                endpoint(ui("源 · 期望结构"), model.source, icon: "arrow.up.right")
                Image(systemName: "arrow.right").foregroundStyle(.secondary).padding(.top, 13)
                endpoint(ui("目标 · 当前结构"), model.target, icon: "scope")
            }
            if model.changes.isEmpty {
                ContentUnavailableView(ui("所比较的结构相同"), systemImage: "checkmark.circle",
                                       description: Text(ui("表、列、主键和可读索引未发现差异。")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.showingDDL {
                ScrollView([.vertical, .horizontal]) {
                    Text(model.script).font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(12)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }.background(.background, in: RoundedRectangle(cornerRadius: 8))
                Text(ui("脚本未执行。删除、类型修改和依赖对象变更可能影响现有数据，请在目标库上审阅后运行。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HSplitView {
                    List(selection: $model.details) {
                        ForEach(model.changes) { change in
                            HStack {
                                Toggle("", isOn: Binding(get: { model.selection.contains(change.id) }, set: { model.toggle(change.id, selected: $0) }))
                                    .toggleStyle(.checkbox).labelsHidden().disabled(change.steps.isEmpty)
                                    .accessibilityLabel((AppLanguage.english ? "Select \(change.title)" : "选择 \(change.title)"))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(change.title).lineLimit(1)
                                    Text(change.table).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if change.steps.isEmpty { Image(systemName: "hand.raised").help(ui("需人工迁移")) }
                                else if change.destructive { Image(systemName: "exclamationmark.triangle").help(ui("可能删除数据或约束")) }
                            }.tag(change.id)
                        }
                    }.frame(minWidth: 260, idealWidth: 310)
                    if let change = model.changes.first(where: { $0.id == model.details }) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                Text(change.title).font(.headline)
                                detail(ui("源"), change.source)
                                detail(ui("目标"), change.target)
                                if let notice = change.notice { Label(notice, systemImage: "info.circle").font(.callout) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        }.frame(minWidth: 340)
                    }
                }
            }
            HStack {
                Button(ui("关闭")) { dismiss() }
                if !model.missingTables.isEmpty {
                    Text((AppLanguage.english ? "Also select new tables: \(model.missingTables.joined(separator: "、"))" : "还需选择新增表：\(model.missingTables.joined(separator: "、"))"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.showingDDL {
                    Button(ui("返回差异")) { model.showingDDL = false; model.status = "" }
                    Button(ui("复制 SQL")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.script, forType: .string)
                        model.status = ui("已复制 SQL")
                    }
                    Button(ui("导出 SQL…")) { export() }.buttonStyle(WorkbenchButtonStyle(primary: true))
                } else if !model.changes.isEmpty {
                    Text((AppLanguage.english ? "\(model.changes.count) differences · \(model.selection.count) selected" : "\(model.changes.count) 项差异 · 已选 \(model.selection.count) 项"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(ui("预览所选 DDL")) { model.showingDDL = true }.buttonStyle(WorkbenchButtonStyle(primary: true))
                        .disabled(model.selection.isEmpty || !model.missingTables.isEmpty)
                }
            }
        }.padding(18).frame(width: 865, height: 585)
    }

    private func endpoint(_ caption: String, _ value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(caption, systemImage: icon).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).lineLimit(2).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func detail(_ name: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value ?? ui("不存在")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "structure-changes.sql"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.script.write(to: url, atomically: true, encoding: .utf8)
            model.status = (AppLanguage.english ? "Exported \(url.lastPathComponent)" : "已导出 \(url.lastPathComponent)")
        } catch { model.status = error.localizedDescription }
    }
}
