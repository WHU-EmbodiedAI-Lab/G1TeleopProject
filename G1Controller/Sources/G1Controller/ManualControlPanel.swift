import SwiftUI

@MainActor struct ManualControlPanel: View {
    @EnvironmentObject private var app: Console
    @ObservedObject var manual: ManualController
    @Environment(\.scenePhase) private var scenePhase
    @State private var requested = Mode.off
    @State private var confirmed = ManualStatus.Confirmation.ordinary
    @State private var limb = Limb.leftArm
    @State private var selected = 15
    @State private var step = 1.0
    @State private var drag: AngleDrag?
    @State private var poseConfirmation: UInt64?

    private enum Mode: String, CaseIterable {
        case upper, mobile, full, sport, off
        var hasUpper: Bool { ManualStatus.upperModes.contains(rawValue) }
        var hasGait: Bool { ManualStatus.gaitModes.contains(rawValue) }
        var title: String {
            switch self {
            case .upper: "仅上肢"
            case .mobile: "移动 + 上肢"
            case .full: "全身控制"
            case .sport: "全身运动控制"
            case .off: "退出接管"
            }
        }
    }

    private enum Limb: String, CaseIterable {
        case leftArm = "left_arm", rightArm = "right_arm", leftHand = "left_hand", rightHand = "right_hand"
        case waist, leftLeg = "left_leg", rightLeg = "right_leg"
        var title: String {
            switch self {
            case .leftArm: "左臂"
            case .rightArm: "右臂"
            case .leftHand: "左手"
            case .rightHand: "右手"
            case .waist: "腰部"
            case .leftLeg: "左腿"
            case .rightLeg: "右腿"
            }
        }
    }

    // Freeze the target and the control session at mouse-down. Polling must
    // neither move the slider under the pointer nor reauthorize a stale drag.
    private struct AngleDrag {
        let epoch: UInt64
        let mode: String
        let id: Int
        let target: Double?
        let initial: Double
        var value: Double
    }

