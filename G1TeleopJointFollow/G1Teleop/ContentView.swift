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
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var opening = false

    var body: some View {
        @Bindable var model = model

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                connectionCard(model: $model)

                panelCard

                RobotServicesView()

                teleopCard(model: $model)

                statsCard

                CapturePanel(model: self.model.capture)

                footer
            }
            .padding(24)
        }
        .frame(minWidth: 560, idealWidth: 620, maxWidth: 700)
        .task {
            model.updateDiscovery()
            if model.autoConnectOnLaunch, !model.isConnected {
                model.connect()
            }
            // 联调开关：启动后自动进沉浸空间（模拟器无手部追踪时也能验证图传贴图）
            if model.autoImmersivePending {
                model.autoImmersivePending = false
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if !model.isImmersive { await enterVR() }
            }

        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("G1 关节跟随").font(.system(size: 30, weight: .bold, design: .rounded))
                Text("visionOS 原生客户端 · 直连机器人 vuer 服务")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
        }
    }

    private var statusBadge: some View {
        let (text, color): (String, Color) = {
            if model.controlPhase == .following { return (model.controlTitle, .green) }
            if model.isConnected { return (model.controlTitle, .blue) }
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

    // MARK: 连接

    private func connectionCard(model: Bindable<TeleopModel>) -> some View {
        card("机器人连接") {
            Toggle("允许已配对的机器人自动连接", isOn: model.discoveryEnabled)
            if model.discoveryEnabled.wrappedValue {
                Text(self.model.discovery.status).font(.caption)
            }
            HStack(spacing: 12) {
                TextField("机器人 IP", text: model.host)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                TextField("端口", text: model.portText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                Spacer()
                if model.isConnected.wrappedValue {
                    Button("断开") { self.model.disconnect() }
                        .buttonStyle(.bordered)
                } else {
                    Button("连接") { self.model.connect() }
                        .buttonStyle(.borderedProminent)
                }
            }
            Text("wss://\(model.host.wrappedValue):\(model.portText.wrappedValue)/    自签名证书已自动接受")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = model.lastError.wrappedValue {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: 遥操

    private func teleopCard(model: Bindable<TeleopModel>) -> some View {
        card("遥操") {
            Picker("显示模式", selection: model.displayMode) {
                ForEach(DisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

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
                Text("手腕朝向")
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

            HStack {
                Text("手指映射")
                Spacer()
                Picker("手指映射", selection: model.useBrainCoFingerMapping) {
                    Text("BrainCo 屈伸").tag(true)
                    Text("原始指尖").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }

            Toggle("附加手指旋转数据", isOn: model.sendRotations)
                .toggleStyle(.switch)

            Button {
                Task { await enterVR() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "visionpro")
                    Text(opening ? "正在进入…" : "进入遥操 · Virtual Reality")
                        .font(.system(size: 19, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.extraLarge)
            .disabled(opening || !model.isConnected.wrappedValue)

            if !model.isConnected.wrappedValue {
                Text("请先连接机器人，再进入虚拟现实。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let hint = model.wrappedValue.startHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func enterVR() async {
        opening = true
        defer { opening = false }
        // 先按显示模式选好沉浸风格，再开空间
        model.immersionStyle = model.displayMode.immersionStyle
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

    // MARK: 机器人控制面板

    private var panelCard: some View {
        card("机器人控制") {
            HStack(spacing: 10) {
                Circle()
                    .fill(model.controlPhase != nil ? Color.green : Color.gray)
                    .frame(width: 9, height: 9)
                Text(model.panelError ?? model.controlTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                TextField("端口", text: Bindable(model).panelPortText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }

            HStack(spacing: 10) {
                if !model.isImmersive && !model.canPause {
                    Button("进入遥操") { Task { await enterVR() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(opening || !model.isConnected)
                } else {
                    FollowButton()
                }

                Button("结束遥操") {
                    Task { await model.sendPanel("CMD_STOP") }
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(!model.canStop)

                Spacer()
            }
            if let error = model.commandError {
                Text(error).foregroundStyle(.orange)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("启动顺序")
                .font(.caption.weight(.semibold))
            Text("将头显连到机器人所在网络。首次填写配对令牌，以后打开 App 即可自动连接。进入遥操，确认双手可见并点「开始跟随」。")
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
