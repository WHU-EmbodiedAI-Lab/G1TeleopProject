//
//  TeleopModel.swift
//  G1Teleop
//
//  把「WebSocket 客户端 + ARKit 动捕 + 图传解码 + 机器人控制面板」缝在一起。
//
//  数据流：
//    ARKit 手骨 (≈90 Hz) ─┐
//                         ├─► 10~11 ms 定时器 ─► msgpack HAND_MOVE ─► wss://PC2:8012
//    ARKit 头显位姿 ──────┘                        CAMERA_MOVE (30 Hz)
//
//    wss://PC2:8102/v1/camera/front ─► JPEG ─► CGImage ─► 前向广角窗口
//

import Foundation
import SwiftUI
import CoreGraphics

enum DisplayMode: String, CaseIterable, Identifiable {
    case immersive
    case ego
    case passThrough

    var id: String { rawValue }

    var title: String {
        switch self {
        case .immersive: return "沉浸式"
        case .ego: return "通透 + 小窗"
        case .passThrough: return "通透"
        }
    }

    /// 对应机器人端 --display-mode
    var robotFlag: String {
        switch self {
        case .immersive: return "immersive"
        case .ego: return "ego"
        case .passThrough: return "pass-through"
        }
    }

    var showsVideo: Bool { self != .passThrough }

}

@MainActor
@Observable
final class TeleopModel {
    static let immersiveSpaceID = "teleop-immersive"
    static let mainWindowID = "main"

    @ObservationIgnored let preferences = LocalPreferences.current()
    @ObservationIgnored private var restoringPreferences = true

    // MARK: 连接参数

    // 模拟器仅连接本机。真实头显保留 G1_HOST 和可编辑地址。
    #if targetEnvironment(simulator)
    let host = "127.0.0.1"
    #else
    static let defaultHost = ProcessInfo.processInfo.environment["G1_HOST"] ?? "192.168.123.164"
    private(set) var host = TeleopModel.defaultHost
    #endif
    var initialLaunchPending = true
    private(set) var portText = ProcessInfo.processInfo.environment["G1_PORT"] ?? "8012"
    /// 设 G1_AUTOCONNECT=1 时启动即连（联调/模拟器用，省掉手点）
    let autoConnectOnLaunch = ProcessInfo.processInfo.environment["G1_AUTOCONNECT"] == "1"
    /// 设 G1_AUTO_IMMERSIVE=1 时启动即进沉浸空间；只消费一次，
    /// 否则退出沉浸空间后窗口重开会再次触发，形成「进空间↔恢复窗口」死循环
    var autoImmersivePending = ProcessInfo.processInfo.environment["G1_AUTO_IMMERSIVE"] == "1"

    // MARK: 遥操参数

    var displayMode: DisplayMode = .immersive {
        didSet {
            guard displayMode != oldValue, !restoringPreferences else { return }
            if displayMode.showsVideo != oldValue.showsVideo {
                cameras.visible = displayMode.showsVideo
                    ? ClientPreferences.visibleCameras(preferences.settings.visibleWithVideo,
                                                       available: cameras.available, defaultOn: true)
                    : []
            }
            showsSurroundings = displayMode != .immersive
            savePreferences()
        }
    }
    @ObservationIgnored let windows = NativeWindows()
    @ObservationIgnored let windowHands = WindowHands()
    var nativeCloseID = 0
    var panelVisible = true
    // The panel can move between a native window and a RealityKit attachment mid-session.
    var followDetailsExpanded = false
    var followingWindows: Set<SpatialItem> = [] { didSet { savePreferences() } }
    var visibleItems: Set<SpatialItem> {
        panelVisible ? cameras.visible.union([.panel]) : cameras.visible
    }
    var attachedItems: Set<SpatialItem> {
        viewerUnavailable ? [] : visibleItems.intersection(followingWindows)
    }
    var windowRequest: WindowRequest {
        WindowRequest(native: isImmersive && !leavingVR ? visibleItems.subtracting(attachedItems) : [], revision: layoutResetID, closeID: nativeCloseID)
    }
    var viewerUnavailable = false
    let cameras = CameraOptions()
    var showHandKeypoints = false { didSet { savePreferences() } }
    var mainWindowVisible = false
    var showsSurroundings: Bool {
        get { immersionStyle is MixedImmersionStyle }
        set {
            immersionStyle = newValue ? .mixed : .full
            savePreferences()
        }
    }
    private(set) var layoutResetID = 0

    func prepareImmersion() {
        leavingVR = false
        panelVisible = true
    }

    /// 找回不改通透、跟随或录制状态，隐藏的小窗也会一起回到面前。
    func restoreLayout() {
        preferences.resetLayout()
        panelVisible = true
        if cameras.visible.isEmpty { cameras.visible = Set(cameras.available) }
        layoutResetID &+= 1
    }

    var sendRateHz: Double = 90 { didSet { savePreferences() } }
    var sendRotations = false { didSet { savePreferences() } }
    var wristFixText: String {
        guard motionReady else { return "进入沉浸空间后自动校准" }
        return motion.calibrationIssue ?? (motion.handsFresh ? "双腕已校准" : "双腕已校准，等待有效手势")
    }

    var immersionStyle: any ImmersionStyle = .full

    // MARK: 状态

    var connectionText = "未连接"
    var isConnected = false {
        didSet { if !isConnected { loseMovementStatus(); resetFollowIntent(reason: "动捕连接断开") } }
    }
    private(set) var uplinkInterruption: String?
    var lastError: String? {
        didSet { if let lastError, lastError != oldValue { TeleopDiagnostics.record("error", lastError) } }
    }
    var isImmersive = false {
        didSet { if oldValue != isImmersive { TeleopDiagnostics.record("space", "immersive=\(isImmersive)") } }
    }
    var leavingVR = false
    var motionReady = false

    // MARK: 统计

    var sendHz: Double = 0
    /// 中指指尖到腕距离（cm），随手指张合变化
    var fingerCm: Float { motion.leftFingerCm > 0 ? motion.leftFingerCm : motion.rightFingerCm }

    var handHz: Double = 0
    var imageHz: Double { cameras.front.status.fps }
    var uplinkKBps: Double = 0

    // MARK: 机器人端启动器（PC2 上的 g1_server，端口 8099）

