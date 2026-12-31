//
//  ImmersiveView.swift
//  G1Teleop
//

import SwiftUI
import RealityKit

struct ImmersiveView: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var screen = VideoScreen()
    @GestureState private var draggingWindow = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        RealityView { content, attachments in
            screen.resetPlacement(model)
            content.add(screen.root)
            model.windowHands.configure(content)
            screen.track(in: content, from: model.motion)
            screen.attach(attachments, visible: model.attachedItems)
        } update: { _, attachments in
            screen.attach(attachments, visible: model.attachedItems)
        } attachments: {
            ForEach(SpatialItem.videoWindows) { item in
                Attachment(id: item.rawValue) {
                    if model.attachedItems.contains(item) {
                        VideoContents()
                            .environment(model)
                            .frame(width: item.sceneSize.width, height: item.sceneSize.height)
                            .clipShape(.rect(cornerRadius: 28))
                            .glassBackgroundEffect()
                    }
                }
            }
            Attachment(id: "panel") {
                if model.attachedItems.contains(.panel) {
                    ImmersivePanel().environment(model)
                        .frame(width: SpatialItem.panel.sceneSize.width)
                        .glassBackgroundEffect()
                }
            }
            Attachment(id: "recovery") {
                // Keep emergency stop in the same head-relative location even if the panel is closed.
                HStack(spacing: 24) {
                    EmergencyStopButton().environment(model)
                    Button {
                        if model.panelVisible { model.restoreLayout() }
                        else { model.panelVisible = true }
                    } label: {
                        Label(model.panelVisible ? "找回" : "面板", systemImage: model.panelVisible ? "scope" : "rectangle.bottomthird.inset.filled")
                            .frame(minWidth: 84, minHeight: 48)
                    }
                    .accessibilityLabel(model.panelVisible ? "找回所有小窗和控制条" : "重新打开控制面板")
                    .glassBackgroundEffect(in: .capsule)
                }
                .fixedSize()
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .upperLimbVisibility(model.showHandKeypoints && screen.hands.hasCurrentPoints ? .hidden : .visible)
        .gesture(
            DragGesture(minimumDistance: 3)
                .targetedToEntity(where: .has(WindowTarget.self))
                .updating($draggingWindow) { _, active, _ in active = true }
                .onChanged { value in
                    // 捏取点相对于固定场景。随头容器在同一手势中仍然逐帧移动。
                    let start = value.convert(value.startLocation3D, from: .local, to: screen.root)
                    let now = value.convert(value.location3D, from: .local, to: screen.root)
                    screen.move(value.entity, from: start, to: now)
                }
                .onEnded { value in screen.endDrag(value.entity) }
        )
        .onChange(of: draggingWindow) { _, active in
            // 手势取消时不会调用 onEnded；正常结束时已保存并清空手势。
            if !active { screen.cancelDrag() }
        }
        .onChange(of: model.layoutResetID) { _, _ in screen.resetPlacement(model, restoring: false) }
        .onChange(of: model.attachedItems) { _, _ in screen.cancelDrag() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                screen.cancelDrag()
                model.endMovementSession()
                model.resetFollowIntent(reason: "沉浸空间失去活动状态")
            }
        }
        .task(id: model.windowRequest) {
            guard !model.leavingVR else { return }
            await model.windows.update(model.windowRequest, open: openWindow, dismiss: dismissWindow)
        }
        .onChange(of: model.leavingVR) { _, leaving in
            guard leaving, model.isImmersive else { return }
            model.resetFollowIntent(reason: "正在退出沉浸空间")
            // Dismiss from the still-live space, not from a panel that is closing itself.
            if !model.mainWindowVisible {
                openWindow(id: TeleopModel.mainWindowID, value: TeleopModel.mainWindowID)
            }
            model.windows.closeAll(dismissWindow)
            Task { await dismissImmersiveSpace() }
        }
        .modifier(CameraPlayback())
        .task(id: model.showHandKeypoints) {
            await screen.hands.run(visible: model.showHandKeypoints, from: model.motion, overlay: model.windowHands)
        }
        .task {
            #if targetEnvironment(simulator)
            if model.windows.checkingCycles {
                await checkVRCycle()
                return
            }
            #endif
            model.startRobotPolling()
            // Recheck the existing socket without dropping the configuration window's connection.
            model.connect()
            #if !targetEnvironment(simulator)
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await model.startTeleop()
            #endif
        }
        #if targetEnvironment(simulator)
        .task {
            guard ProcessInfo.processInfo.environment["G1_SIM_WINDOW_CHECK"] == "1" else { return }
            await runWindowCheck()
        }
        #endif
        .onAppear { model.isImmersive = true }
        .onDisappear {
            screen.stopTracking()
            model.isImmersive = false
            model.windows.closeAll(dismissWindow)
            model.leavingVR = false
            model.resetFollowIntent(reason: "已离开沉浸空间")
            model.stopTeleop()
            if !model.mainWindowVisible {
                openWindow(id: TeleopModel.mainWindowID, value: TeleopModel.mainWindowID)
            }
        }
    }

}

