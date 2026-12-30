//
//  ContentView.swift
//  G1Teleop
//
//  连接页 = 网页版 8012 控制界面的原生替身。
//  唯一的「Virtual Reality」按钮就是进入沉浸空间的入口，
//  点下去等价于网页里点 Virtual Reality → 申请 WebXR 会话。
//

import SwiftUI

struct ContentView: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var opening = false
    @Environment(\.scenePhase) private var phase
    @State private var addressDraft = ""
    @State private var videoPortDraft = ""
    @State private var checking = false
    @State private var confirmDisplayReset = false

    var body: some View {
        @Bindable var model = model

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                if model.isImmersive {
                    card("空间布局") {
                        HStack { SpatialControls() }
                        Button("收起配置") { dismissWindow(id: TeleopModel.mainWindowID) }
                    }
                }

                connectionCard(model: $model)

                robotCard

                teleopCard(model: $model)

                card("相机窗口") {
                    CameraControls()
                    if !model.isImmersive { PanelFollowToggle() }
                    Text("默认使用系统窗口。捏住底部横条移动，注视窗口角落并拖动即可缩放。开启随头后切换到空间中的跟随视图。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if !model.isImmersive {
                    HStack(spacing: 12) {
                        Label("偏好自动保存在这台设备上，其他使用者也会沿用。", systemImage: "internaldrive")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("恢复显示默认值") { confirmDisplayReset = true }
                            .font(.callout).fixedSize()
                            .confirmationDialog("恢复显示默认值？", isPresented: $confirmDisplayReset, titleVisibility: .visible) {
                                Button("恢复显示默认值", role: .destructive) { model.restoreDisplayDefaults() }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text("将重置相机、图传帧率与画质、随头、窗口布局、背景和关键点。保留网络与动捕设置。")
                            }
                    }
                }

                statsCard

                #if !targetEnvironment(simulator)
                footer
                #endif
            }
            .padding(24)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 16) {
                EmergencyStopButton()
                StopFeedback()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(.regularMaterial)
        }
        .frame(minWidth: 560, idealWidth: 620, maxWidth: 700)
        .onAppear { model.mainWindowVisible = true }
        .onChange(of: model.isImmersive, initial: true) { _, immersed in
            // This window remains live after a system-initiated space dismissal.
            if !immersed { model.windows.closeAll(dismissWindow) }
        }
        .onChange(of: phase, initial: true) { _, newPhase in
            if newPhase == .active { model.bonjour.start() }
            else { model.bonjour.stop() }
        }
        .onDisappear {
            model.mainWindowVisible = false
            model.bonjour.stop()
        }
        #if targetEnvironment(simulator)
        .task(id: model.isImmersive) {
            guard model.windows.checkingCycles, !model.isImmersive else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, !model.isImmersive else { return }
            let windows = model.windows
            guard windows.instances.isEmpty, windows.openItems.isEmpty else {
                print("[VRCycle] FAIL residual windows", windows.cycle, windows.instances)
                return
            }
            print("[VRCycle] idle", windows.cycle, "no windows")
            guard windows.cycle < 3 else {
                print("[VRCycle] COMPLETE")
                return
            }
            windows.cycle += 1
            if windows.cycle == 1 {
                model.followingWindows = []
                model.cameras.visible = [.front]
            }
            await enterVR()
        }
        #endif
        .task {
            #if targetEnvironment(simulator)
            if model.windows.checkingCycles { return }
            if let phase = ProcessInfo.processInfo.environment["G1_SIM_PREF_CHECK"], !phase.isEmpty {
                if model.initialLaunchPending {
                    model.initialLaunchPending = false
                    model.runPreferenceCheck(phase)
                }
                return
            }
            #endif
            model.startRobotPolling()
            // VR 内重新打开配置页不能再次拉起 PC2、重连或重复进入空间。
            if model.initialLaunchPending {
                model.initialLaunchPending = false
                if model.autoConnectOnLaunch, !model.isConnected {
                    model.connect()
                }
                if model.autoImmersivePending {
                    model.autoImmersivePending = false
                    try? await Task.sleep(for: .seconds(2.5))
                    if !Task.isCancelled, !model.isImmersive, model.isConnected { await enterVR() }
                }
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("G1 遥操作").font(.system(size: 30, weight: .bold, design: .rounded))
                #if targetEnvironment(simulator)
                Text("本机仿真 · 仅连接 127.0.0.1 · 无手部动捕和实际录制")
                    .font(.callout)
                    .foregroundStyle(.mint)
                #else
                Text("visionOS 原生客户端 · 直连机器人 vuer 服务")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                #endif
            }
            Spacer()
            statusBadge
        }
    }

    private var statusBadge: some View {
        let (text, color): (String, Color) = {
            if model.emergencyStopped { return ("已急停", .red) }
            if model.stopping { return ("急停确认中", .orange) }
            if model.robotReturning { return ("回位中", .orange) }
            if model.robotFollowing { return ("跟随已启用", .green) }
            if model.isConnected { return ("动捕已连接", .blue) }
            if model.connectionText == "连接中…" { return ("连接中…", .orange) }
            return ("未连接", .gray)
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).font(.callout.weight(.medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.thinMaterial, in: .capsule)
    }

    // MARK: 机器人端（PC2 启动器 8099）

    private var robotCard: some View {
        card(model.independentVision ? "Vision Pro 独立遥操 · PC2" : "机载遥操 · PC2") {
            HStack(spacing: 8) {
                RobotBatteryIndicator(percent: model.robotBatteryPercent)
                Spacer()
                Text(model.robotAvailable ? "v" + (model.robotVersion ?? "—") : "离线")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Circle().fill(robotColor).frame(width: 9, height: 9)
                Text(model.handCheckNotice ?? model.phaseText)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let notice = model.apiTakeoverNotice {
                Text(notice).font(.callout).foregroundStyle(.orange)
            }
            if let hint = model.returnHint {
                Text(hint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let tracking = model.trackingNotice {
                Text(tracking).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = model.uplinkInterruption {
                Text(reason).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.handCheckNotice == nil && !model.robotMessage.isEmpty {
                Text(model.robotMessage)
                    .font(.caption)
                    .foregroundStyle(model.robotProc == "error" ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            if model.showPauseHome {
                ViewThatFits(in: .horizontal) {
                    HStack { PauseControls(); HomeControls() }.fixedSize()
                    HStack { PauseControls(); HomeControls() }.labelStyle(.titleOnly).fixedSize()
                    VStack(alignment: .leading) { PauseControls(); HomeControls() }
                }
            } else {
                PauseControls()
            }
            if model.showReturnPresets {
                PresetReturnControls().labelStyle(.titleOnly)
                Text("胸前摆位会张开双手。垂臂两侧不改变手指。请先确认路径无障碍。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(model.captureNotice ?? model.homeLabel)
                .font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            if model.showPauseHome {
                Text("跟随时停稳双臂，点「设为回位姿态」保存 G1 双臂与手腕的实测角度。使用「回位」时手指不动。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 10) {
                Button {
                    Task { await model.startRecording() }
                } label: {
                    Label("开始录制", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!model.canStartRecording)

                Button {
                    Task { await model.stopRecording() }
                } label: {
                    Label("停止录制", systemImage: "stop.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(!model.canStopRecording)
            }
            .controlSize(.regular)

            #if !targetEnvironment(simulator)
            if model.robotReady && !model.robotReturning {
                Text(model.robotFollowing
                     ? "原位暂停请求停在当前位置。蓝色「回位」会移动双臂，" + model.returnGuidance + "。"
                     : "请在沉浸空间点「准备双手」，再点「开始跟随」。若双臂已持位，准备好后也可直接点「回位」。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            #endif

            RuntimeRestartControl().font(.callout)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive").font(.caption)
                    Text("录制数据落盘位置").font(.caption.weight(.semibold))
                    Spacer()
                    Text("原始 \(model.rawEpisodes) 条 · LeRobot \(model.lerobotEpisodes) 条")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Text(model.datasetPathText)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
            }

        }
    }

    private var robotColor: Color {
        if !model.robotAvailable { return .gray }
        if model.robotProc == "error" || model.emergencyStopped { return .red }
        if model.robotRecording { return .red }
        if !model.controlAvailable || model.handCheckNotice != nil { return .orange }
        if model.robotProc == "running" { return .green }
        return model.robotAvailable ? .yellow : .gray
    }

    // MARK: 连接

    private var networkTitle: String {
        if model.robotAvailable {
            if model.isConnected { return "已连接 G1 动捕" }
            if model.teleopPortOpen { return "已发现 G1 · 动捕服务在线" }
            return "已发现 G1 · 动捕服务尚未启动"
        }
        if model.isConnected { return "动捕已连接 · 启动器未响应" }
        if !model.alternatives.isEmpty { return "发现多台 G1，请选择设备" }
        return !model.detectionFinished || checking ? "正在查找 G1…" : "暂未发现 G1 · 自动重试中"
    }

    private func connectionCard(model: Bindable<TeleopModel>) -> some View {
        let robot = model.wrappedValue
        return card("局域网 · 自动检测") {
            HStack(spacing: 12) {
                Image(systemName: robot.robotAvailable ? "checkmark.circle.fill" : "wifi")
                    .foregroundStyle(robot.robotAvailable ? Color.mint : .secondary)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 5) {
                    Text(networkTitle).font(.headline)
                    Text("\(robot.host):\(robot.robotPortText) · 动捕 \(robot.portText)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                if robot.isConnected {
                    Button("断开") { robot.disconnect() }.disabled(robot.isImmersive)
                } else if robot.connectionText == "连接中…" {
                    Button("取消连接") { robot.cancelMotionConnection() }
                } else {
                    Button("连接动捕") { robot.connect() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!robot.alternatives.isEmpty)
                }
            }
            #if !targetEnvironment(simulator)
            if !robot.alternatives.isEmpty {
                ForEach(robot.alternatives, id: \.self) { address in
                    Button(address) {
                        robot.chooseHost(address, automatic: false)
                        Task { await robot.refreshRobot() }
                    }
                }
            }
            if !robot.robotAvailable && !robot.isConnected {
                HStack {
                    Text("请允许本地网络访问，确认头显和 PC2 在同一局域网。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新检测") {
                        checking = true
                        robot.bonjour.stop()
                        robot.bonjour.start()
                        Task {
                            await robot.refreshRobot()
                            checking = false
                        }
                    }
                    .disabled(checking)
                }
            }
            DisclosureGroup(robot.automaticAddress ? "手动地址（可选）" : "手动地址 · 已启用") {
                HStack {
                    TextField("PC2 地址", text: $addressDraft)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("动捕端口", text: $videoPortDraft)
                        .textFieldStyle(.roundedBorder).frame(width: 86)
                    Button("应用") {
                        robot.chooseHost(addressDraft, automatic: false, videoPort: videoPortDraft)
                        videoPortDraft = robot.portText
                        Task { await robot.refreshRobot() }
                    }
                    .disabled(ClientPreferences.host(addressDraft) == nil || ClientPreferences.port(videoPortDraft) == nil)
                    Button("恢复自动") {
                        robot.chooseHost(TeleopModel.defaultHost, automatic: true)
                        addressDraft = robot.host
                        videoPortDraft = robot.portText
                        Task { await robot.refreshRobot() }
                    }
                }
                .disabled(!robot.canSelectHost)
                if ClientPreferences.host(addressDraft) == nil || ClientPreferences.port(videoPortDraft) == nil {
                    Text("请输入 IP 或主机名，端口范围为 1–65535。").font(.caption).foregroundStyle(.orange)
                }
            }
            .onChange(of: robot.host, initial: true) { _, value in addressDraft = value }
            .onChange(of: robot.portText, initial: true) { _, value in videoPortDraft = value }
            #endif
            G1WiFiStatusView()
            if let error = robot.lastError {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    // MARK: 遥操

    private func teleopCard(model: Bindable<TeleopModel>) -> some View {
        card("遥操") {
            if !self.model.isImmersive {
                Picker("进入时的显示模式", selection: model.displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("进入时显示现实背景", isOn: model.showsSurroundings)
                #if targetEnvironment(simulator)
                Toggle("显示手部关键点示例（仅模拟）", isOn: model.showHandKeypoints)
                #else
                Toggle("显示手部关键点与连线（左手青色、右手橙色）", isOn: model.showHandKeypoints)
                #endif
            }

            HStack {
                Text("动作上行帧率")
                Spacer()
                Picker("", selection: model.sendRateHz) {
                    Text("30 Hz").tag(30.0)
                    Text("60 Hz").tag(60.0)
                    Text("90 Hz").tag(90.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }

            HStack {
                Text("腕部朝向补偿")
                Spacer()
                Text(model.wrappedValue.wristFixText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: model.wristFixMode) {
                    ForEach(WristFixMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 150)
            }

            Toggle("发送手指旋转分量（默认关闭，省带宽）", isOn: model.sendRotations)
                .toggleStyle(.switch)

            Button {
                Task {
                    if self.model.isImmersive { self.model.leavingVR = true }
                    else { await enterVR() }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "visionpro")
                    Text(self.model.isImmersive ? "退出 Virtual Reality" : (opening ? "正在进入…" : "Virtual Reality"))
                        .font(.system(size: 19, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .disabled(opening || (!self.model.isImmersive && !model.isConnected.wrappedValue))

            if self.model.isImmersive {
                Text("捏住窗口底栏调整位置。关闭控制面板后，可点视野正下方的「面板」重新打开。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !model.isConnected.wrappedValue {
                Text("请先连接机器人，再进入虚拟现实。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func enterVR() async {
        opening = true
        defer { opening = false }
        // 先按显示模式选好沉浸风格，再开空间
        model.prepareImmersion()
        switch await openImmersiveSpace(id: TeleopModel.immersiveSpaceID) {
        case .opened:
            // 主窗口会挡在视线正中央（正好是视频屏的位置），进空间后收起；
            // 退出沉浸空间时 ImmersiveView.onDisappear 会把它重新打开
            dismissWindow(id: TeleopModel.mainWindowID)
        case .userCancelled:
            model.lastError = "用户取消了进入沉浸空间"
        case .error:
            model.lastError = "进入沉浸空间失败"
        @unknown default:
            break
        }
    }

    // MARK: 统计

    private var statsCard: some View {
        card("实时指标") {
            HStack(spacing: 0) {
                stat("动捕输入", String(format: "%.0f", model.handHz), "Hz")
                Divider().frame(height: 34)
                stat("动作上行", String(format: "%.0f", model.sendHz), "Hz")
                Divider().frame(height: 34)
                stat("图传", String(format: "%.0f", model.imageHz), "fps")
                Divider().frame(height: 34)
                stat("上行带宽", String(format: "%.0f", model.uplinkKBps), "KB/s")
            }
        }
    }

    private func stat(_ title: String, _ value: String, _ unit: String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.system(size: 24, weight: .semibold, design: .rounded))
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("启动顺序")
                .font(.caption.weight(.semibold))
            Text("同一局域网下自动查找 G1。动捕服务在线后点「连接动捕」，再进入 Virtual Reality。前向 USB 画面在进入后独立连接，隐藏画面可关闭图传。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("新版机载服务允许头显独立遥操。点「准备双手」，确认双手已准备后点「开始跟随」。Mac 和头显均可请求急停。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("⚠️ 遥操前请确保周围人员与机器人保持安全距离。")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    // MARK: 卡片容器

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
    }
}
