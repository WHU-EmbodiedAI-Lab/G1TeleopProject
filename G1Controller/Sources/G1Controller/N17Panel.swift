import SwiftUI

struct N17Panel: View {
    @EnvironmentObject var app: Console
    private var state: Snapshot? { app.snapshot }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Header("N1.7 模型", "brain.head.profile")
                    Spacer()
                    statusDot
                }
                if app.preview {
                    Text("离线演示不支持 N1.7 控制。").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("运行位置", selection: $app.vlaTarget) {
                        ForEach(VlaTarget.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(vlaBusy)
                    memoryRow()
                    if app.vlaTarget == .local {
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
                    Picker("任务", selection: $app.n17RequestedSide) {
                        ForEach(N17Side.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(vlaBusy)
                    if let s = state, s.runtimeReady == false, !s.locked {
                        Button { app.activateArms() } label: {
                            Label(app.armActivationPending ? "正在启用双臂…" : "启用双臂控制器",
                                  systemImage: "power")
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.bordered)
                        .disabled(app.armActivationPending || app.awaitingStop || vlaBusy || s.activationPending == true)
                        Text("服务重启或首次开机后需启用一次双臂控制器。启用后仅持位，不发送动作。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let s = state, s.runtimeReady == true, !s.locked {
                        poseControls(s)
                    }
                    if let issue = app.poseIssue {
                        Text(issue).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if vlaBusy {
                        Button { app.stopN17() } label: {
                            Label(app.vlaStarting ? "取消启动" : "停止 N1.7 执行循环", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button { app.startN17() } label: {
                            Label(app.vlaTarget == .robot ? "启动机器人 VLA" : "启动本机 VLA",
                                  systemImage: "play.fill")
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(app.launchIssue != nil)
                    }
                    Text(vlaBusy && state?.apiOnline == true ? "机载端正在接收模型目标。" :
                         app.launchIssue ?? (vlaBusy ? "等待模型提交目标。" : "双臂持位已确认，机载端允许 API 接管。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
        }
        .onDisappear { app.cancelPoseConfirmation() }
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
    private var statusDot: StatusDot {
        if app.vlaStarting { return StatusDot("正在复核状态", .orange) }
        if app.n17Running && app.n17Side == nil { return StatusDot("正在启动", .orange) }
        if app.n17Running && app.vlaTarget == .robot { return StatusDot("机器人执行中", .green) }
        if app.localVlaRunning && app.vlaTarget == .local { return StatusDot("本机执行中", .green) }
        if app.n17Running || app.localVlaRunning { return StatusDot("另一端执行中", .orange) }
        return StatusDot("未启动", .secondary)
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
