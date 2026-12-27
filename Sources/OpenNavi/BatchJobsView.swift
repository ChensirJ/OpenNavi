import AppKit
import SwiftUI
import UniformTypeIdentifiers

private final class BatchJobsState: ObservableObject {
    enum Panel: String, CaseIterable { case jobs = "作业配置", schedules = "定时计划", history = "运行历史" }
    @Published var inventory = BatchInventory()
    @Published var draft: BatchJob?
    @Published var step: UUID?
    @Published var selectedRun: UUID?
    @Published var panel: Panel = .jobs
    @Published var schedule: BatchSchedule?
    @Published var agentLoaded = false
    @Published var busy = false
    @Published var message = ""
    @Published var confirmRemove = false
    @Published var confirmRun = false
    @Published var confirmDiscard = false

    var dirty: Bool {
        guard let draft else { return false }
        return inventory.jobs.first(where: { $0.id == draft.id }) != draft
    }

    func load() {
        do { inventory = try BatchStore.shared.inventory() }
        catch { message = error.localizedDescription }
    }

    func select(_ job: BatchJob?) {
        draft = job
        step = job?.steps.first?.id
        message = ""
    }

    func save() {
        guard let draft else { return }
        do {
            try BatchStore.shared.save(draft)
            load()
            if !dirty { message = (AppLanguage.english ? "Saved “\(draft.name)”." : "已保存「\(draft.name)」。") }
        } catch { message = error.localizedDescription }
    }

    func remove() {
        guard let draft else { return }
        do {
            try BatchStore.shared.remove(draft.id)
            select(nil)
            load()
            if schedule?.jobID == draft.id { schedule = nil }
            if draft.destination.engine == .postgres { try SchedulerKeychain().remove(for: draft) }
        } catch { message = error.localizedDescription }
    }

    func revert() {
        select(inventory.jobs.first { $0.id == draft?.id })
    }

    func selectSchedule(_ id: UUID?) {
        guard let id else { schedule = nil; return }
        schedule = inventory.schedules.first { $0.jobID == id } ?? BatchSchedule(jobID: id, firstFire: Date().addingTimeInterval(60))
    }

    func refreshAgent() { agentLoaded = (try? BatchLaunchAgent.current().isLoaded()) == true }
}