struct PanelFollowToggle: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        Toggle(isOn: Binding(get: { model.followingWindows.contains(.panel) }, set: { enabled in
            if enabled { model.followingWindows.insert(.panel) }
            else { model.followingWindows.remove(.panel) }
        })) {
            Label("面板随头", systemImage: "visionpro").fixedSize()
        }
        .toggleStyle(.button)
        .tint(nil)
        .accessibilityLabel("控制面板跟随头显")
    }
}

struct SpatialControls: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        @Bindable var model = model
        PanelFollowToggle()
        Toggle(isOn: $model.showsSurroundings) {
            Label("现实背景", systemImage: model.showsSurroundings ? "sun.max.fill" : "moon.fill")
        }
        .toggleStyle(.button)
        .tint(nil)
        Toggle(isOn: $model.showHandKeypoints) {
            #if targetEnvironment(simulator)
            Label("手部示例", systemImage: "hand.raised.fingers.spread")
            #else
            Label("手部关键点", systemImage: "hand.raised.fingers.spread")
            #endif
        }
        .toggleStyle(.button)
        .tint(nil)
        Button {
            model.restoreLayout()
        } label: {
            Label("复位", systemImage: "arrow.counterclockwise")
        }
        .accessibilityLabel("复位所有小窗和控制条")
    }
}

/// Always reachable, including while a return or recording request is in flight.
struct EmergencyStopButton: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        Button {
            model.emergencyStop()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                Text("急停").bold()
            }
            .frame(minWidth: 84, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .fixedSize()
        .accessibilityLabel("G1 急停")
        .accessibilityHint("停止头显上行，请求机载服务保持当前姿态并拒绝后续动作。不会断电。")
    }
}

struct StopFeedback: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        Group {
            if let notice = model.stopNotice {
                Text(notice)
            } else if model.emergencyStopped {
                Text(model.phaseText)
            } else if model.robotAvailable && model.supportsEmergencyStop == false {
                Text("旧版 PC2 未提供头显急停，请使用现场急停。")
            } else {
                Text("软件急停 · 请求原位保持，不切断电源")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct PauseControls: View {
    @Environment(TeleopModel.self) private var model
    var compact = false

    var body: some View {
        Button {
            model.pauseFollow()
        } label: {
            if compact {
                Label("暂停", systemImage: "pause.fill")
            } else {
                Text(model.robotReturning ? "停止回位" : "原位暂停")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
        .disabled(!model.canPause)
        .fixedSize()
    }
}

struct CaptureHomeButton: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        let pressed = model.homeIdentity
        Button {
            if let pressed { model.captureHome(pressed) }
        } label: {
            Label("设为回位姿态", systemImage: "pin.fill")
        }
        .disabled(pressed == nil)
        .accessibilityHint("跟随中停稳双臂，保存 G1 双臂与手腕的实测关节角。不保存手指角度。")
    }
}

struct ReturnHomeButton: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        Button {
            model.pauseAndReturn()
        } label: {
            Label("回位", systemImage: "arrow.uturn.backward")
        }
        .buttonStyle(.borderedProminent)
        .tint(.blue)
        .disabled(!model.canPauseHome)
        .accessibilityHint("双臂会先停稳，再回到目标姿态。" + model.returnGuidance + "。")
    }
}

