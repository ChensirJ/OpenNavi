import SwiftUI

final class DataReviewState: ObservableObject, Identifiable {
    var id: UUID { plan.id }
    let plan: SyncPlan
    let source: String
    let target: String
    @Published var selected: Set<Int> = []
    @Published var details: Int?
    @Published var filter: SyncDifference.Kind?
    @Published var confirming = false
    @Published var saving = false
    @Published var finished = false
    @Published var status = ""

    init(plan: SyncPlan, source: String, target: String) {
        self.plan = plan
        self.source = source
        self.target = target
        details = plan.differences.first?.id
    }

    var filtered: [SyncDifference] { plan.differences.filter { filter == nil || $0.kind == filter } }

    func summary(selectedOnly: Bool) -> String {
        let rows = selectedOnly ? plan.differences.filter { selected.contains($0.id) } : plan.differences
        return SyncDifference.Kind.allCases.map { kind in
            "\(ui(kind.rawValue)) \(rows.filter { $0.kind == kind }.count)"
        }.joined(separator: " · ")
    }
}

struct DataReviewView: View {
    @ObservedObject var model: DataReviewState
    @Environment(\.dismiss) private var dismiss
    let save: @MainActor (Set<Int>) async throws -> Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("数据比较")).font(.title2)
            HStack(spacing: 14) {
                endpoint((AppLanguage.english ? "Source · \(model.plan.sourceCount) rows" : "源 · \(model.plan.sourceCount) 行"), model.source)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                endpoint((AppLanguage.english ? "Target · \(model.plan.targetCount) rows" : "目标 · \(model.plan.targetCount) 行"), model.target)
            }
            if model.plan.differences.isEmpty {
                ContentUnavailableView(ui("没有数据差异"), systemImage: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Picker(ui("差异"), selection: $model.filter) {
                        Text(ui("全部")).tag(nil as SyncDifference.Kind?)
                        ForEach(SyncDifference.Kind.allCases, id: \.self) { kind in Text(ui(kind.rawValue)).tag(Optional(kind)) }
                    }.pickerStyle(.segmented).frame(maxWidth: 315)
                    Spacer()
                    Button(ui("选择此筛选结果")) { model.selected.formUnion(model.filtered.map(\.id)) }
                        .disabled(model.finished || model.saving || model.filtered.isEmpty)
                    Button(ui("清空选择")) { model.selected.removeAll() }
                        .disabled(model.finished || model.saving || model.selected.isEmpty)
                    Text(model.summary(selectedOnly: false)).foregroundStyle(.secondary).font(.caption)
                }
                HSplitView {
                    differenceList.frame(minWidth: 240, idealWidth: 295)
                    if let id = model.details, model.plan.differences.indices.contains(id) {
                        differenceDetails(model.plan.differences[id]).frame(minWidth: 390)
                    } else {
                        ContentUnavailableView(ui("选择一行查看变更"), systemImage: "line.3.horizontal.decrease").frame(minWidth: 390)
                    }
                }
            }
            if !model.status.isEmpty { Text(model.status).font(.callout).textSelection(.enabled) }
            HStack {
                Button(ui("关闭")) { dismiss() }.disabled(model.saving)
                Spacer()
                if model.saving { ProgressView().controlSize(.small) }
                if !model.plan.differences.isEmpty {
                    Text((AppLanguage.english ? "\(model.selected.count) rows selected" : "已选 \(model.selected.count) 行")).font(.caption).foregroundStyle(.secondary)
                    Button(ui("同步所选行…")) { model.confirming = true }.buttonStyle(.borderedProminent)
                        .disabled(model.selected.isEmpty || model.saving || model.finished)
                }
            }
        }.padding(18).frame(width: 880, height: 600)
            .interactiveDismissDisabled(model.saving)
            .onChange(of: model.filter) { _, _ in model.details = model.filtered.first?.id }
            .confirmationDialog(ui("将所选差异写入目标？"), isPresented: $model.confirming, titleVisibility: .visible) {
                Button(ui("提交到目标"), role: .destructive) { commit() }
                Button(ui("取消"), role: .cancel) {}
            } message: {
                let sequenceNote = model.plan.engine == .postgres ? ui("\n显式插入 ID 不会调整目标序列。") : ""
                Text((AppLanguage.english ? "\(model.summary(selectedOnly: true))\n\(model.target)\nConflicts and write errors roll back the entire batch.\(sequenceNote)" : "\(model.summary(selectedOnly: true))\n\(model.target)\n发现冲突或写入错误时整批回滚。\(sequenceNote)"))
            }
    }

    private var differenceList: some View {
        List(selection: $model.details) {
            ForEach(model.filtered) { difference in
                HStack {
                    Toggle("", isOn: Binding(get: { model.selected.contains(difference.id) }, set: { enabled in
                        if enabled { model.selected.insert(difference.id) } else { model.selected.remove(difference.id) }
                        model.details = difference.id
                    })).toggleStyle(.checkbox).labelsHidden().disabled(model.saving || model.finished)
                        .accessibilityLabel((AppLanguage.english ? "Select row: \(ui(difference.kind.rawValue))" : "选择\(ui(difference.kind.rawValue))此行"))
                    Text(ui(difference.kind.rawValue)).foregroundStyle(difference.kind == .delete ? .red : Color.accentColor)
                        .font(.caption.bold())
                    Text(difference.key.map(\.display).joined(separator: " · ")).lineLimit(1)
                }.tag(difference.id)
            }
        }
    }

    private func differenceDetails(_ difference: SyncDifference) -> some View {
        ScrollView {
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text(ui("字段"))
                    Text(ui("目标原值"))
                    Text(ui("源值"))
                }.font(.caption).foregroundStyle(.secondary)
                Divider()
                ForEach(model.plan.columns.indices, id: \.self) { index in
                    let column = model.plan.columns[index]
                    let old = difference.target?[index]
                    let new = difference.source?[index]
                    GridRow {
                        Label(column.name, systemImage: column.keyPosition == nil ? "textformat" : "key")
                        Text(old?.display ?? "—")
                        Text(new?.display ?? "—").foregroundStyle(old == new ? Color.primary : Color.accentColor)
                    }.font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    private func endpoint(_ label: String, _ location: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(location).font(.headline).lineLimit(2).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func commit() {
        model.saving = true
        let selected = model.selected
        Task { @MainActor in
            defer { model.saving = false; model.finished = true }
            do {
                let count = try await save(selected)
                model.status = AppLanguage.english ? "Committed \(count) rows. This preview is closed." : "已提交 \(count) 行。此预览已结束。"
            }
            catch { model.status = (AppLanguage.english ? "Sync incomplete: \(error.localizedDescription) Close and compare again." : "同步未完成：\(error.localizedDescription) 请关闭窗口并重新比较。") }
        }
    }
}
