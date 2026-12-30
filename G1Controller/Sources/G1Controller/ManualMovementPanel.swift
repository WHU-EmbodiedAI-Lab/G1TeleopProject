import SwiftUI

@MainActor struct ManualMovementPanel: View {
    @ObservedObject var manual: ManualController
    let enabled: Bool
    var compact = false

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var input = JogInput()
    @State private var forward = "0"
    @State private var left = "0"
    @State private var degrees = "0"
    @State private var instruction = ""
    @AppStorage(ManualDriveLimits.travelKey) private var maxTravel = ManualDriveLimits.defaultTravel
    @AppStorage(ManualDriveLimits.linearKey) private var speed = ManualDriveSpeed().linear
    @AppStorage(ManualDriveLimits.turnKey) private var turnSpeed = ManualDriveSpeed().turn
    @FocusState private var editing: Axis?
    private enum Axis { case forward, left, turn, instruction }

    private var state: ManualStatus? { manual.connected ? manual.status : nil }
    private var ready: Bool {
        guard enabled, scenePhase == .active, let state else { return false }
        return state.canDriveBase && !manual.externalOwner && !manual.busy
    }
    private var canJog: Bool {
        guard ready, let state, state.jogSupported == true else { return false }
        return !state.moving || (manual.jogging && state.jogging == true)
    }
    private var canPosition: Bool {
        ready && !manual.jogging && state?.moving == false && state?.jogging != true
    }
    private var positioning: Bool { state?.moving == true && state?.jogging != true && state?.headFollow != true }
    private var canHold: Bool { !manual.externalOwner && (positioning || state?.deepSeekBusy == true || state?.headFollow == true) }
    private var speedLimit: Double { min(0.30, max(0.06, state?.maxSpeedMS ?? 0.30)) }
    private var turnLimit: Double { min(35, max(7, state?.maxTurnDegS ?? 35)) }
    private var limits: ManualDriveLimits {
        ManualDriveLimits(linear: speed, turn: turnSpeed, travel: maxTravel)
    }
    private var selectedSpeed: ManualDriveSpeed {
        ManualDriveSpeed(linear: min(speedLimit, limits.speed.linear), turn: min(turnLimit, limits.speed.turn))
    }
    private var target: (forward: Double, left: Double, yaw: Double)? {
        guard let x = Double(forward), let y = Double(left), let yaw = Double(degrees),
              x.isFinite, y.isFinite, yaw.isFinite, hypot(x, y) <= 1, abs(yaw) <= 90,
              x != 0 || y != 0 || yaw != 0, y == 0 || state?.jogSupported == true else { return nil }
        return (x, y, yaw)
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                if compact {
                    directions
                } else {
                    HStack {
                        Header("移动与旋转", "figure.walk")
                        Spacer()
                        if let x = state?.xM, let y = state?.yM, let yaw = state?.yawDeg {
                            Text(String(format: "里程计    X  %.2f m    Y  %.2f m    朝向  %.1f°", x, y, yaw))
                                .monospacedDigit()
                        } else {
                            Text("等待里程计反馈")
                        }
                    }.foregroundStyle(.secondary)
                    if let state {
                        if state.mode == "sport" {
                            StatusDot("原厂步态控制全身 · 关节只读", state.gaitReady ? .green : .secondary)
                        } else if state.headFollow == true {
                            StatusDot("头显正在控制移动和转向 · 可随时急停", .orange)
                        } else {
                            waistStatus(state)
                        }
                    }
                    if state?.speedControl == true {
                        speedControls
                    } else if state != nil {
                        Text("当前 PC2 使用固定速度，更新机载服务后可调节。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        directions
                        Divider()
                        positioningControls
                    }
                    if let state, state.controlsGait {
                        Divider()
                        deepSeekControls(state)
                    }
                }
            }
        }
        .background(JogKeyboard(input: input, enabled: canJog && editing == nil))
        .onAppear { input.manual = manual }
        .onChange(of: selectedSpeed, initial: true) { _, value in manual.driveSpeed = value }
        .onDisappear { input.cancel() }
        .onChange(of: canJog) { _, allowed in if !allowed { input.cancel() } }
        .onChange(of: editing) { _, field in if field != nil { input.cancel() } }
        .onChange(of: manual.jogging) { _, active in if !active { input.cancel() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { input.cancel(); resetTarget() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in input.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in input.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in input.cancel() }
    }

    @ViewBuilder private func waistStatus(_ state: ManualStatus) -> some View {
        if state.locked {
            StatusDot("控制已锁定 · 腰部持位未确认", .red)
        } else if state.switching {
            StatusDot("控制权交接中 · 腰部只读", .orange)
        } else if state.waistHold == nil {
            StatusDot("PC2 未报告腰部持位状态", .orange)
        } else if state.mode != "mobile" {
            StatusDot("切入移动 + 上肢后，腰部三轴自动持位", .secondary)
        } else if state.waistHold == true {
            HStack(spacing: 14) {
                StatusDot("腰部三轴持位 · 只读", .green)
                if let error = state.waistErrorDeg {
                    Text(String(format: "最大偏差 %.2f°", error))
                }
                Spacer(minLength: 0)
                ForEach(state.joints.filter { $0.group == "waist" }) { axis in
                    Text(axis.label.replacingOccurrences(of: "腰部", with: "") + " " +
                         (axis.actualDeg.map { String(format: "%.1f°", $0) } ?? "—"))
                }
            }
            .font(.callout).monospacedDigit()
            .help("显示腰部实测角度。选择下方「腰部」可查看各轴持位目标。")
        } else {
            StatusDot(state.ready ? "未确认腰部三轴持位" : "正在接管腰部三轴 · 只读", .orange)
        }
    }

    private var speedControls: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { selectedSpeed.linear }, set: { speed = $0 }),
                       in: 0.06...speedLimit, step: 0.01) { Text("移动速度") }
                Text(String(format: "%.2f m/s", selectedSpeed.linear))
                    .frame(minWidth: 66, alignment: .trailing)
            }
            .help(String(format: "点动、定距和 DeepSeek 共用此速度。横移上限约 %.2f m/s。", selectedSpeed.linear * 2 / 3))
            Divider().frame(height: 18)
            HStack(spacing: 8) {
                Slider(value: Binding(get: { selectedSpeed.turn }, set: { turnSpeed = $0 }),
                       in: 7...turnLimit, step: 1) { Text("转向速度") }
                Text(String(format: "%.0f°/s", selectedSpeed.turn))
                    .frame(minWidth: 52, alignment: .trailing)
            }
            .help("点动、定距和 DeepSeek 共用此转向速度上限。")
        }
        .font(.callout).monospacedDigit()
        .disabled(!canPosition)
    }

    private var directions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("按住移动 · 松开停止").font(.subheadline.weight(.medium))
                Spacer(minLength: 2)
                Button {
                    input.cancel()
                    if canHold { manual.holdPose() }
                } label: {
                    Label("停止移动", systemImage: "stop.fill")
                }
                .controlSize(.small)
                .disabled(!manual.jogging && !canHold)
            }
            HStack(spacing: 6) {
                direction(.turnLeft)
                direction(.forward)
                direction(.turnRight)
            }
            HStack(spacing: 6) {
                direction(.left)
                direction(.back)
                direction(.right)
            }
            Group {
                if state?.locked == true {
                    Text("控制已锁定，不能发送移动指令。")
                } else if manual.externalOwner {
                    Text("其他客户端正在控制，本面板只读。")
                } else if state?.jogSupported != true {
                    Text("请更新 PC2 以启用键盘、方向键和横移。")
                } else if state?.headFollow == true {
                    Text("头显正在控制移动。")
                } else if state?.deepSeekBusy == true {
                    Text("DeepSeek 处理中，可点「停止移动」取消。")
                } else if state?.gaitReady != true {
                    Text("进入移动 + 上肢或全身运动控制后可用。")
                } else if editing != nil {
                    Text("正在编辑。按回车退出编辑后可用键盘。")
                } else {
                    Text("键盘可组合方向，或按住上方按钮。")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func direction(_ key: JogKey) -> some View {
        let active = input.held.contains(key)
        return HStack(spacing: 4) {
            Image(systemName: key.symbol).fontWeight(.medium)
            Text(key.name)
            Text(key.letter).font(.system(.caption, design: .monospaced).weight(.semibold))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
        }
        .font(.callout).lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 33)
        .foregroundStyle(active ? Color.white : Color.primary)
        .background(active ? Color.accentColor : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay(JogPressArea(input: input, key: key, enabled: canJog))
        .opacity(canJog ? 1 : 0.43)
        .accessibilityElement(children: .ignore).accessibilityLabel("按住 \(key.letter) \(key.name)")
        .accessibilityValue(active ? "按下" : "松开")
        .help("按住\(key.name)，松开停止（\(key.letter)）")
    }

    private var positioningControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("相对位移与转角").font(.subheadline.weight(.medium))
                Spacer()
                Button("清零") { resetTarget() }.controlSize(.small).disabled(!canPosition)
            }
            HStack(spacing: 8) {
                field("前进 (m)", .forward, $forward)
                field("左移 (m)", .left, $left).disabled(state?.jogSupported != true)
                field("左转 (°)", .turn, $degrees)
            }.disabled(!canPosition)
            if positioning, let state {
                Text(String(format: "剩余  前 %.2f m · 左 %.2f m · 转 %.1f°",
                            state.remainingM, state.remainingLateralM ?? 0, state.remainingDeg))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text("先平移后转向，最多 1 m、90°。负数为后退、右移或右转。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button {
                guard canPosition, let target else { return }
                manual.move(distance: target.forward, yaw: target.yaw, lateral: target.left)
                resetTarget()
            } label: {
                Label("执行移动", systemImage: "location.fill").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).disabled(!canPosition || target == nil)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func deepSeekControls(_ state: ManualStatus) -> some View {
        let distance = limits.maxTravel
        let command = DeepSeekCommand(instruction: instruction, speed: selectedSpeed, maxTravel: distance)
        let available = canPosition && state.canRequestDeepSeek
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("DeepSeek 单次移动", systemImage: "text.bubble").font(.subheadline.weight(.medium))
                Spacer()
                Text(String(format: "限速  %.2f m/s  ·  %.0f°/s", selectedSpeed.linear, selectedSpeed.turn))
                Divider().frame(height: 16)
                Slider(value: Binding(get: { distance }, set: { maxTravel = $0 }),
                       in: 0.05...1, step: 0.05) { Text("单次限距") }
                    .frame(maxWidth: 240).disabled(!available)
                Text(String(format: "%.2f m", distance)).frame(minWidth: 52)
            }.font(.callout).monospacedDigit()
            HStack {
                TextField("例如，向前移动 10 厘米，再左转 15 度", text: $instruction)
                    .textFieldStyle(.roundedBorder).focused($editing, equals: .instruction)
                    .disabled(!available).onSubmit { editing = nil }
                Button("发送并执行一次") {
                    guard available else { return }
                    manual.sendDeepSeek(command, epoch: state.epoch)
                    instruction = ""
                    editing = nil
                }
                .disabled(!available || command.fields(for: state) == nil)
                Button("取消并停步", role: .destructive) { manual.holdPose() }
                    .disabled(manual.externalOwner || !state.deepSeekBusy)
            }
            HStack {
                Text(instruction.utf8.count > 512 ? "指令超过 512 字节，请缩短。" : state.deepSeekNotice)
                Spacer(minLength: 0)
                if let travel = state.travelM, state.deepseekState == "moving" || state.deepseekState == "travel_limit" {
                    Text(String(format: "本次已移动 %.2f m", travel)).monospacedDigit()
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private func field(_ title: String, _ axis: Axis, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: value).labelsHidden().monospacedDigit()
                .textFieldStyle(.roundedBorder).focused($editing, equals: axis)
                .onSubmit { editing = nil }
        }.frame(maxWidth: .infinity)
    }

    private func resetTarget() {
        editing = nil
        forward = "0"
        left = "0"
        degrees = "0"
    }
}