struct BatchJobsView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = BatchJobsState()
    let destination: BatchDestination?
    let authorize: @MainActor (BatchJob) async throws -> Void
    let run: @MainActor (UUID) async throws -> BatchRun

    var body: some View { panelContent.workbenchTheme() }

    @ViewBuilder private var panelContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ui("批作业")).font(.title2)
                    Text(destination?.title ?? ui("未连接数据库 · 可以查看作业与历史"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                }
                Spacer()
                WorkbenchSegments(ui("视图"), selection: $model.panel, items: BatchJobsState.Panel.allCases) { ui($0.rawValue) }
                    .frame(width: 325)
            }
            switch model.panel {
            case .jobs: configuration
            case .schedules: scheduling
            case .history: history
            }
            HStack {
                Button(ui("关闭")) {
                    if model.dirty { model.confirmDiscard = true } else { dismiss() }
                }.disabled(model.busy)
                Text(model.message).font(.callout).textSelection(.enabled).lineLimit(2)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if model.panel == .jobs, let draft = model.draft {
                    Button(ui("放弃修改")) { model.revert() }.disabled(!model.dirty || model.busy)
                    Button(ui("保存")) { model.save() }.disabled(!model.dirty || model.busy)
                    Button(ui("运行已保存作业…"), systemImage: "play.fill") { model.confirmRun = true }
                        .buttonStyle(WorkbenchButtonStyle(primary: true))
                        .disabled(model.busy || model.dirty || !canRun(draft))
                }
            }
        }.padding(18).frame(width: 925, height: 640)
            .interactiveDismissDisabled(model.busy || model.dirty)
            .onAppear { model.load(); model.refreshAgent() }
            .confirmationDialog(ui("移除此作业配置？"), isPresented: $model.confirmRemove, titleVisibility: .visible) {
                Button(ui("移除配置"), role: .destructive) { model.remove() }
                Button(ui("取消"), role: .cancel) {}
            } message: { Text(ui("已有运行历史仍会保留。")) }
            .confirmationDialog(ui("关闭并放弃未保存的修改？"), isPresented: $model.confirmDiscard, titleVisibility: .visible) {
                Button(ui("放弃并关闭"), role: .destructive) { dismiss() }
                Button(ui("继续编辑"), role: .cancel) {}
            }
            .confirmationDialog(ui("运行批作业？"), isPresented: $model.confirmRun, titleVisibility: .visible) {
                Button(ui("运行"), role: .destructive) { execute() }
                Button(ui("取消"), role: .cancel) {}
            } message: {
                Text((AppLanguage.english ? "\(model.draft?.name ?? "") · \(model.draft?.steps.count ?? 0) steps\nRuns in order on the linked connection. Later failures do not undo completed steps." : "\(model.draft?.name ?? "") · \(model.draft?.steps.count ?? 0) 步\n将在绑定的连接上依次运行。已完成步骤不会因后续失败而撤销。"))
            }
    }

    private var configuration: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Button(ui("新建作业"), systemImage: "plus") {
                    if let destination { model.select(BatchJob(name: ui("新批作业"), destination: destination)) }
                }.disabled(destination == nil || model.dirty || model.busy)
                List(selection: Binding(get: { model.draft?.id }, set: { id in
                    if !model.dirty, !model.busy { model.select(model.inventory.jobs.first { $0.id == id }) }
                })) {
                    ForEach(model.inventory.jobs) { job in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.name).lineLimit(1)
                            Text(job.destination.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }.tag(job.id)
                    }
                }
                Button(ui("移除所选配置…"), role: .destructive) { model.confirmRemove = true }
                    .disabled(model.draft == nil || model.dirty || model.busy)
            }.frame(minWidth: 205, idealWidth: 225)
            if let draft = Binding($model.draft) {
                BatchJobEditor(job: draft, selectedStep: $model.step).disabled(model.busy)
                    .frame(minWidth: 500)
            } else {
                ContentUnavailableView(ui("选择或新建作业"), systemImage: "list.bullet.rectangle",
                                       description: Text(ui("使用当前连接创建一组有序的 SQL 与 CSV 步骤。")))
                    .frame(minWidth: 500)
            }
        }
    }

    private var history: some View {
        HSplitView {
            VStack(alignment: .leading) {
                Button(ui("刷新历史"), systemImage: "arrow.clockwise") { model.load() }
                List(model.inventory.runs, selection: $model.selectedRun) { run in
                    VStack(alignment: .leading, spacing: 4) {
                            Text(run.jobName).lineLimit(1)
                            Text("\(run.scheduled == nil ? ui("手动") : ui("定时")) · \(run.status.title) · \(run.started.formatted(AppLanguage.dateTime))")
                            .font(.caption).foregroundStyle(.secondary)
                    }.tag(run.id)
                }
            }.frame(minWidth: 240, idealWidth: 270)
            if let run = model.inventory.runs.first(where: { $0.id == model.selectedRun }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(run.jobName).font(.headline)
                        Text(run.destination.title).foregroundStyle(.secondary)
                        if let occurrence = run.scheduled {
                            Text(occurrence.count == 1 ? (AppLanguage.english ? "Scheduled: \(occurrence.first.formatted(AppLanguage.dateTime))" : "计划时间：\(occurrence.first.formatted(AppLanguage.dateTime))") :
                                (AppLanguage.english ? "Scheduled: \(occurrence.first.formatted(AppLanguage.dateTime)) → \(occurrence.last.formatted(AppLanguage.dateTime)) (\(occurrence.count) runs)" : "计划时间：\(occurrence.first.formatted(AppLanguage.dateTime)) → \(occurrence.last.formatted(AppLanguage.dateTime))（\(occurrence.count) 次）"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("\(run.status.title) · \(run.message)")
                        Divider()
                        ForEach(Array(run.steps.enumerated()), id: \.element.id) { index, step in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(index + 1). \(step.title) · \(step.status.title)").fontWeight(.semibold)
                                if let started = step.started {
                                    Text(started.formatted(date: .omitted, time: .standard) + (step.ended.map { " → " + $0.formatted(date: .omitted, time: .standard) } ?? ""))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if !step.message.isEmpty { Text(step.message) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(14).textSelection(.enabled)
                }.frame(minWidth: 470)
            } else {
                ContentUnavailableView(ui("选择一条运行记录"), systemImage: "clock").frame(minWidth: 470)
            }
        }
    }

    private var scheduling: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(model.agentLoaded ? ui("后台调度已加载") : ui("后台调度未加载"),
                      systemImage: model.agentLoaded ? "checkmark.circle.fill" : "clock.badge.exclamationmark")
                    .foregroundStyle(model.agentLoaded ? Color.green : Color.secondary)
                Spacer()
                Button(ui("刷新"), systemImage: "arrow.clockwise") { model.load(); model.refreshAgent() }
                Button(ui("安装或修复后台…"), systemImage: "wrench.and.screwdriver") { installAgent() }.disabled(model.busy)
            }
            HSplitView {
                List(selection: Binding(get: { model.schedule?.jobID }, set: { if !model.busy { model.selectSchedule($0) } })) {
                    ForEach(model.inventory.jobs) { job in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.name)
                            if let rule = model.inventory.schedules.first(where: { $0.jobID == job.id }), rule.enabled {
                                Text(rule.nextFire.map { (AppLanguage.english ? "Next: \($0.formatted(AppLanguage.dateTime))" : "下次：\($0.formatted(AppLanguage.dateTime))") } ?? ui("单次计划已结束"))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else { Text(ui("未启用计划")).font(.caption).foregroundStyle(.secondary) }
                        }.tag(job.id)
                    }
                }.frame(minWidth: 235, idealWidth: 265)
                if let schedule = Binding($model.schedule), let job = model.inventory.jobs.first(where: { $0.id == schedule.wrappedValue.jobID }) {
                    scheduleForm(schedule, job: job).frame(minWidth: 470)
                } else {
                    ContentUnavailableView(ui("选择已保存的作业"), systemImage: "calendar.badge.clock",
                                           description: Text(ui("为作业设置单次或重复运行。")))
                        .frame(minWidth: 470)
                }
            }
        }
    }

    private func scheduleForm(_ schedule: Binding<BatchSchedule>, job: BatchJob) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(job.name).font(.headline)
            Text(job.destination.title).font(.caption).foregroundStyle(.secondary)
            Form {
                Toggle(ui("启用后台计划"), isOn: schedule.enabled)
                DatePicker(ui("首次触发"), selection: schedule.firstFire, displayedComponents: [.date, .hourAndMinute])
                WorkbenchChoice(ui("重复"), selection: schedule.repeatMinutes, display: { Text(ui([0:"一次",1:"每分钟",5:"每 5 分钟",15:"每 15 分钟",60:"每小时",1440:"每 24 小时",10080:"每 7 天"][schedule.repeatMinutes.wrappedValue] ?? "—")) }) {
                    Text(ui("一次")).tag(0)
                    Text(ui("每分钟")).tag(1)
                    Text(ui("每 5 分钟")).tag(5)
                    Text(ui("每 15 分钟")).tag(15)
                    Text(ui("每小时")).tag(60)
                    Text(ui("每 24 小时")).tag(1_440)
                    Text(ui("每 7 天")).tag(10_080)
                }
            }.disabled(model.busy)
            Text(ui("用户登录期间可在主窗口关闭时运行。超过 90 秒的历史触发会记录为错过，不会补跑。"))
                .font(.caption).foregroundStyle(.secondary)
            if job.destination.engine == .postgres {
                Divider()
                Text(ui("PostgreSQL 后台凭据")).font(.subheadline.bold())
                Text(ui("用当前连接的密码显式授权。钥匙串缺少密码、已锁定或拒绝访问时，运行历史会记录失败。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(ui("将当前密码授权给后台")) { authorizeJob(job) }.disabled(destination != job.destination || model.busy)
                    Button(ui("撤销后台密码"), role: .destructive) {
                        do { try SchedulerKeychain().remove(for: job); model.message = ui("已撤销钥匙串中的后台密码。") }
                        catch { model.message = error.localizedDescription }
                    }.disabled(model.busy)
                }
            }
            Spacer()
            HStack {
                Spacer()
                Button(ui("保存计划")) { saveSchedule(schedule.wrappedValue) }
                    .buttonStyle(WorkbenchButtonStyle(primary: true)).disabled(model.busy)
            }
        }.padding(14)
    }

    private func authorizeJob(_ job: BatchJob) {
        model.busy = true
        Task { @MainActor in
            defer { model.busy = false }
            do { try await authorize(job); model.message = ui("密码已保存到钥匙串，用于此作业的后台运行。") }
            catch { model.message = error.localizedDescription }
        }
    }

    private func saveSchedule(_ schedule: BatchSchedule) {
        do {
            try BatchStore.shared.saveSchedule(schedule)
            model.load()
            model.selectSchedule(schedule.jobID)
            if schedule.enabled { installAgent() }
            else { model.message = ui("计划已停用。正在执行的作业不受影响。") }
        } catch { model.message = error.localizedDescription }
    }

    private func installAgent() {
        model.busy = true
        Task { @MainActor in
            defer { model.busy = false; model.refreshAgent(); model.load() }
            do {
                try await Task.detached { try BatchLaunchAgent.current().install() }.value
                model.message = ui("后台调度已加载。")
            } catch { model.message = error.localizedDescription }
        }
    }

    private func canRun(_ job: BatchJob) -> Bool {
        job.destination == destination && !model.inventory.runs.contains { $0.jobID == job.id && $0.status == .running }
    }

    private func execute() {
        guard let job = model.draft, canRun(job), !model.dirty else { return }
        model.busy = true
        model.message = (AppLanguage.english ? "Running “\(job.name)”…" : "运行「\(job.name)」…")
        Task { @MainActor in
            defer { model.busy = false }
            do {
                let result = try await run(job.id)
                model.load()
                model.selectedRun = result.id
                model.panel = .history
                model.message = (AppLanguage.english ? "Job: \(result.status.title)" : "作业\(result.status.title)。")
            } catch {
                model.load()
                model.message = error.localizedDescription
            }
        }
    }
}

