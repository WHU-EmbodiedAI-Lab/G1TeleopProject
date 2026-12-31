import SwiftUI

struct N17Panel: View {
    @EnvironmentObject var app: Console
    @ObservedObject var manual: ManualController
    @State private var manualPoseConfirmation: UInt64?
    @Environment(\.scenePhase) private var scenePhase
    private var state: Snapshot? { app.snapshot }
    private var hardware: ManualStatus? { manual.connected ? manual.status : nil }
    private var upperSession: Bool {
        hardware?.controlsUpper == true && !manual.externalOwner && state?.mode == .manual
    }
    private var useGait: Bool {
        if app.manualVlaBusy { return true }
        guard let s = state, !s.simulation, !app.vlaBusy else { return false }
        if s.mode == .manual || hardware?.inSession == true { return true }
        guard s.runtimeReady == false, !s.locked, s.activationPending != true else { return false }
        if let h = hardware, h.hardwareKnown { return !h.lowLevel }
        return s.canActivateArms != true
    }

    var body: some View {
        VStack(spacing: 12) {
            controlCard
            if let h = hardware, h.controlsGait, !manual.externalOwner, state?.mode == .manual {
                ManualMovementPanel(manual: manual, enabled: h.gaitReady &&
                                    h.modelPositioning != true && manualPoseConfirmation == nil,
                                    compact: true)
                    .id(h.epoch)
            }
        }
    }