    private var state: ManualStatus? { manual.connected ? manual.status : nil }
    private var mode: Mode? { state.flatMap { Mode(rawValue: $0.mode) } }
    private var pending: Mode? { state?.pendingMode.flatMap(Mode.init(rawValue:)) }
    private var switching: Bool { state?.switching == true }
    private var posing: Bool { state?.modelPositioning == true || poseConfirmation != nil }
    // The operator keeps the base while VLA owns only the upper body.
    private var vlaReserved: Bool {
        app.vlaBusy || state?.vlaEnabled == true || state?.vlaActive == true
    }
    private var retakeMode: Mode {
        state?.retakeMode.flatMap(Mode.init(rawValue:)) ?? requested
    }
    private var retakeBlocker: String? {
        if state?.locked == true, state?.emergencyStopActive == true,
           let snapshot = app.snapshot, snapshot.locked {
            return app.resumeBlocker ?? "请先点右上角「解除急停」恢复待命，再选择控制模式。"
        }
        if posing { return "请先结束上肢摆位。" }
        if drag != nil { return "请先松开关节角度滑块。" }
        if app.vlaBusy { return "请先停止 VLA，再重新接管。" }
        return manual.retakeBlocker(for: retakeMode.rawValue)
    }
    private var retakeHint: String {
        retakeBlocker ?? "点击「重新接管」将以当前实测角度接管「\(retakeMode.title)」，原会话和未执行的目标将失效。"
    }
    private var canDrive: Bool {
        guard let state, let mode else { return false }
        return !manual.externalOwner && state.ready && !state.locked && !state.switching &&
            !manual.busy && !posing && mode != .off && requested == mode
    }
    private var joints: [ManualJoint] { state?.joints.filter { $0.group == limb.rawValue } ?? [] }
    private var joint: ManualJoint? { joints.first { $0.id == selected } ?? joints.first }
    private var modeTitle: String {
        if let pending { return "正在切换到" + pending.title }
        guard let mode else { return "等待机载反馈" }
        return mode == .off ? "未启用手动控制" : mode.title
    }
    private var modeColor: Color {
        if state?.locked == true { return .red }
        if switching { return .orange }
        if mode == nil || mode == .off { return .secondary }
        return state?.ready == true && mode != .full && !switching ? .green : .orange
    }

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 0) {
                controlBar.padding(.horizontal, 18).padding(.vertical, 12)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        modePanel
                        if requested.hasUpper, requested == mode {
                            ManualVlaPanel(manual: manual, poseConfirmation: $poseConfirmation, dragging: drag != nil)
                        }
                        if requested.hasGait {
                            ManualMovementPanel(manual: manual, enabled: canDrive && drag == nil)
                                .disabled(posing)
                                .id(state?.epoch)
                        }
                        if requested == .sport {
                            apiPanel
                        } else {
                            HStack(alignment: .top, spacing: 14) {
                                jointPanel
                                VStack(spacing: 14) {
                                    if let joint { anglePanel(joint) }
                                    apiPanel
                                }
                                .frame(width: min(360, max(265, area.size.width * 0.36)))
                            }
                        }
                    }.padding(16)
                }
            }
        }
        .onDisappear { resetInputs() }
        .onChange(of: pending ?? mode, initial: true) { _, new in
            if let new {
                if new == .off && state?.locked == true {
                    // Preserve the last selectable mode through a fault. No
                    // transition is sent until the operator explicitly acts.
                    if retakeMode == .upper || retakeMode.hasGait { requested = retakeMode }
                    else { requested = .off }
                } else {
                    requested = new
                }
            }
            resetInputs()
        }
        .onChange(of: state?.epoch) { _, _ in resetInputs() }
        .onChange(of: state?.locked) { _, _ in resetInputs() }
        .onChange(of: switching) { _, _ in resetInputs() }
        .onChange(of: requested) { _, _ in resetInputs() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { resetInputs() } }
        .onChange(of: limb) { _, _ in drag = nil; selected = joints.first?.id ?? -1 }
        .onChange(of: joint.map(canEdit)) { _, valid in if valid != true { drag = nil } }
    }

    private func resetInputs() {
        drag = nil
        confirmed = .ordinary
        poseConfirmation = nil
    }

    private var retakeButton: some View {
        let target = retakeMode
        let epoch = state?.epoch
        return Button {
            guard let epoch, epoch == state?.epoch, target == retakeMode, retakeBlocker == nil else { return }
            resetInputs()
            requested = target
            manual.retake(target.rawValue, epoch: epoch)
        } label: {
            Label("重新接管", systemImage: "hand.raised.fill")
        }
        .disabled(retakeBlocker != nil)
        .help(retakeHint)
    }

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("当前模式").foregroundStyle(.secondary)
                StatusDot(modeTitle, modeColor)
                if switching && pending == nil { StatusDot("交接中", .orange) }
                if state?.visionFollowing == true {
                    StatusDot(state?.headFollow == true ? "头显跟随移动" : "头显控制上肢", .orange)
                } else if manual.externalOwner {
                    StatusDot("外部会话控制中", .orange)
                } else if state?.modelPositioning == true {
                    StatusDot("上肢摆位中", .orange)
                } else if state?.vlaActive == true {
                    StatusDot("VLA 控制上肢", .green)
                }
                if state?.locked == true { StatusDot("已锁定", .red) }
                if state?.moving == true { StatusDot("移动中", .blue) }
                Spacer()
                if manual.busy || switching { ProgressView().controlSize(.small) }
                Button { manual.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新机载状态").disabled(!manual.connected || manual.busy || switching || posing)
                retakeButton
                Button {
                    resetInputs()
                    if pending != nil { manual.stop() }
                    else if state?.modelPositioning == true && !manual.externalOwner { manual.holdPose() }
                    else { app.requestManualExit() }
                } label: {
                    Label(pending != nil ? "停止切换" : state?.modelPositioning == true && !manual.externalOwner ? "停止摆位" : "退出接管",
                          systemImage: "stop.fill")
                }.disabled(!manual.connected || (pending == nil &&
                    (mode == .off || mode == nil || switching || manual.busy || app.vlaBusy || poseConfirmation != nil)))
                Button { resetInputs(); manual.emergencyStop() } label: {
                    Label("急停", systemImage: "exclamationmark.octagon.fill")
                }.buttonStyle(.borderedProminent).tint(.red)
            }
            if !manual.message.isEmpty {
                Text(manual.message).font(.callout).foregroundStyle(.orange)
                    .lineLimit(2).help(manual.message).textSelection(.enabled)
            }
        }
    }

    private var modePanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("切换到", selection: $requested) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                        .disabled(mode == nil || manual.busy || switching || manual.externalOwner ||
                                  vlaReserved || posing || state?.deepSeekBusy == true || state?.moving == true)
                    Button(requested == .off ? "退出接管" : "切换模式") {
                        guard let state, canSwitch else { return }
                        let required = state.confirmation(for: requested.rawValue)
                        if requested == .off { app.requestManualExit() }
                        else { manual.changeMode(requested.rawValue, epoch: state.epoch, confirmed: required) }
                        resetInputs()
                    }.buttonStyle(.borderedProminent).disabled(!canSwitch)
                }
                if let state {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Label(state.hardware, systemImage: "cpu").fixedSize()
                        Spacer(minLength: 0)
                        Text(state.detail).multilineTextAlignment(.trailing)
                            .foregroundStyle(state.locked ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }.font(.callout).foregroundStyle(.secondary)
                    modeInstructions(state)
                } else {
                    Label(manual.connected ? "正在等待 PC2 返回手动控制状态。" : "请先在连接设置中连接真机。",
                          systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var canSwitch: Bool {
        guard let state, let mode, !manual.externalOwner, !manual.busy, !switching, !vlaReserved, !posing,
              !manual.jogging, !state.locked, requested != mode else { return false }
        if requested == .off { return true }
        guard state.directModes == true, state.hardwareKnown, !state.moving, !state.deepSeekBusy,
              state.visionFollowing != true, requested != .sport || state.sportSupported == true else { return false }
        let required = state.confirmation(for: requested.rawValue)
        if required == .grounded && state.standbyReady != true { return false }
        return required == .ordinary || confirmed == required
    }

    // Keep the operator's specific confirmation through individual feedback
    // updates. A suspension confirmation can never authorize active standing.
    private func confirmation(_ kind: ManualStatus.Confirmation) -> Binding<Bool> {
        Binding(get: { confirmed == kind }, set: { confirmed = $0 ? kind : .ordinary })
    }

    @ViewBuilder private func modeInstructions(_ state: ManualStatus) -> some View {
        if state.modelPositioning == true {
            Label("正在摆回模型起始姿态。点「停止摆位」可保留接管并持位。", systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.orange)
        } else if switching {
            Label("请保持现场保护。切换期间不能调节关节或发送移动指令。", systemImage: "shield")
                .font(.callout)
        } else if state.locked || manual.externalOwner {
            Label(retakeHint, systemImage: "hand.raised")
                .font(.callout).foregroundStyle(.secondary)
            if retakeMode == .full && retakeBlocker == nil {
                Text("接管现有全身控制会保持低层输出，机器人不提供平衡。请保持独立悬挂。")
                    .font(.callout).foregroundStyle(.orange)
            }
        } else if state.directModes != true || (requested == .sport && state.sportSupported != true) {
            Label("当前 PC2 版本不支持切换至此模式。请更新机载服务。", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        } else if !state.locked {
            if state.visionFollowing == true {
                Text("Vision Pro 正在遥操。更换模式或启动 VLA 前，请在头显暂停跟随。")
                    .font(.callout).foregroundStyle(.orange)
            } else if (state.moving || state.deepSeekBusy) && requested != mode && requested != .off {
                Text("请先停止移动再切换模式。").font(.callout).foregroundStyle(.orange)
            } else if requested != mode && requested != .off {
                switch state.confirmation(for: requested.rawValue) {
                case .grounded:
                    Label(state.fsm == 4
                          ? "已锁定站立。切换后机器人将主动平衡，请保持防倒保护。移动指令需另行发送。"
                          : "机器人将主动站立并启用原厂常规步态。如有低层持位，会先解除。移动指令需另行发送。",
                          systemImage: "figure.stand")
                        .font(.callout.bold()).foregroundStyle(.orange)
                    Text(state.standingCheck)
                        .font(.callout).monospacedDigit()
                        .foregroundStyle(state.standbyReady == true ? Color.secondary : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("已摆好可站立姿势，双脚平稳着地，有防倒保护且已清场，允许机器人站立并平衡。",
                           isOn: confirmation(.grounded))
                case .suspended:
                    Label(state.lowLevel
                          ? "全身控制不维持平衡，可直接驱动腿、腰、双臂和双手。"
                          : "切换会先进入阻尼模式，再释放原厂控制权。机器人将失去步态平衡。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.bold()).foregroundStyle(.orange)
                    Toggle("机器人已独立悬挂，四肢有支撑，运动范围内无人且无障碍物。",
                           isOn: confirmation(.suspended))
                case .ordinary:
                    EmptyView()
                }
            }
            if requested == .upper {
                Text(state.mobileReady
                     ? "原厂步态保持下盘平衡。仅可调节双臂和双手。"
                     : "仅可调节双臂和双手。低层控制不提供平衡。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if requested == .sport {
                Text("原厂步态控制全身。可用 WASD 平移、Q/E 转向或请求 DeepSeek 移动，关节调角和上肢 VLA 已禁用。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if requested == .mobile && state.mobileReady && !state.hasFingerFault {
                Text("原厂步态保持平衡。你控制移动与转向，双臂和双手可交给 VLA。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if mode == .full && (requested == .full || requested == .off) {
                Text("全身控制不维持平衡。退出后低层仍会保持腿腰位置，请保持独立悬挂。")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var jointPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Header("关节角度", "slider.horizontal.3")
                    Spacer()
                    Text("共 \(state?.joints.count ?? 0) 轴").font(.callout).foregroundStyle(.secondary)
                }
                Picker("部位", selection: $limb) {
                    ForEach(Limb.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
                if joints.isEmpty {
                    ContentUnavailableView("暂无关节反馈", systemImage: "waveform.path.ecg")
                        .frame(minHeight: 200)
                } else {
                    HStack(spacing: 6) {
                        Text("编号 · 关节").frame(maxWidth: .infinity, alignment: .leading)
                        Text("实际").frame(width: 56, alignment: .trailing)
                        Text("目标").frame(width: 56, alignment: .trailing)
                        Text("点动").frame(width: 68)
                    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                    VStack(spacing: 4) {
                        ForEach(joints) { row($0) }
                    }
                    if limb == .leftHand || limb == .rightHand {
                        Text("手指显示由电机位置换算的等效角度。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func row(_ item: ManualJoint) -> some View {
        let active = item.id == joint?.id
        return HStack(spacing: 6) {
            Button {
                drag = nil
                selected = item.id
            } label: {
                HStack(spacing: 6) {
                    Text(String(format: "%02d", item.id)).font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(item.label).fontWeight(active ? .semibold : .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(degrees(item.actualDeg)).frame(width: 56, alignment: .trailing)
                    if state?.fingerIsolated(item.id) == true {
                        Text("已隔离").foregroundStyle(.orange).frame(width: 56, alignment: .trailing)
                    } else {
                        Text(degrees(item.targetDeg)).foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(item.key)
            HStack(spacing: 4) {
                nudge(item, direction: -1)
                nudge(item, direction: 1)
            }.frame(width: 68)
        }
        .monospacedDigit().padding(.horizontal, 6).frame(minHeight: 34)
        .background(Color.accentColor.opacity(active ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
    }

    private func canEdit(_ item: ManualJoint) -> Bool {
        canDrive && mode?.hasUpper == true && state?.visionFollowing != true && !vlaReserved && state?.fingerIsolated(item.id) != true && item.writable &&
            item.actualDeg?.isFinite == true && item.minDeg < item.maxDeg
    }

    private func nudge(_ item: ManualJoint, direction: Double) -> some View {
        let epoch = state?.epoch
        let start = item.targetDeg ?? item.actualDeg ?? 0
        let next = clamped(start + direction * step, item)
        let title = direction > 0 ? "增加" : "减少"
        return Button {
            guard epoch == state?.epoch, let current = joints.first(where: { $0.id == item.id }),
                  canEdit(current), current.targetDeg == item.targetDeg, drag == nil,
                  (next - start) * direction > 0 else { return }
            selected = item.id
            manual.setJoint(item.id, degrees: next)
        } label: {
            Image(systemName: direction > 0 ? "plus" : "minus").frame(width: 12, height: 14)
        }
        .controlSize(.small).buttonStyle(.bordered)
        .accessibilityLabel(item.label + title + degrees(step))
        .help(title + degrees(step))
        .disabled(!canEdit(item) || drag != nil || (next - start) * direction <= 0)
    }

    private func anglePanel(_ item: ManualJoint) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(item.label).font(.headline)
                    Spacer()
                    Text(degrees(drag?.value ?? item.targetDeg ?? item.actualDeg))
                        .font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(Color.accentColor)
                }
                Text(item.key).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if state?.fingerIsolated(item.id) == true {
                    Label("此轴跟踪异常，已停止调节。反馈仅供排查。", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if limb == .waist && mode == .mobile {
                    HStack {
                        Text("实测 " + degrees(item.actualDeg))
                        Spacer()
                        Text("目标 " + degrees(item.targetDeg))
                    }.font(.callout).monospacedDigit()
                    Label("移动 + 上肢模式下腰部只读。仅全身控制可调节腰部目标角。",
                          systemImage: "eye").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if item.minDeg < item.maxDeg {
                        angleSlider(item).id(item.id)
                        HStack {
                            Text(degrees(item.minDeg))
                            Spacer()
                            Text(degrees(item.maxDeg))
                        }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Picker("步长", selection: $step) {
                        ForEach([0.1, 1.0, 5.0], id: \.self) { amount in
                            Text(String(format: "%g°", amount)).tag(amount)
                        }
                    }.pickerStyle(.segmented)
                    Text(canEdit(item) ? "拖动预览目标角，松开后发送。点按 − / + 立即调整。" :
                         state?.visionFollowing == true ? "Vision Pro 正在遥操，请先暂停跟随。" :
                         vlaReserved && item.id >= 15 ? "上肢已为 VLA 保留。请先停止 VLA，再手动调节关节。" :
                         "当前关节只读，请检查模式与反馈。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func angleSlider(_ item: ManualJoint) -> some View {
        let initial = clamped(item.targetDeg ?? item.actualDeg ?? item.minDeg, item)
        let angle = Binding<Double>(get: { drag?.id == item.id ? drag?.value ?? initial : initial },
                                    set: { value in
            guard drag?.id == item.id else { return }
            drag?.value = clamped((value * 10).rounded() / 10, item)
        })
        return Slider(value: angle, in: item.minDeg...item.maxDeg, onEditingChanged: { started in
            if started {
                guard let state, item.id == joint?.id, canEdit(item) else { return }
                drag = AngleDrag(epoch: state.epoch, mode: state.mode, id: item.id,
                                 target: item.targetDeg, initial: initial, value: initial)
            } else {
                defer { drag = nil }
                guard let drag, let state, let joint, canEdit(joint), scenePhase == .active,
                      drag.epoch == state.epoch, drag.mode == state.mode, drag.id == item.id,
                      drag.id == joint.id, drag.target == joint.targetDeg, drag.value != drag.initial else { return }
                manual.setJoint(joint.id, degrees: drag.value)
            }
        }).disabled(!canEdit(item)).accessibilityLabel(item.label + "目标角")
    }

    private func clamped(_ value: Double, _ item: ManualJoint) -> Double {
        min(item.maxDeg, max(item.minDeg, value))
    }

    private func degrees(_ value: Double?) -> String {
        value.map { String(format: "%.1f°", $0) } ?? "—"
    }

    private var apiPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 8) {
                Label(manual.serverState.isEmpty ? "本机 API 尚未启动" : manual.serverState, systemImage: "network")
                    .font(.callout.weight(.medium))
                Text("切换面板会停止点动并保留接管。离开控制面板时，执行中的上肢 VLA 会停止并持位。外部程序需自行保活，超时为 0.85 秒。").font(.caption).foregroundStyle(.secondary)
                Text("http://127.0.0.1:18796/v1/manual/status")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("凭据路径  ~/Library/Application Support/local.tealab.G1CameraPreview/manual-api.token")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}