private struct BatchJobEditor: View {
    @Binding var job: BatchJob
    @Binding var selectedStep: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(ui("作业名称"), text: $job.name).textFieldStyle(.roundedBorder)
            Text((AppLanguage.english ? "Linked connection: \(job.destination.title)" : "绑定连接：\(job.destination.title)")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Toggle(ui("某一步失败后停止（取消则继续后续步骤）"), isOn: $job.stopOnError)
            Divider()
            HSplitView {
                VStack(alignment: .leading) {
                    List(selection: $selectedStep) {
                        ForEach(Array(job.steps.enumerated()), id: \.element.id) { offset, step in
                            Label("\(offset + 1). \(ui(step.kind.rawValue))", systemImage: step.kind == .sql ? "terminal" : step.kind == .importCSV ? "square.and.arrow.down" : "square.and.arrow.up")
                                .tag(step.id)
                        }
                    }
                    HStack(spacing: 8) {
                        Menu(ui("添加步骤"), systemImage: "plus") {
                            ForEach(BatchStep.Kind.allCases, id: \.self) { kind in
                                Button(ui(kind.rawValue)) {
                                    let step = BatchStep(kind: kind, schema: job.destination.engine == .sqlite ? "main" : "public")
                                    job.steps.append(step)
                                    selectedStep = step.id
                                }
                            }
                        }
                        Button(ui("上移"), systemImage: "chevron.up") { move(-1) }.labelStyle(.iconOnly).disabled(index.map { $0 == 0 } ?? true)
                        Button(ui("下移"), systemImage: "chevron.down") { move(1) }.labelStyle(.iconOnly).disabled(index.map { $0 == job.steps.count - 1 } ?? true)
                        Button(ui("删除步骤"), systemImage: "minus.circle") { remove() }.labelStyle(.iconOnly).disabled(index == nil)
                    }.padding(.bottom, 3)
                }.frame(minWidth: 185, idealWidth: 205)
                if let index {
                    BatchStepEditor(step: $job.steps[index], sqlite: job.destination.engine == .sqlite)
                        .id(job.steps[index].id).frame(minWidth: 315)
                } else {
                    ContentUnavailableView(ui("添加或选择步骤"), systemImage: "list.number").frame(minWidth: 315)
                }
            }
        }.padding(.leading, 12)
    }

    private var index: Int? { job.steps.firstIndex { $0.id == selectedStep } }

    private func move(_ distance: Int) {
        guard let index, job.steps.indices.contains(index + distance) else { return }
        job.steps.swapAt(index, index + distance)
    }

    private func remove() {
        guard let index else { return }
        job.steps.remove(at: index)
        selectedStep = job.steps.indices.contains(index) ? job.steps[index].id : job.steps.last?.id
    }
}