    private var controlCard: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Header("VLA 控制", "brain.head.profile")
                    Spacer()
                    VlaPhaseDot(active: useGait ? hardware?.vlaActive == true : state?.apiOnline == true,
                                control: useGait ? hardware : nil)
                }
                if app.preview {
                    Text("离线演示不支持 N1.7 控制。").font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        VlaTaskPicker()
                            .disabled(hardware?.modelPositioning == true || manualPoseConfirmation != nil)
                        Button { app.page = .vlaTasks } label: {
                            Label("配置任务", systemImage: "slider.horizontal.3")
                        }
                        .disabled(upperSession || app.vlaBusy)
                        .help(upperSession ? "退出上肢接管后可编辑任务" : "查看任务和两端模型目录")
                    }
                    if let task = app.taskCatalog.selected {
                        Label(task.target.title + (task.side == .left ? " · 左手" : " · 右手"),
                              systemImage: task.target == .local ? "laptopcomputer" : "cpu")
                            .font(.callout).foregroundStyle(.secondary).help(task.modelPath)
                    }
                    if app.monitoring { memoryRow() }
                    if app.monitoring, app.vlaTarget == .local {
                        HStack {
                            Label(app.frontCalibration.map { "前向校正 · " + $0.title } ?? "前向相机标定",
                                  systemImage: "camera.aperture")
                            Spacer()
                            Button("标定设置…") { app.page = .calibration }.buttonStyle(.link)
                                .disabled(vlaBusy)
                        }
                        .font(.callout)
                        .task { await app.configureCalibration() }
                    }
                    if let failure = hardware?.trackingFailure {
                        Label(failure, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if useGait {
                        gaitHandover
                    } else {
                        lowLevelControls
                    }
                    if let task = app.taskCatalog.selected {
                        let custom = !task.trimmedInstruction.isEmpty
                        VStack(alignment: .leading, spacing: 4) {
                            if custom || app.vlaPrompt != nil {
                                Text(custom ? "模型指令" : "模型默认指令").font(.caption).foregroundStyle(.secondary)
                                Text(app.vlaPrompt ?? task.trimmedInstruction).font(.callout).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("使用模型默认指令").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if useGait {
                        if upperSession || app.manualVlaBusy {
                            ManualVlaPanel(manual: manual, poseConfirmation: $manualPoseConfirmation,
                                           dragging: false, compact: true)
                        }
                    } else {
                        VlaSessionButtons()
                        Text(phaseHelp)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        VlaDiagnostics()
                    }
                }
            }
        }
        .onChange(of: hardware?.epoch) { _, _ in manualPoseConfirmation = nil }
        .onChange(of: scenePhase) { _, phase in if phase != .active { manualPoseConfirmation = nil } }
        .onDisappear { app.cancelPoseConfirmation(); manualPoseConfirmation = nil }
    }

    @ViewBuilder private var gaitHandover: some View {
        let h = hardware
        let epoch = h?.epoch
        HStack {
            StatusDot(h?.hardware ?? "等待步态反馈", h?.mobileReady == true ? .green : .secondary)
            Spacer()
            Button("手动控制") { app.page = .manual }
                .buttonStyle(.link)
                .disabled(h?.modelPositioning == true || manualPoseConfirmation != nil)
        }
        if upperSession, let h {
            HStack {
                StatusDot(upperStatus(h), h.ready && !h.lowLevel ? .green : .orange)
                Spacer()
                Button(h.modelPositioning == true ? "停止摆位" : "退出接管") {
                    if h.modelPositioning == true { manual.holdPose() }
                    else { app.requestManualExit() }
                }
                .disabled(app.vlaBusy || manual.busy || h.switching || manualPoseConfirmation != nil ||
                          (h.modelPositioning != true && manual.exitRequest == nil))
                .help(h.modelPositioning == true ? "停止摆位并保持当前接管" : "交还上肢控制权，手臂可能下落")
            }
            if h.modelPositioning == true || h.poseInterrupted {
                Text(h.detail).font(.callout).foregroundStyle(.orange)
            }
        } else if h?.mode == "sport" {
            Text("全身运动控制由原厂步态接管。请先切换到可控制上肢的模式，再启动 VLA。")
                .font(.callout).foregroundStyle(.secondary)
        } else if !app.manualVlaBusy {
            let issue = manual.dashboardMobileIssue
            if h?.mode == "off" && h?.fsm == 501 && !manual.externalOwner {
                Button {
                    if let epoch { manual.claimDashboardMobile(epoch: epoch) }
                } label: {
                    Label(manual.busy ? "正在接管…" : "接管上肢 · 保持原厂步态", systemImage: "figure.stand")
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .disabled(issue != nil)
            }
            Text(issue ?? "按当前位置接管双臂，腰部三轴持位。下肢继续自主平衡，移动和 VLA 需另行操作。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !manual.message.isEmpty {
            Text(manual.message).font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func upperStatus(_ h: ManualStatus) -> String {
        if h.visionFollowing == true { return "Vision Pro 正在遥操" }
        if h.smoothing { return "正在平滑对齐关节" }
        if !h.ready { return "正在接管上肢" }
        if h.mode == "full" { return "全身控制 · 无步态平衡" }
        if h.mode == "upper" { return "仅上肢" }
        return h.waistHold == true ? "移动 + 上肢 · 腰部持位" : "等待腰部持位"
    }

    @ViewBuilder private var lowLevelControls: some View {
        if let s = state, s.mode != .manual, s.runtimeReady == false, !s.locked {
            Button { app.activateArms() } label: {
                Label(app.armActivationPending ? "正在启用双臂…" : "启用双臂控制器",
                      systemImage: "power")
                    .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.bordered)
            .disabled(!app.canActivateLowLevelArms)
            Text("低层控制模式下，启用后双臂保持当前位置。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let s = state, s.mode != .manual, s.runtimeReady == true, !s.locked {
            poseControls(s)
        }
        if let issue = app.poseIssue {
            Text(issue).font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if let notice = state?.lowLevelPoseNotice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // Keep the emergency controls accessible throughout confirmation.
    @ViewBuilder private func poseControls(_ snapshot: Snapshot) -> some View {
        HStack(spacing: 8) {
            Button { app.requestPose(.model) } label: {
                Label("摆回模型起始姿态", systemImage: "hand.raised.fingers.spread")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .help("双手对称伸到身前，掌心相对，手指张开。")
            Button { app.requestPose(.sides) } label: {
                Label("垂臂至两侧", systemImage: "figure.stand")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .help("断电准备。移动双臂，保持手指姿态，不会切断电源。")
        }
        .buttonStyle(.bordered)
        .disabled(!app.canRequestPose || app.poseConfirmation != nil)

        if let preset = app.poseConfirmation {
            VStack(alignment: .leading, spacing: 8) {
                Label(preset == .model ? "复位双臂并张开双手" : "断电准备 · 垂臂至身体两侧",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout.bold()).foregroundStyle(.orange)
                Text(preset == .model
                     ? "双手将张开并对称伸到身前，掌心相对。请先放妥物品，确认机器人已支撑，双臂路径内无人且无障碍物。"
                     : "仅移动双臂，不发送手指指令，也不会断电。请放妥物品，确认机器人与双臂已独立支撑且路径畅通。")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("取消") { app.cancelPoseConfirmation() }
                    Spacer()
                    Button(preset == .model ? "确认张开双手并摆位" : "确认垂臂至两侧") {
                        app.confirmPose(preset)
                    }
                    .disabled(!app.canRequestPose)
                }.buttonStyle(.bordered)
            }
            .padding(10)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        } else if let completion = snapshot.completedPose, !app.poseMoving, app.poseIssue == nil {
            Text(completion).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var vlaBusy: Bool { app.vlaBusy }

    private var phaseHelp: String {
        switch app.vlaPhase {
        case .idle:
            if !app.monitoring {
                "可先选择任务。连接机器人并确认持位后才能启动。"
            } else {
                app.launchIssue ?? "启动只加载并预热模型，点击「发指令」后才会执行任务。"
            }
        case .checking: "正在检查机载状态和控制权。"
        case .loading: "正在加载所选模型，预热完成后才能发指令。"
        case .ready: app.launchIssue ?? "请核对任务和现场环境。发指令后，机器人将开始执行所选任务。"
        case .sending: "正在重新检查双臂持位和控制权。"
        case .executing: state?.apiOnline == true ? "机载端正在接收模型目标。" : "指令已发出，等待机载反馈。"
        case .stopping: "等待模型退出。"
        }
    }

    private func memoryRow() -> some View {
        HStack(spacing: 10) {
            memoryBar("PC2", used: app.pc2Memory.map { $0.total - $0.avail }, total: app.pc2Memory?.total)
            memoryBar("Mac", used: app.macMemory?.used, total: app.macMemory?.total)
        }
    }

    private func memoryBar(_ label: String, used: Int64?, total: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(memoryText(used, total)).font(.caption2).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    if let used, let total, total > 0 {
                        let ratio = min(1, max(0, Double(used) / Double(total)))
                        Capsule().fill(ratio >= 0.85 ? Color.orange : Color.green)
                            .frame(width: proxy.size.width * ratio)
                    }
                }
            }
            .frame(height: 5)
        }
        .frame(maxWidth: .infinity)
        .help("\(label) 已用内存 / 总内存")
    }

    private func memoryText(_ used: Int64?, _ total: Int64?) -> String {
        guard let used, let total, total > 0 else { return "—" }
        return String(format: "%.1f / %.1f GiB", Double(used) / 1024, Double(total) / 1024)
    }
}

private struct VlaTaskPicker: View {
    @EnvironmentObject private var app: Console

    var body: some View {
        if app.taskCatalog.tasks.isEmpty {
            Text("暂无任务").foregroundStyle(.secondary)
            Spacer()
        } else {
            Picker("任务", selection: Binding(get: { app.taskCatalog.selected?.id },
                                             set: { app.selectTask($0) })) {
                if app.taskCatalog.selected == nil { Text("请选择任务").tag(nil as UUID?) }
                ForEach(app.taskCatalog.tasks) { Text($0.name).tag(Optional($0.id)) }
            }
            .pickerStyle(.menu).disabled(app.vlaBusy)
        }
    }
}

private struct VlaPhaseDot: View {
    @EnvironmentObject private var app: Console
    let active: Bool
    let control: ManualStatus?

    var body: some View {
        if control?.hasFingerFault == true {
            StatusDot(control?.fingerFaultPausedVla == true ? "已暂停" : "暂不可用", .orange)
        } else {
            switch app.vlaPhase {
            case .idle: StatusDot("未启动", .secondary)
            case .checking: StatusDot("复核状态", .orange)
            case .loading: StatusDot("模型预热中", .orange)
            case .ready: app.canSendN17 ? StatusDot("等待指令", .green) : StatusDot("等待持位", .orange)
            case .sending: StatusDot("发送前复核", .orange)
            case .executing: StatusDot(active ? "执行中" : "已发指令", .green)
            case .stopping: StatusDot("正在停止", .orange)
            }
        }
    }
}

private struct VlaSessionButtons: View {
    @EnvironmentObject private var app: Console
    var manualSession = false
    var allowed = true

    var body: some View {
        HStack(spacing: 8) {
            if app.vlaBusy {
                Button { app.stopN17() } label: {
                    Label(app.vlaPhase == .stopping ? "停止中…" : manualSession ? "停止 VLA" : "停止",
                          systemImage: "stop.fill")
                        .frame(maxWidth: .infinity, minHeight: manualSession ? 22 : 34)
                }
                .disabled(app.vlaPhase == .stopping)
                .help(manualSession ? "停止上肢 VLA 并持位，保留手动接管。" : "停止当前 VLA")
            } else {
                Button { app.startN17() } label: {
                    Label("启动", systemImage: "power")
                        .frame(maxWidth: .infinity, minHeight: manualSession ? 22 : 34)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!allowed || app.launchIssue != nil)
                .help("仅加载并预热所选模型，等待发指令")
            }
            Button { app.sendN17() } label: {
                Label("发指令", systemImage: "paperplane.fill")
                    .frame(maxWidth: .infinity, minHeight: manualSession ? 22 : 34)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!allowed || !app.canSendN17)
            .help(app.taskCatalog.selected.map { "执行「\($0.name)」" } ?? "请先选择任务")
        }
    }
}

private struct VlaDiagnostics: View {
    @EnvironmentObject private var app: Console

    var body: some View {
        if let timing = app.vlaTiming {
            Text(timing).font(.callout).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .help("整轮包含取图、校正、推理和回传。观测延迟从机载采样开始计算。")
        }
        if let issue = app.vlaIssue {
            Text(issue).font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A manual session owns the lease and controls the lower body, independent
/// of any upper-body VLA grant. Never use the ordinary API pose buttons here.
@MainActor struct ManualVlaPanel: View {
    @EnvironmentObject private var app: Console
    @ObservedObject var manual: ManualController
    @Binding var poseConfirmation: UInt64?
    let dragging: Bool
    var compact = false

    private var state: ManualStatus? { manual.connected ? manual.status : nil }
    private var task: VlaTask? { app.taskCatalog.selected }
    private var positioning: Bool { state?.modelPositioning == true }
    private var supportsPose: Bool {
        state?.controlsUpper == true && app.uses12000Pose
    }
    private var canPose: Bool {
        supportsPose && !dragging && !app.vlaBusy && !positioning && !manual.externalOwner &&
            manual.canRequestModelPose
    }
    private var allowed: Bool {
        guard let state, state.manualVlaIssue == nil,
              !manual.busy, !manual.externalOwner, !dragging else { return false }
        return !positioning && poseConfirmation == nil
    }

    var body: some View {
        Group {
            if compact {
                if supportsPose && !manual.externalOwner { modelPose }
                VlaSessionButtons(manualSession: true, allowed: allowed)
                details
            } else {
                Panel {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 12) {
                            Header("上肢 VLA", "brain.head.profile")
                            if let task {
                                Label(task.target.title, systemImage: task.target == .local ? "laptopcomputer" : "cpu")
                                    .font(.callout).foregroundStyle(.secondary).help(task.modelPath)
                            }
                            Spacer()
                            if manual.externalOwner {
                                StatusDot(state?.vlaActive == true ? "外部 VLA 执行中" : "外部会话", .orange)
                            } else {
                                VlaPhaseDot(active: state?.vlaActive == true, control: state)
                            }
                        }
                        HStack(spacing: 12) {
                            VlaTaskPicker()
                                .disabled(manual.externalOwner || positioning || poseConfirmation != nil)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            VlaSessionButtons(manualSession: true, allowed: allowed).frame(width: 226)
                        }
                        if let task, !manual.externalOwner {
                            let prompt = app.vlaPrompt ?? task.trimmedInstruction
                            Text(prompt.isEmpty ? "使用模型默认指令" : prompt)
                                .font(.callout).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if supportsPose && !manual.externalOwner { modelPose }
                        details
                    }
                }
            }
        }
        .onChange(of: task?.id) { _, _ in poseConfirmation = nil }
        .onChange(of: state?.hasFingerFault) { _, fault in if fault == true { poseConfirmation = nil } }
        .onChange(of: manual.externalOwner) { _, _ in poseConfirmation = nil }
        .onChange(of: app.vlaBusy) { _, busy in if busy { poseConfirmation = nil } }
        .task(id: !compact && app.monitoring && app.vlaTarget == .local) {
            if !compact && app.monitoring && app.vlaTarget == .local { await app.configureCalibration() }
        }
    }

    @ViewBuilder private var details: some View {
        if supportsPose, let notice = state?.poseNotice(compareStart: app.compareManualStartPose) {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if poseConfirmation == nil && !positioning {
            Text(guidance).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !manual.externalOwner && state?.hasFingerFault != true { VlaDiagnostics() }
    }

    private var guidance: String {
        guard let state, state.controlsUpper else { return "请先接管上肢。" }
        if state.visionFollowing == true { return "请先在 Vision Pro 暂停跟随，再启动 VLA。" }
        if manual.externalOwner { return "外部会话正在控制机器人，当前面板只读。" }
        if state.hasFingerFault { return "故障期间无法启动 VLA 或摆位。其他可用关节仍可手动调节，旧指令不会自动恢复。" }
        if state.vlaSupported != true { return "当前机载服务不支持上肢 VLA，请更新 PC2。" }
        switch app.vlaPhase {
        case .idle: return app.launchIssue ?? "启动只加载模型。发指令后，VLA 将控制上肢。"
        case .checking, .loading: return "正在准备模型，尚未向上肢发送动作。"
        case .ready: return app.launchIssue ?? "请核对指令和现场，确认双臂活动范围安全后再发指令。"
        case .sending: return "正在复核上肢控制权和关节反馈。"
        case .executing:
            if !state.controlsGait {
                return state.vlaActive == true ? "VLA 正在控制双臂和双手。" : "等待模型动作。"
            }
            return state.vlaActive == true
                ? "VLA 正在控制上肢。你仍可用 WASD 移动、Q 和 E 转向，或执行定距移动。"
                : "等待模型动作。移动和转向仍由你控制。"
        case .stopping: return "正在停止上肢 VLA。"
        }
    }

    @ViewBuilder private var modelPose: some View {
        if let epoch = poseConfirmation {
            VStack(alignment: .leading, spacing: 8) {
                Label("摆位会复位双手并移动双臂。请确认双手空载、防倒保护到位且运动路径已清空。",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("取消") { poseConfirmation = nil }
                    Spacer()
                    Button("确认摆位") {
                        guard canPose, epoch == state?.epoch else { return }
                        poseConfirmation = nil
                        manual.requestModelPose(epoch: epoch)
                    }.disabled(!canPose || epoch != state?.epoch)
                }
            }.font(.callout).padding(10)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        } else if !app.vlaBusy {
            HStack(spacing: 10) {
                Button {
                    guard canPose else { return }
                    poseConfirmation = state?.epoch
                } label: {
                    Label(positioning ? "正在摆位…" : "摆回 12000 起始姿态", systemImage: "hand.raised")
                }.disabled(!canPose)
                if state?.readyFor12000 == true {
                    StatusDot("已到起始姿态", .green)
                }
            }
        }
    }
}