    var robotPortText = ProcessInfo.processInfo.environment["G1_ROBOT_PORT"] ?? "8099"
    let bonjour = G1Bonjour()
    var automaticAddress = true
    private(set) var detectionFinished = false
    private(set) var alternatives = [String]()
    private(set) var teleopPortOpen = false
    private(set) var robotVersion: String?
    private var endpointRevision = 0
    private var discoveryRunning = false
    var canSelectHost: Bool {
        !isImmersive && !isConnected && connectionText != "连接中…" && !pausePending
            && !robotFollowing && !robotReturning && !robotRecording && !followIntentActive && !restarting && !resuming
            && !stopping && !savingHome
    }
    private var panelStatus: RobotPanelStatus?
    private var statusReadIssue: String?
    private(set) var movement: VisionMotion?
    private(set) var movementNotice: String? {
        didSet { if let movementNotice, movementNotice != oldValue { TeleopDiagnostics.record("mode", movementNotice) } }
    }
    private var modeLease = VisionModeLease()
    private var modeAttempt: VisionModeAttempt?
    var checkingMode: Bool { modeAttempt != nil }
    private var movementRequest: (id: UUID, action: VisionMotion.Action)?
    var awaitingHeadStart: Bool { movementRequest?.action == .headOn }
    private var stoppingHead = false
    private var stopSequence = 0
    private var stopPressedAt: Double?
    private(set) var stopNotice: String? {
        didSet { if let stopNotice, stopNotice != oldValue { TeleopDiagnostics.record("stop", stopNotice) } }
    }
    private(set) var supportsEmergencyStop: Bool?
    var stopping: Bool { stopPressedAt != nil }
    private var homeTicket: HomeCapture?
    private var pendingHome: (ticket: HomeCapture, accepted: Int?, after: Double)?
    private var serverSavingHome = false
    private var supportsHomeCapture: Bool?
    private var loadedHomeRuntime: Int?
    private var homeStorageError = false
    private(set) var captureNotice: String? {
        didSet { if let captureNotice, captureNotice != oldValue { TeleopDiagnostics.record("home", captureNotice) } }
    }
    var savingHome: Bool { pendingHome != nil || serverSavingHome }
    var homeIdentity: RuntimeIdentity? {
        guard let ticket = homeTicket, !savingHome, controlAvailable, gate.stage == .active,
              robotFollowing, !robotReturning, !robotRecording, !recordingPending, !pausePending,
              isImmersive, isConnected, motionReady, motion.handsFresh,
              ticket.path(pressed: ticket.identity, now: now) != nil else { return nil }
        return ticket.identity
    }
    var homeLabel: String {
        if movement?.mode == .sport { return "原厂步态模式不支持双臂跟随，停稳后可在模式栏切换。" }
        if movement?.mode == .full { return "全身低层控制无自主平衡，必须保持悬吊。头显仅跟随上肢。" }
        if gate.phase == "manual" { return "手动模式下仅遥操双臂和双手，暂停后保留原模式。" }
        if savingHome { return "正在保存回位姿态…" }
        if supportsHomeCapture == false { return "旧版 PC2 不支持设置回位姿态" }
        if homeStorageError { return gate.homeCustom ? "保存失败，仍使用之前的回位姿态" : "回位姿态保存或读取失败" }
        if gate.homeCustom { return "回位目标 · 已录制姿态" }
        if gate.homeAvailable == true { return "回位目标 · 本次启动姿态" }
        if gate.homeAvailable == false { return "未设置回位姿态" }
        return "回位目标 · 等待 PC2"
    }
    private var resumeTicket: StandbyResume?
    private var pendingResume: (ticket: StandbyResume, acceptedAt: Double?)?
    var resuming: Bool { pendingResume != nil }
    var resumeIdentity: RuntimeIdentity? {
        guard let ticket = resumeTicket, !restarting, !resuming, !stopping, emergencyStopped,
              ticket.identity.endpointRevision == endpointRevision,
              ticket.path(pressed: ticket.identity, now: now) != nil,
              !followIntentActive, !recordingPending, !pausePending, !robotRecording else { return nil }
        return ticket.identity
    }
    var apiTakeoverNotice: String? {
        guard robotAvailable, panelStatus?.canTakeOverAPI(at: now) == true else { return nil }
        return "API 控制中，点「开始跟随」后由头显接管。"
    }
    private var restartTicket: RuntimeRestart?
    private var restartAttempt: RuntimeRestart.Attempt?
    private var supportsServiceRestart: Bool?
    private var serverRestarting = false
    private(set) var restartNotice: String? {
        didSet { if let restartNotice, restartNotice != oldValue { TeleopDiagnostics.record("restart", restartNotice) } }
    }
    var restarting: Bool { restartAttempt != nil }
    var emergencyStopped: Bool { robotAvailable && panelStatus?.emergencyStopped(at: now) == true }
    var trackingNotice: String? { panelStatus?.trackingNotice(at: now) }
    var returnHint: String? {
        guard showPauseHome, !canPauseHome, !gate.initializing, !pausePending else { return nil }
        if gate.homeAvailable == false {
            if showReturnPresets { return "未保存回位目标。胸前摆位和垂臂两侧可单独使用。" }
            return supportsHomeCapture == true ? "请在跟随中停稳双臂，点「设为回位姿态」。" : "本次开机未记录初始姿态，仅可原位暂停。"
        }
        if savingHome { return nil }
        if !motion.handsFresh { return "请将双手保持在头显视野内。" }
        return "等待 PC2 确认双臂可回位。"
    }
    var independentVision: Bool {
        guard robotAvailable, let panelStatus, now < panelStatus.expires else { return false }
        return panelStatus.independentVision
    }
    var restartIdentity: RuntimeRestart.Identity? {
        guard let ticket = restartTicket, !restarting, robotAvailable,
              ticket.identity.runtime.endpointRevision == endpointRevision,
              ticket.valid(at: now) else { return nil }
        if ticket.identity.service { return ticket.identity }
        guard controlAvailable,
              !robotFollowing, !robotReturning, !robotRecording, !followIntentActive,
              !recordingPending, !pausePending, returnTask == nil else { return nil }
        return ticket.identity
    }
    var restartHint: String {
        if let restartNotice { return restartNotice }
        if !robotAvailable { return "等待 PC2 连接。" }
        if serverRestarting { return "PC2 正在重启，请等待新进程。" }
        if supportsServiceRestart == false { return "旧版 PC2 仅允许初始待命时重启。更新机载服务后可在任意状态重启。" }
        if restartIdentity == nil { return "等待 PC2 返回有效的重启信息。" }
        return "会中断持位和图传，重启后保持锁定。"
    }
    private var checkedHands = false
    var robotBatteryPercent: Int? {
        guard robotAvailable else { return nil }
        return panelStatus?.batteryPercent(at: now)
    }
    var robotAvailable = false
    var robotProc = "stopped"      // stopped / starting / running / error
    var robotReady = false
    var robotRecording = false
    var rawDir = ""
    var datasetDir = ""
    var rawEpisodes = 0
    var lerobotEpisodes = 0
    /// 启动器返回的最近一条错误/提示
    var robotMessage = "" {
        didSet { if !robotMessage.isEmpty, robotMessage != oldValue { TeleopDiagnostics.record("notice", robotMessage) } }
    }
    /// 界面上给用户看的落盘位置（录制写到哪）
    var datasetPathText: String {
        datasetDir.isEmpty ? "（连接启动器后显示）" : datasetDir
    }

    // MARK: 动捕连接

    @ObservationIgnored private let client = VuerClient()
    @ObservationIgnored let motion = MotionSource()
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?

    // 统计累加器
    @ObservationIgnored private var sentCounter = 0
    @ObservationIgnored private var previousDiagnostic = ""
    @ObservationIgnored private var lastDiagnostic = 0.0
    @ObservationIgnored private var lastStreamReport = 0.0
    @ObservationIgnored private var headPackets = 0
    @ObservationIgnored private var handPackets = 0
    @ObservationIgnored private var missingHeads = 0
    @ObservationIgnored private var epochSerial = 0
    @ObservationIgnored private var lastDiagnosticEpoch: Int?
    @ObservationIgnored private var lastDiagnosticRuntime: Int?
    @ObservationIgnored private var runtimeSerial = 0
    @ObservationIgnored private var lastSentBytes = 0
    @ObservationIgnored private var lastFrames = (sent: 0, hand: 0)