/// Inline confirmation also works in a RealityView attachment. Keep Pause
/// and Emergency Stop reachable while the operator verifies the path.
struct PresetReturnControls: View {
    @Environment(TeleopModel.self) private var model
    private struct Confirmation {
        let pose: ReturnPose
        let identity: RuntimeIdentity
    }
    @State private var confirmation: Confirmation?

    var body: some View {
        let identity = model.presetIdentity
        Group {
            if let confirmation, confirmation.identity == identity {
                let opensHands = confirmation.pose == .model
                VStack(alignment: .leading, spacing: 6) {
                    Label(opensHands ? "双臂移到胸前并张开双手。请确认手中无物，路径无障碍。"
                                     : "双臂垂放到身体两侧，不松手、不断电。请确认路径无障碍。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        Button("取消", role: .cancel) { self.confirmation = nil }
                        Button(opensHands ? "确认张手并摆位" : "确认垂臂两侧") {
                            self.confirmation = nil
                            model.pauseAndReturn(confirmation.pose, confirmed: confirmation.identity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(!model.canReturn(confirmation.pose))
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Button {
                        if let identity { confirmation = Confirmation(pose: .model, identity: identity) }
                    } label: {
                        Label(ReturnPose.model.title, systemImage: "hand.raised.fingers.spread")
                    }
                    .disabled(!model.canReturn(.model))
                    .accessibilityHint("双臂移到胸前并张开双手。需要再次确认。")
                    Button {
                        if let identity { confirmation = Confirmation(pose: .sides, identity: identity) }
                    } label: {
                        Label(ReturnPose.sides.title, systemImage: "figure.stand")
                    }
                    .disabled(!model.canReturn(.sides))
                    .accessibilityHint("双臂移到身体两侧，不松手、不断电。需要再次确认。")
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
        }
        .onChange(of: identity) { _, current in
            if current != confirmation?.identity { confirmation = nil }
        }
    }
}

struct HomeControls: View {
    var body: some View {
        HStack(spacing: 10) {
            CaptureHomeButton()
            ReturnHomeButton()
        }
        .fixedSize()
    }
}

/// Shared by the immersive panel and the setup window. A missing reading must
/// not look like an empty battery, and digit changes must not move the controls.
struct RobotBatteryIndicator: View {
    let percent: Int?

    private var symbol: String {
        guard let percent else { return "questionmark.circle" }
        return switch percent {
        case 88...: "battery.100percent"
        case 63...: "battery.75percent"
        case 38...: "battery.50percent"
        case 13...: "battery.25percent"
        default: "battery.0percent"
        }
    }

    var body: some View {
        let value = percent.map { "\($0)%" }
        let low = percent.map { $0 <= 20 } ?? false
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .frame(width: 26)
            Text("G1 电量")
            Text("100%").hidden()
                .overlay(alignment: .trailing) { Text(value ?? "—") }
                .monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(low ? Color.orange : (value == nil ? Color.secondary : Color.primary))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("G1 机器人电量")
        .accessibilityValue(Text(value ?? "未知"))
    }
}

/// An inline confirmation also works when the controls are RealityKit
/// attachments. A second tap in the original position cancels the request.
struct RuntimeRestartControl: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmation: RuntimeRestart.Identity?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.restarting && !model.stopping && confirmation == nil {
                resumeControls
            }
            restartControls
        }
        .onChange(of: model.restartIdentity) { _, current in
            if current != confirmation { confirmation = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { confirmation = nil }
        }
        .onDisappear { confirmation = nil }
    }

    @ViewBuilder private var resumeControls: some View {
        if model.resuming {
            ProgressView("等待机载状态确认")
        } else if model.emergencyStopped {
            HStack(spacing: 12) {
                if let identity = model.resumeIdentity {
                    Button("恢复待命") { Task { await model.resumeStandby(identity) } }
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .accessibilityHint("只解除这次软件急停。需重新准备双手，手动选择跟随或回位。")
                    Text("恢复不会启动动作。重新准备双手后可跟随，已持位时也可直接回位。")
                } else {
                    Text(model.robotRecording ? "请先停止录制，再恢复待命。" : "等待 PC2 确认可以恢复待命。")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var restartControls: some View {
        if model.restarting {
            ProgressView(model.restartNotice ?? "正在核对 PC2 新进程和锁定状态…")
        } else if let identity = confirmation, identity == model.restartIdentity {
            HStack(spacing: 12) {
                Button("取消", role: .cancel) { confirmation = nil }.fixedSize()
                Text("请确认整机和双臂已有独立支撑，现场已清场。重启将请求停步、结束录制，中断持位和图传，双臂可能下落。重启后保持锁定。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("确认重启", role: .destructive) {
                    confirmation = nil
                    Task { await model.confirmRestart(identity) }
                }
                .fixedSize()
            }
        } else {
            HStack(spacing: 12) {
                Button("重启 PC2 服务…") { confirmation = model.restartIdentity }
                    .fixedSize()
                    .disabled(model.restartIdentity == nil)
                Text(model.restartHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }
}

/// Shared by the native panel and its head-relative RealityKit attachment.
/// Leave pause and emergency stop available throughout inline confirmation.
private struct VisionMotionControls: View {
    @Environment(TeleopModel.self) private var model
    @State private var confirmation: VisionMotion.Confirmation?

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                if model.movement?.headFollow == true || model.awaitingHeadStart {
                    Label(model.movement?.headFollow == true ? "机器人正跟随头显移动和转向" : "正在确认跟随移动",
                          systemImage: "figure.walk.motion")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("停止跟随移动") { model.stopHeadFollow() }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                } else if let selection = confirmation,
                          model.movementConfirmation(selection.action) == selection {
                    Button("取消", role: .cancel) { confirmation = nil }
                    Text(warning(selection))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(confirmTitle(selection), role: .destructive) {
                        confirmation = nil
                        Task { await model.confirmMovement(selection) }
                    }
                    .fixedSize()
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(modeText, systemImage: "figure.stand").fontWeight(.medium)
                        if !model.showsFollowToolbar, let hint = model.movement?.selectionHint {
                            Text(hint).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if model.showsFollowToolbar && model.movement?.mode == .mobile {
                        if model.movement?.armsOnly != true {
                            Text("开启后，走动和转头会带动机器人。").font(.caption).foregroundStyle(.secondary)
                            choice(.headOn, "跟随移动…")
                        }
                    } else if model.movement?.pending != nil && model.movement?.ownsMode == true &&
                                model.movement?.extendedModes == true {
                        choice(.cancelMode, "取消切换…")
                    } else if !model.showsFollowToolbar {
                        choice(.upper, "仅上肢")
                        choice(.mobile, "站立 + 上肢")
                        if model.movement?.extendedModes == true {
                            choice(.full, "全身")
                            choice(.sport, "原厂步态")
                            choice(.off, "待命")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            if let state = model.movement, let notice = state.fingerNotice {
                Text(notice + (state.armsOnly ? "。仅跟随双臂，手指与跟随移动已禁用。" : "。请核对手部状态。"))
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.movementNotice {
                Text(notice).font(.caption)
                    .foregroundStyle(model.checkingMode ? Color.primary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .onChange(of: confirmation.flatMap { model.movementConfirmation($0.action) }) { _, current in
            if current != confirmation { confirmation = nil }
        }
    }

    private func choice(_ action: VisionMotion.Action, _ title: String) -> some View {
        let selection = model.movementConfirmation(action)
        let same = selection?.mode == action.target
        let prefix = selection?.renewsOwnership == true ? "恢复" : same && selection?.takesOwnership == true ? "接管" : ""
        return Button(prefix + title) { confirmation = selection }
            .fixedSize()
            .disabled(selection == nil)
    }

    private var modeText: String {
        guard let state = model.movement else { return "等待 PC2 提供模式状态" }
        if state.smoothing { return "关节平滑对齐中" }
        if state.switching { return state.pending.map { "切换中 · " + $0.title } ?? "切换中" }
        if !state.ready && state.ownsMode { return "初始化中 · " + state.mode.title }
        return (state.ownsMode ? "头显控制 · " : "当前模式 · ") + state.mode.title
    }

    private func confirmTitle(_ selection: VisionMotion.Confirmation) -> String {
        if selection.action == .headOn { return "确认跟随移动" }
        if selection.action == .cancelMode { return "确认取消切换" }
        if selection.action == .off { return "确认退出" }
        if selection.renewsOwnership { return "确认恢复" }
        return selection.takesOwnership ? "确认接管" : "确认切换"
    }

    private func warning(_ selection: VisionMotion.Confirmation) -> String {
        let owner = selection.renewsOwnership ? "将重新申请当前模式。" :
            selection.takesOwnership ? "控制权将从原控制端转交头显。" : ""
        switch selection.action {
        case .upper: return owner + "仅上肢。请确认机器人静止，机身和四肢有独立支撑，人员已远离。"
        case .mobile: return owner + "站立 + 上肢可能解除低层持位并主动站起。请确认双脚平稳着地，已做好防倒保护并清场。跟随移动需另行开启。"
        case .full: return owner + "全身低层控制会退出原厂平衡。请确认已可靠悬吊、四肢静止、人员远离，现场急停可用。头显仅跟随上肢。"
        case .sport: return owner + "原厂步态可能主动站起并接管全身。请确认双脚平稳着地、有防倒支撑、现场已清空。此模式不支持双臂跟随。"
        case .cancelMode: return "将取消进入「\(selection.pending?.title ?? "新模式")」。原厂控制器可能仍在切换，请保持可靠支撑并等待停稳。若已完成切换，将维持当前模式。"
        case .off: return "将退出「\(selection.mode.title)」并交还控制权，双臂可能回到接管前姿态。请确认机器人停稳且有可靠支撑、人员已远离，现场急停可用。"
        case .headOn: return "机器人将随头显平移和转向。请先站稳并面向前方，确认双方路径畅通、现场急停可用。"
        }
    }
}

struct ImmersivePanel: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        let following = model.showsFollowToolbar
        let showDetails = !following || model.followDetailsExpanded
        let recovering = model.stopping || model.emergencyStopped || model.resuming
        VStack(spacing: 8) {
            if showDetails {
                windowControls
                Divider()
                if !recovering {
                    CameraControls(compact: true)
                    Divider()
                }
            }
            if !recovering && (!following || model.movement?.mode == .mobile || model.movement?.headFollow == true || model.movement?.armsOnly == true) {
                VisionMotionControls()
            }
            if recovering {
                if model.robotRecording { recordingButton.font(.callout) }
            } else if following {
                followToolbar
                if model.showReturnPresets { PresetReturnControls().font(.callout) }
                if !showDetails && !model.robotMessage.isEmpty {
                    Text(model.robotMessage).font(.caption).foregroundStyle(.orange)
                }
                if showDetails {
                    HStack {
                        metrics
                        Spacer()
                        if model.showPauseHome { CaptureHomeButton().fixedSize() }
                    }
                    .font(.callout)
                } else if let warning = model.trackingNotice ?? model.uplinkInterruption {
                    Text(warning).font(.caption).foregroundStyle(.orange)
                }
            } else {
                robotControls
            }
            if showDetails { status }
            RuntimeRestartControl().font(.callout)
        }
        .frame(minWidth: 856, idealWidth: 856, maxWidth: 1100)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        // 系统窗口和随头附件使用同一内容高度，拒绝沿用旧的压缩高度。
        .fixedSize(horizontal: false, vertical: true)
    }

    private var recordingButton: some View {
        // Bind the action to the displayed recording state. Never invert a newer state on the server.
        let recording = model.robotRecording
        return Button {
            Task {
                if recording { await model.stopRecording() }
                else { await model.startRecording() }
            }
        } label: {
            Label(recording ? "停止录制" : "录制", systemImage: recording ? "stop.circle.fill" : "record.circle")
                .frame(minWidth: 130)
        }
        .tint(recording ? .red : nil)
        .disabled(recording ? !model.canStopRecording : !model.canStartRecording)
        .fixedSize()
    }

    private var followToolbar: some View {
        let expanded = model.followDetailsExpanded
        let row = HStack(spacing: 20) {
            PauseControls(compact: true)
            if model.showPauseHome { ReturnHomeButton() }
            recordingButton
            Divider().frame(height: 30)
            Button {
                model.followDetailsExpanded.toggle()
            } label: {
                Label(expanded ? "隐藏" : "展开", systemImage: expanded ? "chevron.down" : "chevron.up")
                    .frame(minWidth: 88)
            }
            .accessibilityHint("显示或隐藏相机、窗口、回位姿态设置和运行状态。")
        }
        .fixedSize()
        return ViewThatFits(in: .horizontal) {
            row
            row.labelStyle(.titleOnly)
        }
        .font(.body.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 60)
    }

    private var windowControls: some View {
        let row = HStack(spacing: 10) {
            SpatialControls()
            windowActions
        }
        return ViewThatFits(in: .horizontal) {
            row
            row.labelStyle(.titleOnly)
            VStack(spacing: 8) {
                HStack(spacing: 10) { SpatialControls() }
                HStack(spacing: 10) { windowActions }
            }
            .labelStyle(.titleOnly)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }

    @ViewBuilder private var windowActions: some View {
        Button {
            if model.mainWindowVisible {
                dismissWindow(id: TeleopModel.mainWindowID)
            } else {
                openWindow(id: TeleopModel.mainWindowID, value: TeleopModel.mainWindowID)
            }
        } label: {
            Label(model.mainWindowVisible ? "收起配置" : "配置", systemImage: "slider.horizontal.3")
                .frame(minWidth: 76)
        }
        .buttonStyle(.borderless)
        Spacer(minLength: 6)
        Button("退出 VR") {
            model.leavingVR = true
        }
    }

    private var robotControls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                followActions
                if model.robotRecording { recordingButton }
                Spacer(minLength: 0)
                metrics
            }
            if model.showReturnPresets { PresetReturnControls() }
        }
        .font(.callout)
    }

    private var metrics: some View {
        HStack(spacing: 10) {
            metric("动捕", String(format: "%.0f", model.handHz), "Hz")
            metric("上行", String(format: "%.0f", model.sendHz), "Hz")
            metric("图传", String(format: "%.0f", model.imageHz), "fps")
            metric("指距", String(format: "%.1f", model.fingerCm), "cm")
        }
    }

    private var followActions: some View {
        HStack(spacing: 10) {
            if model.canPause {
                if model.canStart {
                    if model.movement?.armsOnly == true {
                        Button("仅启动双臂") { model.startFollow(armsOnly: true) }
                            .buttonStyle(.borderedProminent).tint(.orange)
                            .accessibilityHint("故障手指已隔离。仅跟随双臂，不控制手指或移动。")
                    } else {
                        Button("开始跟随") { model.startFollow() }
                            .buttonStyle(.borderedProminent).tint(.green)
                    }
                    if model.showPauseHome { ReturnHomeButton() }
                }
                PauseControls()
            } else {
                Button("准备双手") { model.prepareHands() }
                    .disabled(!model.canCheckHands)
                    .accessibilityHint("检查双手追踪和机载状态。准备完成后仍需手动开始跟随。")
            }
        }
        .fixedSize()
    }

    private var status: some View {
        // 电量和提示独占状态区，不占用操作按钮所在行的宽度。
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill((model.emergencyStopped || model.robotRecording) ? Color.red : (model.robotFollowing ? Color.green : Color.secondary))
                    .frame(width: 8, height: 8)
                Text(statusLine)
                    .foregroundStyle(model.handCheckNotice == nil ? Color.primary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                RobotBatteryIndicator(percent: model.robotBatteryPercent)
            }
            if model.stopNotice != nil || (model.robotAvailable && model.supportsEmergencyStop == false) {
                StopFeedback()
            }
            if !model.robotReturning && !model.emergencyStopped {
                Text(model.captureNotice ?? model.homeLabel).foregroundStyle(.secondary)
            }
            if let notice = model.apiTakeoverNotice {
                Text(notice).foregroundStyle(.orange)
            }
            if let hint = model.returnHint {
                Text(hint).foregroundStyle(.secondary)
            }
            if let tracking = model.trackingNotice {
                Text(tracking).foregroundStyle(.orange)
            }
            if let reason = model.uplinkInterruption {
                Text(reason).foregroundStyle(.orange)
            } else if model.handCheckNotice == nil && !model.robotMessage.isEmpty && !model.robotReturning {
                Text(model.robotMessage).foregroundStyle(.secondary)
            }
            if model.viewerUnavailable {
                Label("定位不可用，窗口暂时固定，可点「找回」", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusLine: String {
        if let notice = model.handCheckNotice { return notice }
        if model.robotRecording { return "录制中 · " + model.phaseText }
        return model.phaseText
    }

    private func metric(_ title: String, _ value: String, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.body.weight(.semibold)).monospacedDigit()
                Text(unit).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(width: 61, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

#if targetEnvironment(simulator)
extension ImmersiveView {
    private func checkVRCycle() async {
        let windows = model.windows
        let expected = Set(SpatialItem.allCases)
        for _ in 0..<160 {
            guard !Task.isCancelled else { return }
            if windows.openItems == expected && screen.testRecoveryRow { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(800))
        guard !Task.isCancelled else { return }
        // Count mounted views as well as tickets, since two windows could share one ticket.
        guard windows.instances.count == expected.count, Set(windows.instances.values) == expected,
              windows.openItems == expected, screen.testRecoveryRow else {
            print("[VRCycle] FAIL", windows.cycle, windows.instances, "row", screen.testRecoveryRow)
            return
        }
        print("[VRCycle] PASS", windows.cycle, "one front, one panel, centered action row")
        if windows.cycle == 2 { await dismissImmersiveSpace() }
        else { model.leavingVR = true }
    }

    /// 仅由模拟器联调命令启用。只改变本地窗口，模拟服务不接收遥操或录制命令。
    private func runWindowCheck() async {
        func expect(_ expected: Set<SpatialItem>, _ phase: String) async -> Bool {
            for _ in 0..<120 {
                if Task.isCancelled { return false }
                if model.windows.openItems == expected {
                    print("[WindowCheck] PASS", phase)
                    return true
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            print("[WindowCheck] FAIL", phase, model.windows.openItems)
            return false
        }
        func checkPanel(_ phase: String) async -> Bool {
            for _ in 0..<60 {
                if Task.isCancelled { return false }
                if let size = screen.testPanelSize,
                   abs(size.x - WindowGeometry.panelWidth) < 0.001,
                   size.y / size.x >= 300 / Float(SpatialItem.panel.sceneSize.width) {
                    print("[WindowCheck] PASS", phase, size)
                    return true
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            print("[WindowCheck] FAIL", phase, String(describing: screen.testPanelSize))
            return false
        }
        let all = Set(SpatialItem.allCases)
        guard await expect(all, "2 native windows") else { return }
        let initialWindows = model.windows.instances
        let motionRate = model.sendRateHz
        for profile in [CameraProfile(fps: 60, quality: .detail),
                        CameraProfile(fps: 10, quality: .smooth), CameraProfile()] {
            model.cameras.profile = profile
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled, model.windows.instances == initialWindows,
                  model.sendRateHz == motionRate, model.cameras.front.status.fps > 0,
                  model.preferences.settings.cameraProfile == profile else {
                print("[WindowCheck] FAIL changing preview", profile)
                return
            }
            print("[WindowCheck] PASS preview", profile.fps, profile.quality.rawValue,
                  model.cameras.front.status.label)
        }
        guard !Task.isCancelled else { return }
        dismissWindow(id: SpatialItem.front.sceneID)
        guard await expect(all.subtracting([.front]), "close front"), !model.cameras.visible.contains(.front) else { return }
        model.cameras.visible.insert(.front)
        guard await expect(all, "show front") else { return }
        model.followingWindows = all
        guard await expect([], "follow all"), await checkPanel("panel") else { return }
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, model.cameras.visible == [.front], model.panelVisible else { return }
        model.followingWindows = []
        guard await expect(all, "native all") else { return }
        dismissWindow(id: SpatialItem.panel.sceneID)
        guard await expect(all.subtracting([.panel]), "close panel"), !model.panelVisible else { return }
        model.restoreLayout()
        guard await expect(all, "reset") else { return }
        model.followingWindows.insert(.front)
        guard await expect([.panel], "follow front") else { return }
        model.followingWindows = []
        guard await expect(all, "restore front") else { return }
        print("[WindowCheck] COMPLETE")
    }
}
#endif