private struct BatchStepEditor: View {
    @Binding var step: BatchStep
    let sqlite: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ui(step.kind.rawValue)).font(.headline)
            if step.kind == .importCSV {
                TextField(ui("目标 Schema"), text: $step.schema).disabled(sqlite)
                TextField(ui("目标表（精确名称）"), text: $step.table)
                Text(ui("CSV 首行必须包含列名；单次导入失败会回滚。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(step.kind == .sql ? ui("SQL 语句") : ui("只读导出查询")).font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $step.sql).font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled().frame(minHeight: 120)
                    .padding(5).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
            if step.kind != .sql {
                HStack {
                    TextField(ui("CSV 文件绝对路径"), text: $step.file)
                    Button(ui("选择…")) { chooseFile() }
                }
            }
            if step.kind == .exportCSV { Toggle(ui("原子替换已有文件"), isOn: $step.replaceFile) }
            Spacer(minLength: 0)
        }.textFieldStyle(.roundedBorder).padding(12)
    }

    private func chooseFile() {
        if step.kind == .importCSV {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.commaSeparatedText]
            if panel.runModal() == .OK, let url = panel.url { step.file = url.path }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "export.csv"
            panel.allowedContentTypes = [.commaSeparatedText]
            if panel.runModal() == .OK, let url = panel.url { step.file = url.path }
        }
    }
}