    init() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        TeleopDiagnostics.record("launch", "version=\(version) build=\(build) OS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        loadPreferences()
        cameras.onSettingsChange = { [weak self] in self?.savePreferences() }
        restoringPreferences = false
        client.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle:
                TeleopDiagnostics.record("socket", "idle")
                self.isConnected = false
                self.connectionText = "未连接"
            case .connecting:
                TeleopDiagnostics.record("socket", "connecting revision=\(self.client.connectionRevision)")
                self.isConnected = false
                self.connectionText = "连接中…"
            case .connected:
                TeleopDiagnostics.record("socket", "connected revision=\(self.client.connectionRevision)")
                self.isConnected = true
                self.connectionText = "已连接"
                self.lastError = nil
            case let .failed(reason):
                TeleopDiagnostics.record("socket", "failed \(reason)")
                if self.gate.armed { self.noteInterruption(reason) }
                self.isConnected = false
                self.connectionText = "连接失败"
                self.lastError = reason
            }
        }
    }

    // MARK: 设备本地偏好

    private func loadPreferences() {
        let saved = preferences.settings
        let env = ProcessInfo.processInfo.environment
        displayMode = saved.displayMode.flatMap(DisplayMode.init(rawValue:)) ?? .immersive
        showsSurroundings = saved.surroundings ?? (displayMode != .immersive)
        showHandKeypoints = saved.handKeypoints ?? false
        followingWindows = Set((saved.following ?? []).compactMap(SpatialItem.init(rawValue:)))
        cameras.visible = ClientPreferences.visibleCameras(saved.visible, available: cameras.available,
                                                           defaultOn: displayMode.showsVideo)
        cameras.profile = saved.cameraProfile
        if let rate = saved.sendRate, [30, 60, 90].contains(rate) { sendRateHz = rate }
        sendRotations = saved.sendRotations ?? false
        #if targetEnvironment(simulator)
        if let value = env["G1_SIM_HANDS"], ["0","1"].contains(value) { showHandKeypoints = value == "1" }
        #else
        if env["G1_HOST"] == nil, let address = saved.manualHost.flatMap(ClientPreferences.host) {
            host = address
            automaticAddress = false
        }
        if env["G1_PORT"] == nil, let port = saved.videoPort, (1...65535).contains(port) {
            portText = String(port)
        }
        #endif
    }

    private func savePreferences() {
        guard !restoringPreferences else { return }
        var saved = preferences.settings
        saved.displayMode = displayMode.rawValue
        saved.surroundings = showsSurroundings
        #if targetEnvironment(simulator)
        let overridingHands = ["0", "1"].contains(ProcessInfo.processInfo.environment["G1_SIM_HANDS"] ?? "")
        if !overridingHands { saved.handKeypoints = showHandKeypoints }
        #else
        saved.handKeypoints = showHandKeypoints
        #endif
        saved.following = followingWindows.map(\.rawValue).sorted()
        if cameras.paired {
            saved.cameraProfile = cameras.profile
            saved.visible = cameras.visible.map(\.rawValue).sorted()
            if displayMode.showsVideo { saved.visibleWithVideo = saved.visible }
        }
        saved.sendRate = sendRateHz
        saved.sendRotations = sendRotations
        #if !targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if env["G1_HOST"] == nil { saved.manualHost = automaticAddress ? nil : host }
        if env["G1_PORT"] == nil, let port = ClientPreferences.port(portText) { saved.videoPort = port }
        #endif
        preferences.save(saved)
    }

    func savedPlacement(for item: SpatialItem) -> (center: SIMD3<Float>, scale: Float)? {
        preferences.placement(for: item)
    }

    func savePlacement(for item: SpatialItem, center: SIMD3<Float>, scale: Float) {
        preferences.put(item, center: center, scale: scale)
    }

    /// 公用设备可单独清除显示偏好，不触碰网络、动捕设置或运行中的机器人。
    func restoreDisplayDefaults() {
        restoringPreferences = true
        displayMode = .immersive
        showsSurroundings = false
        showHandKeypoints = false
        followingWindows = []
        cameras.visible = Set(cameras.available)
        cameras.profile = CameraProfile()
        restoreLayout()
        restoringPreferences = false
        savePreferences()
    }

    // MARK: 连接

    func connect() {
        TeleopDiagnostics.record("action", "connect endpoint=\(endpointRevision) stage=\(gate.stage) revision=\(actionRevision)")
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 8012
        lastError = nil
        client.connect(host: host, port: port)
        lastSentBytes = client.bytesSent
        startStatsLoop()
    }

    func cancelMotionConnection() {
        guard client.state == .connecting else { return }
        client.disconnect()
        statsTask?.cancel()
        statsTask = nil
    }

    func disconnect() {
        TeleopDiagnostics.record("action", "disconnect stage=\(gate.stage) revision=\(actionRevision)")
        stopTeleop()
        tickTask?.cancel(); tickTask = nil
        statsTask?.cancel(); statsTask = nil
        client.disconnect()
        isConnected = false
        connectionText = "未连接"
    }

    // MARK: 遥操启停

    @ObservationIgnored private var trackingStartup: UUID?

    func startTeleop() async {
        TeleopDiagnostics.record("action", "start capture targetHz=\(sendRateHz) stage=\(gate.stage) revision=\(actionRevision)")
        guard !motion.isRunning, trackingStartup == nil, !Task.isCancelled else { return }
        let startup = UUID()
        trackingStartup = startup
        defer { if trackingStartup == startup { trackingStartup = nil } }
        viewerUnavailable = false
        do {
            try await motion.start()
            guard trackingStartup == startup else { return }
            guard !Task.isCancelled, motion.isRunning, motion.handTrackingReady else {
                motion.stop()
                return
            }
            motionReady = true
            viewerUnavailable = !motion.worldTrackingReady
            if isConnected { lastError = nil }
            print("[G1][Teleop] 动捕已启动，开始 \(sendRateHz) Hz 上行")
        } catch {
            guard trackingStartup == startup else { return }
            motionReady = false
            guard !Task.isCancelled else { return }
            lastError = "动捕启动失败：\(error.localizedDescription)"
            print("[G1][Teleop] 动捕启动失败：\(error.localizedDescription)")
            await motion.startViewerOnly()
            if trackingStartup == startup && !Task.isCancelled { viewerUnavailable = !motion.worldTrackingReady }
            return
        }
        startTickLoop()
    }

    func stopTeleop() {
        trackingStartup = nil
        TeleopDiagnostics.record("action", "stop capture stage=\(gate.stage) revision=\(actionRevision)")
        endMovementSession()
        resetFollowIntent()
        tickTask?.cancel(); tickTask = nil
        motion.stop()
        motionReady = false
        viewerUnavailable = false
        sendHz = 0
    }

    // MARK: 发送循环

    private func startTickLoop() {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            var next = clock.now
            var tick = 0
            while !Task.isCancelled {
                let interval = Duration.nanoseconds(Int(1_000_000_000 / max(sendRateHz, 1)))
                next = next + interval
                let now = clock.now
                if next < now { next = now } // 落后就重新对齐，不做补偿性连发
                try? await clock.sleep(until: next, tolerance: .milliseconds(1))
                guard !Task.isCancelled else { return }
                await self.sendFrame(tick: tick)
                tick &+= 1
            }
        }
    }

    @ObservationIgnored private var handClock = HandPairClock()
    @ObservationIgnored private var startUplink: StartUplink?
    @ObservationIgnored private var deliveredHead = -Double.infinity
    @ObservationIgnored private var lastHeadSend: Double = -.infinity
    @ObservationIgnored private var lastReturnHeadSend: Double = -.infinity

    private func sendFrame(tick: Int) async {
        guard !Task.isCancelled else { return }
        let timestamp = CACurrentMediaTime()
        if let ticket = gate.returnHead {
            if gate.unconfirmedReturnEpoch(at: now) != nil {
                returnTimedOut()
                return
            }
            guard isConnected, isImmersive, !leavingVR, !stopping, !pausePending,
                  gate.permitsReturnHead(now: now, connection: client.connectionRevision) else {
                resetFollowIntent(reason: "回位连接或机载状态已变化")
                return
            }
            if timestamp - lastReturnHeadSend >= 1.0 / 30,
               let head = motion.headSample(at: timestamp), CACurrentMediaTime() - timestamp < 0.15 {
                lastReturnHeadSend = timestamp
                let message = VuerProtocol.cameraMove(timestampMS: Int64(timestamp * 1000), matrix: head,
                                                     returnSession: (ticket.runtime, ticket.epoch))
                guard await client.send(message) else { return }
                headPackets += 1
                sentCounter += 1
            }
            // A scoped pose alone does not refresh the old epoch. Until
            // acceptance, continue its regular camera and fresh hand pairs.
            // Losing hands cannot cancel an already accepted head-only path.
            guard gate.needsHandStream, gate.returnHead != nil, motion.handsFresh,
                  !Task.isCancelled else { return }
        }
        // During a mode handover or paused upper-body session PC2 still
        // needs live headset poses. No hand command or cached pose is sent.
        if !gate.armed && modeLease.permitsHeadOnly(movement, now: now) {
            guard isConnected, isImmersive, !leavingVR, !stopping, !emergencyStopped,
                  !pausePending, !robotFollowing, now < (panelStatus?.expires ?? -.infinity),
                  timestamp - lastHeadSend >= 1.0 / 30 else { return }
            _ = await sendCurrentHead(timestamp)
            return
        }
        guard checkHandStream() else { return }
        let leftStamp = motion.lastLeftTimestamp
        let rightStamp = motion.lastRightTimestamp
        let generation = motion.trackingGeneration
        guard handClock.take(left: leftStamp, right: rightStamp, now: timestamp),
              let left = motion.leftPoses, let right = motion.rightPoses else { return }
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        let revision = actionRevision
        let pairRevision = motion.interruptedPair
        let connection = client.connectionRevision
        let message = VuerProtocol.handMove(
            timestampMS: nowMS,
            left: left,
            right: right,
            leftState: motion.leftState,
            rightState: motion.rightState,
            sendRotations: sendRotations,
            compactHands: client.compactHands
        )
        // The pair is captured before any suspension. Do not send an
        // older hand sample after a slow camera write or intent change.
        if timestamp - lastHeadSend >= 1.0 / 30, let packet = currentHeadPacket(timestamp) {
            guard await client.send(packet), revision == actionRevision, connection == client.connectionRevision else { return }
            deliveredHead = timestamp
            headPackets += 1
        }
        guard !Task.isCancelled, revision == actionRevision, connection == client.connectionRevision,
              gate.needsHandStream, checkHandStream(),
              pairRevision == motion.interruptedPair, CACurrentMediaTime() - timestamp < 0.15 else { return }
        guard await client.send(message), revision == actionRevision, connection == client.connectionRevision else { return }
        startUplink = StartUplink(connection: connection, generation: generation,
                                  left: leftStamp, right: rightStamp, head: deliveredHead)
        sentCounter += 1
        handPackets += 1

        // 每 2 秒报一次，确认「在发」以及「手部有没有新帧」
        if tick % (Int(max(sendRateHz, 1)) * 2) == 0 {
            print("[G1][Teleop] 发送中：已发=\(sentCounter) 手部累计帧=\(motion.totalHandUpdates) "
                  + "锚点 左=\(motion.leftAnchorPresent) 右=\(motion.rightAnchorPresent)")
        }
    }

    private func currentHeadPacket(_ timestamp: Double) -> Data? {
        guard gate.needsHandStream, let head = motion.headSample(at: timestamp) else { return nil }
        let session = movement?.manualSession(revision: endpointRevision, now: now)
        if gate.phase == "manual" && session == nil { return nil }
        lastHeadSend = timestamp
        return VuerProtocol.cameraMove(timestampMS: Int64(timestamp * 1000), matrix: head, manualSession: session)
    }

    private func sendCurrentHead(_ timestamp: Double) async -> Bool {
        guard let packet = currentHeadPacket(timestamp) else { missingHeads += 1; return false }
        let sent = await client.send(packet)
        if sent { headPackets += 1 }
        return sent
    }

    // MARK: 统计

    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            var lastTick = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                let now = ContinuousClock.now
                let elapsed = lastTick.duration(to: now)
                lastTick = now
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                guard seconds > 0.05 else { continue }

                let sent = self.sentCounter - self.lastFrames.sent
                let hands = self.motion.totalHandUpdates - self.lastFrames.hand
                let bytes = self.client.bytesSent - self.lastSentBytes

                self.sendHz = Double(sent) / seconds
                self.handHz = Double(hands) / seconds
                self.uplinkKBps = Double(bytes) / seconds / 1024

                self.lastFrames = (self.sentCounter, self.motion.totalHandUpdates)
                self.lastSentBytes = self.client.bytesSent
                if self.now - self.lastStreamReport >= 2 && self.isImmersive {
                    let rate = String(format: "%.1f", self.uplinkKBps)
                    TeleopDiagnostics.record("stream", "stage=\(self.gate.stage) ws=\(self.isConnected) compact=\(self.client.compactHands) headTotal=\(self.headPackets) handTotal=\(self.handPackets) missedHeadTotal=\(self.missingHeads) left=\(self.motion.leftAnchorPresent) right=\(self.motion.rightAnchorPresent) generation=\(self.motion.trackingGeneration) fresh=\(self.motion.handsFresh) world=\(self.motion.worldTrackingReady) handHz=\(Int(self.handHz)) sentHz=\(Int(self.sendHz)) KBps=\(rate)")
                    self.lastStreamReport = self.now
                }
            }
        }
    }

    // MARK: 机器人端启动器（8099）

    @ObservationIgnored private var robotPollTask: Task<Void, Never>?
    @ObservationIgnored private var statusReads = RobotStatusReads()

    // The settings window and the immersive space share one timer. Keep observing
    // active operations even while switching between them, but skip idle traffic.
    private var needsRobotStatus: Bool {
        mainWindowVisible || isImmersive || followIntentActive || robotFollowing || robotReturning ||
        robotRecording || recordingPending || pausePending || restarting || resuming || stopping || savingHome
    }

    private var robotClient: RobotClient {
        RobotClient(host: host, port: Int(robotPortText.trimmingCharacters(in: .whitespaces)) ?? 8099)
    }

    /// 状态轮询不产生任何控制命令。
    func startRobotPolling() {
        guard robotPollTask == nil else { return }
        robotPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.needsRobotStatus && self.statusReads.endpoint != self.endpointRevision {
                    await self.refreshRobot()
                }
                // Confirm the new generation promptly even during a slow POST.
                let waitingForLease = self.modeLease.awaitingGrant(now: self.now)
                try? await Task.sleep(nanoseconds: waitingForLease ? 60_000_000 : 180_000_000)
            }
        }
    }

    func refreshRobot() async {
        let revision = endpointRevision
        let serial = statusReads.begin(revision)
        defer { statusReads.finish(serial) }
        let startedAt = now
        let address = robotClient
        let known = powerPeer?.matches(address, revision: revision, now: startedAt) == true
        var snap: RobotSnapshot?
        var issue: String?
        do { snap = try await address.readState(power: known ? VisionPower.read() : nil) }
        catch RobotClient.AccessError.forbidden { issue = RobotClient.deniedMessage }
        catch is DecodingError { issue = "PC2 状态格式不完整，请检查头显和机载版本" }
        catch { issue = "请检查 PC2 状态连接和头显网络" }
        guard revision == endpointRevision, statusReads.current(serial),
              !Task.isCancelled else { return }
        statusReadIssue = issue
        detectionFinished = true
        if let requested = stopPressedAt, now - requested > 1.6 {
            stopPressedAt = nil
            stopNotice = "未确认急停，请立即核对现场并按现场停机流程处置。"
        }
        if let capture = pendingHome, now - capture.after > 3 {
            pendingHome = nil
            captureNotice = "未确认本次保存，请核对 PC2 的回位目标。"
        }
        if let acceptedAt = pendingResume?.acceptedAt, now - acceptedAt >= 2 {
            pendingResume = nil
            robotMessage = "未确认恢复待命，请核对机载状态。没有重试。"
        }
        if restartAttempt?.expired(at: now) == true {
            restartAttempt = nil
            restartNotice = "60 秒内未确认重启结果，请核对机载服务。没有重试。"
        }
        guard let snap else {
            if previousDiagnostic != "offline" {
                TeleopDiagnostics.record("state", "PC2 unavailable endpoint=\(revision)")
                previousDiagnostic = "offline"
            }
            powerPeer = nil
            panelStatus = nil
            loseMovementStatus()
            homeTicket = nil
            serverSavingHome = false
            resumeTicket = nil
            restartTicket = nil
            resetFollowIntent(reason: "PC2 状态读取失败")
            gate = VisionGate()
            robotRecording = false
            robotAvailable = false
            robotReady = false
            teleopPortOpen = false
            #if !targetEnvironment(simulator)
            await discoverAlternatives()
            #endif
            return
        }
        alternatives.removeAll()
        robotAvailable = true
        powerPeer = VisionPowerPeer(address, revision: revision, status: snap,
                                    startedAt: startedAt, now: now)
        apply(snap, startedAt: startedAt)
    }

    #if !targetEnvironment(simulator)
    /// 只读检查 G1 的 Bonjour 公告和已知地址，绝不在当前会话中切换机器人。
    private func discoverAlternatives() async {
        guard automaticAddress, canSelectHost, !discoveryRunning else { return }
        let revision = endpointRevision
        let targets = ([Self.defaultHost] + bonjour.candidates.filter { $0 != Self.defaultHost })
            .filter { $0 != host }.prefix(6)
        guard !targets.isEmpty else { alternatives = []; return }
        discoveryRunning = true
        defer { discoveryRunning = false }
        let matches = await withTaskGroup(of: (String, RobotSnapshot)?.self) { group in
            for ip in targets {
                group.addTask {
                    let client = RobotClient(host: ip, port: 8099)
                    guard await client.health(), let result = await client.state(), !result.monitorOnly else { return nil }
                    return (ip, result)
                }
            }
            var found = [(String, RobotSnapshot)]()
            for await match in group { if let match { found.append(match) } }
            return found
        }
        guard revision == endpointRevision, !Task.isCancelled, !robotAvailable, automaticAddress, canSelectHost else { return }
        if matches.count == 1, let (ip, _) = matches.first {
            chooseHost(ip, automatic: true)
            detectionFinished = true
        } else {
            alternatives = matches.map { $0.0 }.sorted()
        }
    }

    func chooseHost(_ address: String, automatic: Bool, videoPort: String? = nil) {
        guard canSelectHost, let next = ClientPreferences.host(address) else { return }
        if let videoPort {
            guard let port = ClientPreferences.port(videoPort) else { return }
            portText = String(port)
        }
        endpointRevision &+= 1
        statusReadIssue = nil
        automaticAddress = automatic
        host = next
        if automatic { portText = "8012"; robotPortText = "8099" }
        savePreferences()
        detectionFinished = false
        robotAvailable = false
        robotReady = false
        robotVersion = nil
        teleopPortOpen = false
        robotProc = "stopped"
        powerPeer = nil
        panelStatus = nil
        endMovementSession()
        homeTicket = nil
        captureNotice = nil
        stopNotice = nil
        supportsEmergencyStop = nil
        supportsHomeCapture = nil
        homeStorageError = false
        loadedHomeRuntime = nil
        resumeTicket = nil
        restartTicket = nil
        supportsServiceRestart = nil
        serverRestarting = false
        restartNotice = nil
        resetFollowIntent()
        uplinkInterruption = nil
        gate = VisionGate()
        robotRecording = false
        robotMessage = ""
        rawDir = ""
        datasetDir = ""
        rawEpisodes = 0
        lerobotEpisodes = 0
        lastError = nil
        alternatives = []
    }
    #endif

    @ObservationIgnored private var powerPeer: VisionPowerPeer?
    private var gate = VisionGate()
    private var startTask: Task<Void, Never>?
    private var returnTask: Task<Void, Never>?
    private var returnReplyMissing = false
    private var expiryTask: Task<Void, Never>?
    private var pausePending = false
    private var recordingPending = false
    private var actionRevision = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var followIntentActive: Bool { gate.armed || startTask != nil }
    var controlAvailable: Bool { !stopping && !restarting && !resuming && robotAvailable && gate.available(now) }
    var canStopRecording: Bool {
        guard robotAvailable, robotRecording, !recordingPending, let panelStatus else { return false }
        return now < panelStatus.expires
    }
    var robotFollowing: Bool { robotAvailable && gate.following(now) }
    var showsFollowToolbar: Bool {
        robotAvailable && gate.showsFollowToolbar(now) && !pausePending && !stopping && !emergencyStopped && !resuming
    }
    var robotReturning: Bool { gate.returnRequested || (robotAvailable && gate.returning(now)) }
    var returnGuidance: String { gate.supportsReturnHead ? "请保持佩戴并留在沉浸空间" : "请保持双手可见" }
    var canPause: Bool { !pausePending && (gate.armed || robotFollowing || robotReturning) }
    var showPauseHome: Bool { (gate.stage == .active || gate.stage == .prepared) && gate.supportsReturn && !robotRecording }
    var canPauseHome: Bool { canReturn(.home) }
    var showReturnPresets: Bool { showPauseHome && gate.supportsPresets }
    var presetIdentity: RuntimeIdentity? {
        guard showReturnPresets else { return nil }
        return gate.returnIdentity(endpoint: endpointRevision)
    }
    func canReturn(_ pose: ReturnPose) -> Bool {
        canPause && gate.canReturn(now, pose: pose) && !savingHome && !stopping && !robotRecording &&
        !recordingPending && isImmersive && !leavingVR && motionReady && isConnected && motion.handsFresh &&
        (pose == .home || presetIdentity != nil)
    }
    var canStartRecording: Bool {
        controlAvailable && !savingHome && robotFollowing && gate.stage == .active && !gate.initializing &&
        !robotRecording && !recordingPending && !pausePending
    }
    // The local check may explain a blocked request. It does not arm the
    // stream or queue a start for when permission is eventually granted.
    var canCheckHands: Bool {
        movementRequest == nil && modeAttempt == nil && isImmersive && !stopping && !restarting &&
        !resuming && !emergencyStopped && !followIntentActive && !robotFollowing && !robotReturning && !pausePending
    }
    private var preparationIssue: String? {
        guard robotAvailable, let panelStatus else { return statusReadIssue ?? "请检查 PC2 状态连接和头显网络" }
        if isImmersive, motionReady, !motion.worldTrackingReady { return "头姿追踪未就绪，请检查世界感知权限并重新进入沉浸空间" }
        if isImmersive, !motionReady, let issue = motion.startFailure { return issue }
        if isImmersive, teleopPortOpen, !isConnected {
            return connectionText == "连接中…" ? "动捕正在连接" : "动捕连接已断开，点「准备双手」重连"
        }
        if let reason = panelStatus.reason(at: now) { return reason }
        if gate.phase == "manual", movement?.manualSession(revision: endpointRevision, now: now) == nil {
            return "PC2 未提供完整的手动会话，无法绑定头姿。请核对机载版本。"
        }
        if !controlAvailable { return "等待 PC2 确认跟随条件" }
        if let movement, movement.ownsMode && !modeLease.hasActiveLease && !movement.switching {
            return "本机头姿上行已停，请在模式栏确认恢复「\(movement.mode.title)」后再准备"
        }
        if robotRecording { return "录制中，暂不能准备双手" }
        if !isImmersive { return "请进入沉浸界面准备双手" }
        if !motionReady { return "手部追踪未就绪，请检查动捕权限" }
        return motion.calibrationIssue
    }
    var handCheckNotice: String? {
        guard checkedHands && canCheckHands else { return nil }
        if let issue = preparationIssue {
            if motionReady && motion.handsFresh { return "本地双手可见 · " + issue }
            return issue
        }
        return motion.handsFresh ? "条件已恢复，请再点「准备双手」" : "请将双手放在头显可见范围"
    }
    var canPrepare: Bool {
        isConnected && isImmersive && motionReady && motion.worldTrackingReady && controlAvailable &&
        !robotFollowing && !robotReturning && !robotRecording && !followIntentActive && !pausePending
    }
    var canStart: Bool {
        motion.handsFresh && motion.worldTrackingReady && gate.startable(now) && controlAvailable &&
        !robotFollowing && !robotRecording && !pausePending
    }
    var phaseText: String {
        if stopping { return "已停止本机上行，正在核实 PC2 急停状态" }
        if resuming { return "正在核实 PC2 待命状态" }
        if emergencyStopped { return panelStatus?.reason(at: now) ?? "已急停" }
        if restarting { return "正在等待 PC2 重启并确认新进程已锁定" }
        if pausePending { return "正在请求原位暂停" }
        if gate.stage == .requestingReturn {
            let pose = gate.requestedPose?.title ?? "回位"
            return pose + (returnReplyMissing ? "状态核对中，" : "请求待确认，") + returnGuidance
        }
        if robotReturning {
            if gate.stage != .returning { return "机载端报告回位中，请核实或停止回位" }
            let pose = gate.requestedPose?.title ?? "回位"
            return (gate.returnState == "settling" ? "正在原位停稳，" : "正在" + pose + "，") + returnGuidance
        }
        if !controlAvailable { return preparationIssue ?? "等待 PC2 确认跟随条件" }
        if robotFollowing && gate.initializing { return "PC2 正在初始化，保持双手可见" }
        if robotFollowing {
            if gate.stage != .active { return "PC2 报告跟随，请核实机器人状态" }
            if gate.phase == "manual" && movement?.targetFresh == false {
                return "PC2 已接受跟随，等待新的双臂目标，请保持头部和双手可追踪"
            }
            if gate.phase == "manual" { return movement?.armsOnly == true ? "仅双臂跟随中，手指与跟随移动已禁用" : "上肢跟随中" }
            if supportsHomeCapture == true && !robotRecording && !savingHome && homeIdentity == nil {
                return "头显跟随中 · 设为回位姿态前请停稳双臂"
            }
            return "头显跟随中"
        }
        if gate.stage == .requesting { return "等待 PC2 确认，超时不会重试" }
        if gate.stage == .prepared {
            if !motion.worldTrackingReady { return "头姿追踪不可用，请检查世界感知权限" }
            if !gate.startable(now) { return "等待 PC2 收到双手数据" }
            if movement?.armsOnly == true { return "双腕已准备，仅跟随双臂，不控制手指或移动" }
            return ReturnPose.allCases.contains(where: canReturn) ? "双手已准备，可开始跟随或回位" : "双手已准备，请手动开始跟随"
        }
        if let issue = preparationIssue { return issue }
        return motion.handsFresh ? "双手可见，请点「准备双手」" : "等待双手进入头显视野"
    }

    private func noteInterruption(_ reason: String) {
        TeleopDiagnostics.record("interrupt", reason)
        guard uplinkInterruption == nil else { return }
        let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
        uplinkInterruption = "\(time) 上行已停 · \(reason)"
    }

    func resetFollowIntent(reason: String? = nil) {
        if followIntentActive || gate.returnRequested {
            TeleopDiagnostics.record("reset", "stage=\(gate.stage) reason=\(reason ?? "-")")
        }
        followDetailsExpanded = false
        checkedHands = false
        if gate.armed, let reason { noteInterruption(reason) }
        actionRevision &+= 1
        startUplink = nil
        deliveredHead = -.infinity
        startTask?.cancel()
        startTask = nil
        returnTask?.cancel()
        returnTask = nil
        gate.reset()
    }

    private func checkHandStream() -> Bool {
        guard gate.armed else { return false }
        if gate.unconfirmedReturnEpoch(at: now) != nil {
            returnTimedOut()
            return false
        }
        if isConnected, isImmersive, motion.waitingForPair,
           gate.canWaitForHands(now: now, generation: motion.trackingGeneration) {
            return false
        }
        guard gate.permitFrames(now: now, hands: motion.handsFresh && isConnected && isImmersive,
                                generation: motion.trackingGeneration) else {
            let reason: String
            if !isConnected { reason = "动捕连接断开" }
            else if !isImmersive { reason = "已离开沉浸空间" }
            else if let issue = motion.trackingIssue { reason = issue }
            else if !gate.available(now) { reason = "PC2 状态已过期" }
            else { reason = "控制请求确认超时" }
            noteInterruption(reason)
            resetFollowIntent()
            robotMessage = "手部上行已停，请核实双臂持位。恢复后需重新准备。"
            return false
        }
        return true
    }

    func prepareHands() {
        defer { diagnoseIntent("prepare") }
        TeleopDiagnostics.record("action", "prepare hands allowed=\(canCheckHands) stage=\(gate.stage) revision=\(actionRevision)")
        guard canCheckHands else { return }
        movementNotice = nil
        if !isConnected && connectionText != "连接中…" && robotAvailable && teleopPortOpen &&
            now < (panelStatus?.expires ?? -.infinity) && !robotRecording {
            // Restore the transport only. A separate fresh press is required
            // after opening the socket, even if both hands are already visible.
            reconnect()
            checkedHands = true
            return
        }
        guard canPrepare, preparationIssue == nil, motion.handsFresh,
              gate.prepare(now: now, generation: motion.trackingGeneration) else {
            checkedHands = true
            return
        }
        checkedHands = false
        restartNotice = nil
        motion.clearAnchorIssue()
        captureNotice = nil
        uplinkInterruption = nil
        robotMessage = ""
    }

    // Keep the confirmation bound to the displayed PC2 generation.
    // A stale confirmation never waits for readiness or retries.
    func movementConfirmation(_ action: VisionMotion.Action) -> VisionMotion.Confirmation? {
        guard movementRequest == nil, !stoppingHead, !stopping, !resuming, !restarting, !savingHome,
              !recordingPending, !pausePending, !robotReturning, !leavingVR, isImmersive,
              isConnected, motionReady, motion.worldTrackingReady else { return nil }
        if action == .cancelMode {
            guard modeAttempt?.cancelling == nil, modeLease.canCancel(movement, now: now) else { return nil }
        } else if modeAttempt != nil { return nil }
        if action == .headOn {
            guard showsFollowToolbar, motion.handsFresh else { return nil }
        } else if !gate.allowsModeSelection || startTask != nil || robotRecording || robotFollowing {
            return nil
        }
        return movement?.confirmation(action, now: now, renewOwned: !modeLease.hasActiveLease)
    }

    func confirmMovement(_ selection: VisionMotion.Confirmation) async {
        defer { diagnoseIntent("mode") }
        TeleopDiagnostics.record("action", "mode \(selection.action.rawValue) stage=\(gate.stage) revision=\(actionRevision)")
        guard !Task.isCancelled, movementConfirmation(selection.action) == selection else { return }
        if selection.action != .headOn && gate.stage == .prepared {
            // Revoke local hand streaming before any suspension. No pause,
            // start or recording command is emitted during the handover.
            resetFollowIntent()
        }
        let id = UUID()
        let revision = actionRevision
        let connection = client.connectionRevision
        let address = robotClient
        movementRequest = (id, selection.action)
        movementNotice = nil
        defer { if movementRequest?.id == id { movementRequest = nil } }
        let pressed = CACurrentMediaTime()
        if selection.action != .headOn {
            // Establish the initial pose only after the explicit confirmation.
            guard await sendCurrentHead(pressed), await client.confirmPoseDelivery(),
                  CACurrentMediaTime() - pressed < 0.15 else {
                TeleopDiagnostics.record("delivery", "mode timeout elapsedMs=\(Int((CACurrentMediaTime() - pressed) * 1000)) missedHeadTotal=\(missingHeads)")
                if movementRequest?.id == id { movementNotice = "未能及时确认头姿上行，未申请切换。请检查追踪和网络。" }
                return
            }
        }
        if selection.action != .headOn {
            TeleopDiagnostics.record("delivery", "mode pong=true elapsedMs=\(Int((CACurrentMediaTime() - pressed) * 1000))")
        }
        guard movementRequest?.id == id, !Task.isCancelled, revision == actionRevision, isImmersive, !leavingVR,
              !stopping, !emergencyStopped, isConnected, connection == client.connectionRevision,
              !pausePending, !recordingPending, !resuming, !restarting, !savingHome, !robotReturning,
              let latest = movement, latest.path(selection, now: now) != nil else {
            if movementRequest?.id == id { movementNotice = "头显或机载状态已变化，未提交请求。请重新核对。" }
            return
        }
        let previousAttempt = modeAttempt
        if selection.action == .cancelMode && !modeLease.canCancel(latest, now: now) { return }
        if selection.action == .headOn {
            guard checkHandStream(), motion.headSample(at: pressed) != nil else { return }
            statusReads.invalidate()
        } else {
            guard !followIntentActive, !robotRecording, !robotFollowing, gate.allowsModeSelection else { return }
            // A pre-POST status read (including a late failure) cannot
            // confirm the new owner or revoke a newly requested lease.
            statusReads.invalidate()
            let sentAt = now
            modeAttempt = VisionModeAttempt(selection, now: sentAt)
            modeLease.request(selection, now: sentAt)
            movementNotice = selection.action == .cancelMode ? "已请求取消切换，正在核对 PC2 状态。" :
                "正在核对 PC2 的模式切换结果。"
        }
        let reply = await address.setMotion(latest, confirmed: selection)
        TeleopDiagnostics.record("mode", "command=\(selection.action.rawValue) accepted=\(reply?.ok == true) reason=\(TeleopDiagnostics.code(reply?.reason)) elapsedMs=\(Int((CACurrentMediaTime() - pressed) * 1000))")
        guard movementRequest?.id == id, selection.action != .headOn || revision == actionRevision else { return }
        if selection.action == .headOn && reply?.ok == nil {
            // A lost reply could mean that walking has already been enabled.
            stopHeadFollow()
            return
        }
        // A concurrent poll may already have confirmed the outcome. Never
        // replace that result with an HTTP acceptance or missing reply.
        if let refusal = reply?.movementRejection, selection.action == .headOn || modeAttempt != nil {
            modeLease.cancelRequest()
            // A refused cancel cannot revoke a still-live entry or change
            // its deadline. No fallback exit or second cancellation is sent.
            modeAttempt = selection.action == .cancelMode ? previousAttempt : nil
            movementNotice = refusal
        }
        await refreshRobot()
    }

    private func checkModeOutcome(_ snap: RobotSnapshot, panel: RobotPanelStatus, startedAt: Double) {
        guard var attempt = modeAttempt else { return }
        let outcome = attempt.observe(snap, panel: panel, state: movement, revision: endpointRevision,
                                      pollStarted: startedAt, now: now)
        switch outcome {
        case .waiting: return
        case .entering(let progress):
            modeAttempt = attempt
            if attempt.target == .off || modeLease.hasActiveLease { movementNotice = progress }
            else { movementNotice = "头姿上行已停，等待 PC2 报告本次切换结果。" }
            return
        case .completed:
            // The mode label itself now names the confirmed headset owner
            // and mode. Never restart a stream that was already revoked.
            movementNotice = attempt.target == .off || modeLease.permitsHeadOnly(movement, now: now) ? nil :
                "PC2 已切换，但本机头姿上行已停。请核对控制权。"
            TeleopDiagnostics.record("mode", "confirmed=\(attempt.target.rawValue) lease=\(modeLease.hasActiveLease)")
        case .interrupted(let reason):
            movementNotice = attempt.cancelling == nil ? "切换至「\(attempt.target.title)」已中止。\(reason)" : reason
        case .unknown:
            movementNotice = "未确认「\(attempt.target.title)」切换结果，请核对当前控制权和机载状态。"
        }
        modeLease.cancelRequest()
        modeAttempt = nil
    }

    func stopHeadFollow() {
        TeleopDiagnostics.record("action", "stop head follow stage=\(gate.stage) revision=\(actionRevision)")
        guard !stoppingHead else { return }
        stoppingHead = true
        movementRequest = nil
        movementNotice = "已请求停止移动，请核实机器人停稳。"
        let address = robotClient
        let endpoint = endpointRevision
        Task(priority: .high) { @MainActor [weak self] in
            let reply = await address.stopHeadFollow()
            guard let self, self.endpointRevision == endpoint, self.stoppingHead else { return }
            await self.refreshRobot()
            guard self.stoppingHead else { return }
            self.stoppingHead = false
            if reply?.ok == true && self.movement?.headFollow == false {
                self.movementNotice = nil
            } else {
                self.movementNotice = "停步未确认，已请求暂停跟随。请核对现场，必要时急停。"
                self.pauseFollow()
            }
        }
    }

    // A missing poll revokes streaming. Keep the read-only result check
    // separate: a later poll may still explain why PC2 exited the handoff.
    private func loseMovementStatus(expired: Bool = false) {
        if modeLease.hasActiveLease && modeAttempt == nil {
            movementNotice = "头姿上行已停，请核对机载模式和控制权。"
        }
        if expired { modeLease.expireStatus(now: now) }
        else { modeLease = VisionModeLease() }
        movement = nil
        stoppingHead = false
        if let attempt = modeAttempt {
            if attempt.expired(at: now) {
                modeAttempt = nil
                movementNotice = "未确认「\(attempt.target.title)」切换结果，请核对当前控制权和机载状态。"
            } else if modeLease.awaitingGrant(now: now) {
                movementNotice = "等待 PC2 确认新会话，旧头姿上行已停。"
            } else {
                movementNotice = attempt.target == .off ? "正在等待 PC2 确认待命状态。" :
                    "头姿上行已停，等待 PC2 报告本次切换结果。"
            }
        } else {
            movementRequest = nil
        }
    }

    func endMovementSession() {
        modeAttempt = nil
        loseMovementStatus()
        movementNotice = nil
    }

    // Only an explicit button press can create a start request. No wait for
    // tracking, reconnection, or background retries. Polls only observe state.
    func startFollow(armsOnly: Bool = false) {
        defer { diagnoseIntent("start") }
        TeleopDiagnostics.record("action", "start follow armsOnly=\(armsOnly) allowed=\(canStart) stage=\(gate.stage) revision=\(actionRevision)")
        let pressed = now
        let connection = client.connectionRevision
        let generation = motion.trackingGeneration
        guard canStart, startTask == nil, checkHandStream(),
              let command = gate.requestOnce(now: pressed, hands: motion.handsFresh,
                                             generation: generation, confirmArmsOnly: armsOnly) else { return }
        followDetailsExpanded = false
        let revision = actionRevision
        let address = robotClient
        let manual = gate.phase == "manual"
        let ticketDeadline = gate.supervisorFreshUntil - 0.25
        let sent = startUplink
        statusReads.invalidate()
        startTask = Task { @MainActor [weak self] in
            guard let self, revision == self.actionRevision, !Task.isCancelled else { return }
            // Bind the ping to a pair actually sent *before* it. Hand samples
            // arriving during the ping cannot authorize this button press.
            if manual {
                let delivered = await self.client.confirmPoseDelivery()
                TeleopDiagnostics.record("delivery", "start pong=\(delivered) elapsedMs=\(Int((self.now - pressed) * 1000)) headTotal=\(self.headPackets) handTotal=\(self.handPackets)")
                guard !Task.isCancelled, revision == self.actionRevision else { return }
                guard delivered, sent?.valid(now: CACurrentMediaTime(), connection: connection,
                                             generation: generation) == true else {
                    self.resetFollowIntent(reason: "未在 150 毫秒内确认头姿和双手送达，请重新准备双手")
                    return
                }
            }
            guard self.now - pressed < 0.10, self.client.connectionRevision == connection,
                  self.motion.worldTrackingReady, self.checkHandStream(),
                  self.gate.canSendStart(now: self.now, ticketDeadline: ticketDeadline),
                  !self.robotRecording, !self.pausePending, !self.leavingVR else {
                self.resetFollowIntent(reason: "开始请求未及时发出或追踪状态已变化")
                return
            }
            let response = await address.command(command)
            guard !Task.isCancelled, revision == self.actionRevision else { return }
            self.startTask = nil
            if self.gate.stage == .requesting {
                if let refusal = response?.movementRejection, response?.msg != "机载端未确认请求" {
                    self.resetFollowIntent(reason: refusal)
                    self.robotMessage = refusal
                } else if response?.ok != true {
                    self.robotMessage = "未收到开始回执，正在核对 PC2 跟随状态。不会重发。"
                }
            }
            await self.refreshRobot()
            if self.gate.stage == .active { self.robotMessage = "" }
        }
    }

    // This POST uses a separate session. It does not wait for a recent tracking
    // pair, a controller lease, a dataset command or a running return.
    func emergencyStop() {
        TeleopDiagnostics.record("action", "emergency stop stage=\(gate.stage) revision=\(actionRevision)")
        if isImmersive { panelVisible = true }
        let address = robotClient
        let endpoint = endpointRevision
        endMovementSession()
        stopSequence &+= 1
        let sequence = stopSequence
        resetFollowIntent()
        gate = VisionGate()
        pendingResume = nil
        resumeTicket = nil
        restartTicket = nil
        homeTicket = nil
        pendingHome = nil
        captureNotice = nil
        uplinkInterruption = nil
        robotMessage = ""
        stopPressedAt = now
        stopNotice = "正在发送急停，运动意图已清除。"
        Task(priority: .high) { @MainActor [weak self] in
            let reply = await address.emergencyStop()
            TeleopDiagnostics.record("stop", "ack=\(reply?.ok.map(String.init) ?? "missing")")
            guard let self, self.endpointRevision == endpoint,
                  self.stopSequence == sequence, self.stopping else { return }
            self.stopNotice = reply?.ok == true
                ? "PC2 已接收急停，等待锁定状态。"
                : "未收到急停确认，请立即核对现场。"
            await self.refreshRobot()
        }
    }

    // A successful HTTP response acknowledges acceptance only. The durable
    // revision must then be observed in the same PC2 runtime.
    func captureHome(_ pressed: RuntimeIdentity) {
        TeleopDiagnostics.record("action", "save home stage=\(gate.stage) revision=\(actionRevision)")
        guard homeIdentity == pressed, let ticket = homeTicket else { return }
        let address = robotClient
        pendingHome = (ticket, nil, now)
        captureNotice = nil
        Task { @MainActor [weak self] in
            guard let self, self.pendingHome?.ticket == ticket else { return }
            let response = await address.captureHome(ticket, pressed: pressed)
            guard self.pendingHome?.ticket == ticket else { return }
            if response?.ok == true, let revision = response?.homeRevision, revision > ticket.previousRevision {
                self.pendingHome = (ticket, revision, self.now)
            } else {
                self.pendingHome = nil
                self.captureNotice = response?.ok == false
                    ? "PC2 未接受姿态，请保持双臂静止。"
                    : "未确认本次保存，请核对 PC2 的回位目标。"
            }
            await self.refreshRobot()
        }
    }

    // A fresh pair is required at the button press. Once submitted, a
    // compatible server accepts only the scoped, live headset stream.
    func pauseAndReturn(_ pose: ReturnPose = .home, confirmed: RuntimeIdentity? = nil) {
        TeleopDiagnostics.record("action", "return \(pose.rawValue) stage=\(gate.stage) revision=\(actionRevision)")
        let pressed = now
        guard returnTask == nil, !robotReturning, !pausePending else { return }
        guard canReturn(pose), pose == .home || confirmed == presetIdentity else {
            robotMessage = pose.title + "未发出，请核对追踪和机载状态。"
            return
        }
        let revision = actionRevision
        let address = robotClient
        let connection = client.connectionRevision
        let generation = motion.trackingGeneration
        let identity = gate.returnIdentity(endpoint: endpointRevision)
        returnTask = Task { @MainActor [weak self] in
            guard let self, revision == self.actionRevision, !Task.isCancelled else { return }
            // Reserve once, immediately before submission. A tap that loses
            // eligibility must not turn into an unrelated CMD_PAUSE.
            let t = self.now
            guard t - pressed < 0.10, self.canReturn(pose),
                  identity == self.gate.returnIdentity(endpoint: self.endpointRevision),
                  self.client.connectionRevision == connection, self.motion.trackingGeneration == generation,
                  let command = self.gate.requestReturnOnce(now: t, hands: self.motion.handsFresh,
                                                            generation: generation, pose: pose),
                  self.gate.beginReturnUpload(now: t, connection: connection) else {
                self.returnTask = nil
                self.robotMessage = pose.title + "未发出，追踪或机载状态已变化。"
                return
            }
            self.startTask?.cancel()
            self.startTask = nil
            self.returnReplyMissing = false
            self.lastReturnHeadSend = -.infinity
            self.robotMessage = ""
            // An outstanding poll started before the press cannot confirm
            // this request. Do not let a late response replace the new epoch.
            self.statusReads.invalidate()
            let response = await address.command(command)
            guard !Task.isCancelled, revision == self.actionRevision else { return }
            self.returnTask = nil
            if self.gate.stage == .requestingReturn {
                if response?.ok == true {
                    self.gate.acknowledgeReturn()
                } else if response?.ok == false, response?.msg != "机载端未确认请求",
                          self.gate.declineReturn(now: self.now, hands: self.motion.handsFresh,
                                                  generation: self.motion.trackingGeneration) {
                    let message = response?.msg
                    let detail = message == "unavailable" ? "请核对持位、追踪和录制状态。" : (message ?? "")
                    self.robotMessage = "PC2 未接受" + pose.title + "。" + detail
                } else {
                    self.returnReplyMissing = true
                }
            }
            // Never resend a movement command or issue a fallback pause.
            await self.refreshRobot()
        }
    }

    private func returnTimedOut() {
        resetFollowIntent(reason: "回位确认超时")
        robotMessage = "回位未获确认，已停止上行。请核实双臂持位。"
    }

    func pauseFollow(explanation: String? = nil) {
        TeleopDiagnostics.record("action", "pause stage=\(gate.stage) revision=\(actionRevision)")
        guard canPause else { return }
        let send = robotReturning || (controlAvailable && (gate.stage == .requesting || robotFollowing))
        resetFollowIntent()
        robotMessage = explanation.map { $0 + "已请求原位暂停，请核实持位。" } ?? "手部上行已停，请核实双臂持位"
        guard send else { return }
        pausePending = true
        let address = robotClient
        Task { @MainActor [weak self] in
            let response = await address.command(.pause)
            self?.pausePending = false
            if response?.ok != true { self?.robotMessage = (explanation ?? "") + "暂停请求未获确认，请核实机器人状态" }
        }
    }

    // Reconnecting the uplink alone never authorizes hand data or control.
    func reconnect() {
        TeleopDiagnostics.record("action", "reconnect stage=\(gate.stage) revision=\(actionRevision)")
        resetFollowIntent(reason: "重新连接动捕")
        client.disconnect()
        isConnected = false
        connectionText = "连接中…"
        connect()
    }

    // Single explicit tap. A fresh poll after the POST must show the next
    // generation in standby. No retries, hand preparation or follow request.
    func resumeStandby(_ pressed: RuntimeIdentity) async {
        TeleopDiagnostics.record("action", "resume standby stage=\(gate.stage) revision=\(actionRevision)")
        guard !Task.isCancelled, resumeIdentity == pressed, let ticket = resumeTicket else { return }
        pendingResume = (ticket, nil)
        restartNotice = nil
        resumeTicket = nil
        resetFollowIntent()
        uplinkInterruption = nil
        robotMessage = ""
        let reply = await robotClient.resume(ticket, pressed: pressed)
        guard pendingResume?.ticket == ticket, pressed.endpointRevision == endpointRevision else { return }
        if reply?.ok == true {
            pendingResume = (ticket, now)
        } else {
            pendingResume = nil
            robotMessage = reply?.ok == false
                ? "PC2 未接受恢复待命，请核对机载状态。"
                : "未收到恢复待命回执，请核对机载状态。没有重试。"
        }
        await refreshRobot()
    }

    // The confirmation captures the previous runtime and epoch. Read the
    // latest ticket only at confirmation, once, without any implicit retries.
    func confirmRestart(_ identity: RuntimeRestart.Identity) async {
        TeleopDiagnostics.record("action", "restart stage=\(gate.stage) revision=\(actionRevision)")
        guard !Task.isCancelled, restartIdentity == identity, let ticket = restartTicket else { return }
        let attempt = RuntimeRestart.Attempt(identity: identity, startedAt: now)
        restartAttempt = attempt
        restartTicket = nil
        restartNotice = nil
        // Drop local streams and outstanding intents before suspension.
        // No other command is needed and emergency stop remains independent.
        endMovementSession()
        resetFollowIntent()
        gate = VisionGate()
        pendingResume = nil
        resumeTicket = nil
        homeTicket = nil
        pendingHome = nil
        captureNotice = nil
        uplinkInterruption = nil
        robotMessage = ""
        statusReads.invalidate()
        let reply = await robotClient.restart(ticket, confirmed: identity)
        // Status polling continues concurrently and may already have verified the new process.
        guard restartAttempt == attempt else { return }
        if reply?.ok == false {
            restartAttempt = nil
            restartTicket = nil
            restartNotice = "PC2 未接受重启，本机上行已停。请核对现场与机载状态。"
        } else if reply?.ok != true {
            restartNotice = "未收到重启回执，正在核对机载进程。不会重试。"
        }
    }

    private func apply(_ snap: RobotSnapshot, startedAt: Double) {
        let panel = RobotPanelStatus(snap, startedAt: startedAt, now: now)
        if panel.emergencyStopped(at: now) && !emergencyStopped {
            if isImmersive { panelVisible = true }
            robotMessage = ""
        }
        panelStatus = panel
        movement = VisionMotion(snap, panel: panel, revision: endpointRevision, now: now)
        if modeAttempt == nil,
           let issue = modeLease.interruption(snap, panel: panel, revision: endpointRevision, now: now) {
            movementNotice = issue
        }
        modeLease.observe(movement, now: now, pollStarted: startedAt)
        checkModeOutcome(snap, panel: panel, startedAt: startedAt)
        if movement == nil { loseMovementStatus() }
        if now < panel.expires {
            supportsEmergencyStop = snap.hb?.CAN_ESTOP == true
            supportsHomeCapture = snap.hb?.CAN_SET_HOME != nil
            if snap.hb?.RUNTIME_ID != loadedHomeRuntime || snap.hb?.HOME_SAVE_ERROR == true {
                captureNotice = nil
            }
            loadedHomeRuntime = snap.hb?.RUNTIME_ID
            homeStorageError = snap.hb?.HOME_SAVE_ERROR == true
            if panel.emergencyStopped(at: now), startedAt >= (stopPressedAt ?? -.infinity) {
                stopPressedAt = nil
                stopNotice = nil
            }
        }
        homeTicket = HomeCapture(snap, panel: panel, revision: endpointRevision, now: now)
        serverSavingHome = now < panel.expires && snap.hb?.HOME_SAVING == true
        if let capture = pendingHome, let accepted = capture.accepted, startedAt >= capture.after {
            switch capture.ticket.outcome(snap, panel: panel, revision: endpointRevision, now: now,
                                          acceptedRevision: accepted) {
            case .pending: break
            case .saved:
                pendingHome = nil
                captureNotice = "已保存双臂和手腕姿态，重新开机后仍有效。"
            case .failed:
                pendingHome = nil
                captureNotice = "保存失败，请核对 PC2 的回位目标。"
            case .unknown:
                pendingHome = nil
                captureNotice = "未确认本次保存，请核对 PC2 的回位目标。"
            }
        }
        resumeTicket = StandbyResume(snap, panel: panel, revision: endpointRevision, now: now)
        if let attempt = pendingResume, let acceptedAt = attempt.acceptedAt, startedAt >= acceptedAt,
           attempt.ticket.completed(snap, panel: panel, revision: endpointRevision, now: now) {
            pendingResume = nil
            robotMessage = snap.hb?.HOLD_CONFIRMED == true && snap.hb?.HOME_AVAILABLE == true
                ? "已恢复待命。点「准备双手」，然后选择「开始跟随」或「回位」。"
                : "已恢复待命。点「准备双手」，然后手动开始跟随。"
        }
        supportsServiceRestart = snap.hasServiceRestart ? true : (snap.hb == nil ? nil : false)
        serverRestarting = (snap.serviceRestart?.RESTART_PENDING ?? snap.hb?.RESTART_PENDING) == true
        restartTicket = RuntimeRestart(snap, panel: panel, revision: endpointRevision, now: now)
        if let attempt = restartAttempt, attempt.completed(
            snap, panel: panel, revision: endpointRevision, pollStarted: startedAt, now: now
        ) {
            restartAttempt = nil
            restartNotice = "PC2 服务已重启，新进程已锁定，未恢复动作。"
        }
        let wasArmed = gate.armed
        let wasReturning = gate.returnRequested
        let wasPrepared = gate.stage == .prepared
        let previousOutcome = gate.returnOutcome
        let observedAt = now
        let expiredEpoch = gate.unconfirmedReturnEpoch(at: observedAt)
        let expired = observedAt >= gate.supervisorFreshUntil
        gate.observe(snap.hb, age: snap.hbAge,
                     running: snap.proc == "running" && snap.teleopPort,
                     following: snap.following, ready: snap.ready, recording: snap.recording,
                     startedAt: startedAt, now: observedAt)
        if let expiredEpoch, snap.hb?.CONTROL_EPOCH == expiredEpoch, gate.following(observedAt) {
            returnTimedOut()
        } else if wasPrepared && !gate.armed && gate.available(observedAt) {
            resetFollowIntent()
            robotMessage = "机载控制状态已变化，请重新准备双手。"
        } else if wasArmed && !gate.armed {
            if !wasReturning || (gate.returnOutcome == nil && snap.hb?.HOLD_CONFIRMED != true) {
                noteInterruption(UplinkObservation.status(snap, expired: expired))
            }
            resetFollowIntent()
            robotMessage = wasReturning ? (gate.returnOutcome ?? "回位上行已停，请核实双臂持位。") : "跟随会话已中断，请核实机器人状态"
        } else if !gate.armed, let outcome = gate.returnOutcome, previousOutcome != outcome {
            // An explicit stop clears local intent before its acknowledgement.
            // Also update the displayed message if hold was confirmed later.
            robotMessage = outcome
        }
        expiryTask?.cancel()
        // A locked robot still has a fresh battery and an actionable reason.
        // Schedule its invalidation even when there is no follow permission.
        let lifetime = max(gate.supervisorFreshUntil, panelStatus?.expires ?? -.infinity) - now
        if lifetime > 0 {
            expiryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.panelStatus = nil
                self.loseMovementStatus(expired: true)
                self.homeTicket = nil
                self.serverSavingHome = false
                self.resumeTicket = nil
                // An expired motor sample does not expire a live service poll.
                if self.restartTicket?.identity.service != true { self.restartTicket = nil }
                self.resetFollowIntent(reason: "PC2 状态已过期")
                self.gate = VisionGate()
                self.robotReady = false
                self.robotRecording = false
            }
        }
        robotProc = snap.proc
        teleopPortOpen = snap.teleopPort
        robotVersion = snap.version
        robotReady = controlAvailable
        // Emergency stop revokes following, but the operator can still end a recording.
        robotRecording = snap.recording && now < panel.expires
        rawDir = snap.rawDir
        datasetDir = snap.datasetDir
        rawEpisodes = snap.rawEpisodes
        lerobotEpisodes = snap.lerobotEpisodes
        diagnoseStatus(snap, startedAt: startedAt)
    }

    private func diagnoseIntent(_ name: String) {
        let issue = handCheckNotice ?? motion.trackingIssue ?? phaseText
        TeleopDiagnostics.record("intent", "\(name) stage=\(gate.stage) connected=\(isConnected) ready=\(motionReady) fresh=\(motion.handsFresh) canStart=\(canStart) pending=\(startTask != nil) \(issue)")
    }

    // Use local sequence numbers rather than persisting reusable PC2 command identifiers.
    private func diagnoseStatus(_ snap: RobotSnapshot, startedAt: Double) {
        let h = snap.hb
        if lastDiagnosticEpoch != h?.CONTROL_EPOCH {
            epochSerial += 1
            lastDiagnosticEpoch = h?.CONTROL_EPOCH
        }
        if lastDiagnosticRuntime != h?.RUNTIME_ID {
            runtimeSerial += 1
            lastDiagnosticRuntime = h?.RUNTIME_ID
        }
        func flag(_ v: Bool?) -> String { v.map { $0 ? "1" : "0" } ?? "-" }
        let code = TeleopDiagnostics.code
        let summary = [
            "target=\(endpointRevision) proc=\(snap.proc) runtime#\(runtimeSerial) epoch#\(epochSerial)",
            "port=\(snap.teleopPort) ready=\(snap.ready) recording=\(snap.recording)",
            "phase=\(code(h?.CONTROL_PHASE)) reason=\(code(h?.CONTROL_REASON)) mode=\(code(h?.MANUAL_MODE)) pending=\(code(h?.PENDING_MODE))",
            "gait=\(code(h?.GAIT_REASON)) issue=\(code(h?.MODE_ISSUE)) progress=\(code(h?.MODE_PROGRESS))",
            "locked=\(flag(h?.LOCKED)) fatal=\(flag(h?.FATAL)) hold=\(flag(h?.HOLD_CONFIRMED)) mac=\(flag(h?.MAC_ONLINE))",
            "owns=\(flag(h?.VISION_OWNS_MODE)) canTakeOver=\(flag(h?.VISION_CAN_TAKEOVER)) canVision=\(flag(h?.CAN_VISION))",
            "modeV2=\(flag(h?.MODE_CONTROL_V2)) manualReady=\(flag(h?.MANUAL_READY))",
            "busyRejected=\(h?.TRACKING_BUSY_REJECTIONS ?? -1) replaced=\(h?.TRACKING_REPLACEMENTS ?? -1) replacementStops=\(h?.TRACKING_REPLACEMENT_STOPS ?? -1)",
            "switch=\(flag(h?.MODE_SWITCHING)) headFollow=\(flag(h?.HEAD_FOLLOW)) moving=\(flag(h?.MOVING))",
            "armsOnly=\(flag(h?.VISION_ARMS_ONLY)) fingerMask=\(h?.FINGER_FAULT_MASK ?? -1) startIssue=\(code(h?.VISION_START_CODE)) armTargetFresh=\(flag(h?.VISION_TARGET_FRESH))",
            "tracking=\(flag(h?.TRACKING_FRESH)) start=\(flag(h?.START)) following=\(snap.following) initializing=\(flag(h?.INITIALIZING))",
            "lease=\(modeLease.hasActiveLease) stage=\(gate.stage) eligible=\(controlAvailable) canStart=\(canStart)"
        ].joined(separator: " ")
        guard summary != previousDiagnostic || now - lastDiagnostic >= 10 else { return }
        previousDiagnostic = summary
        lastDiagnostic = now
        let latency = String(format: "%.0f", (now - startedAt) * 1000)
        let age = String(format: "%.0f", (snap.hbAge ?? -1) * 1000)
        TeleopDiagnostics.record("state", "\(summary) pollMs=\(latency) heartbeatMs=\(age) \(phaseText)")
    }

    func startRecording() async {
        TeleopDiagnostics.record("action", "record start stage=\(gate.stage) revision=\(actionRevision)")
        if canStartRecording {
            recordingPending = true
            defer { recordingPending = false }
            if let reply = await robotClient.post("/record/start") {
                if reply.ok == false { robotMessage = reply.msg ?? "开始录制失败" }
                else { robotMessage = "" }
            }
            await refreshRobot()
        }
    }

    func stopRecording() async {
        TeleopDiagnostics.record("action", "record stop stage=\(gate.stage) revision=\(actionRevision)")
        if canStopRecording && !recordingPending {
            recordingPending = true
            defer { recordingPending = false }
            if let reply = await robotClient.post("/record/stop") {
                if reply.ok == false { robotMessage = reply.msg ?? "停止录制失败" }
                else {
                    #if targetEnvironment(simulator)
                    robotMessage = "模拟录制已结束，未写入数据。"
                    #else
                    robotMessage = "已保存，正在转成 LeRobot 数据集…"
                    #endif
                }
            }
            await refreshRobot()
        }
    }
}
