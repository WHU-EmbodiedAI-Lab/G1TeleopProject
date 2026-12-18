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
//    wss://PC2:8012 ─► UPSERT(msgpack) ─► JPEG ─► CGImage ─► RealityKit 纹理
//

import Foundation
import SwiftUI
import CoreGraphics
import ImageIO
import simd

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

    /// 视频平面参数，和 vuer 的 ImageBackground 保持一致（米）
    var planeHeight: Float {
        switch self {
        case .immersive: return 1.4
        case .ego: return 0.75
        case .passThrough: return 0
        }
    }

    var planeDistance: Float {
        switch self {
        case .immersive: return 0.8
        case .ego: return 2.0
        case .passThrough: return 0
        }
    }

    var showsVideo: Bool { self != .passThrough }

    var immersionStyle: any ImmersionStyle {
        self == .immersive ? .full : .mixed
    }
}

/// ARKit 与 WebXR 腕关节轴向若有固定偏差，用这里补偿（平移不受影响）。
/// 默认通过掌部骨点估计当前腕姿态。
enum WristFixMode: String, CaseIterable, Identifiable {
    case auto, none, xPlus90, xMinus90, yPlus90, yMinus90, z180

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "掌面跟随"
        case .none: return "不补偿"
        case .xPlus90: return "X+90°"
        case .xMinus90: return "X-90°"
        case .yPlus90: return "Y+90°"
        case .yMinus90: return "Y-90°"
        case .z180: return "Z 180°"
        }
    }

    var matrix: simd_float3x3 {
        let h = Float.pi / 2
        switch self {
        case .auto, .none: return matrix_identity_float3x3
        case .xPlus90: return simd_float3x3(simd_quatf(angle: h, axis: [1, 0, 0]))
        case .xMinus90: return simd_float3x3(simd_quatf(angle: -h, axis: [1, 0, 0]))
        case .yPlus90: return simd_float3x3(simd_quatf(angle: h, axis: [0, 1, 0]))
        case .yMinus90: return simd_float3x3(simd_quatf(angle: -h, axis: [0, 1, 0]))
        case .z180: return simd_float3x3(simd_quatf(angle: .pi, axis: [0, 0, 1]))
        }
    }
}

enum RobotControlPhase: String, Decodable {
    case standby, initializing, ready, following, paused, stopping
    case legacyActive

    var title: String {
        switch self {
        case .standby: return "机器人待命"
        case .initializing: return "正在初始化机器人关节"
        case .ready: return "机器人已就绪"
        case .following: return "机器人正在跟随"
        case .paused: return "机器人已暂停"
        case .stopping: return "遥操正在结束"
        case .legacyActive: return "旧版面板已启用跟随"
        }
    }
}

struct PanelState: Decodable, Sendable {
    let start: Bool
    let stop: Bool
    let ready: Bool
    let paused: Bool?
    let controlPhase: String?
    let trackingFresh: Bool?
    let heartbeatAge: Double?
    let lastCommand: String?

    enum CodingKeys: String, CodingKey {
        case start = "START", stop = "STOP", ready = "READY", paused = "PAUSED"
        case controlPhase = "CONTROL_PHASE", trackingFresh = "TRACKING_FRESH", heartbeatAge = "hb_age"
        case lastCommand = "last_cmd"
    }

    var phase: RobotControlPhase? {
        if stop { return .stopping }
        if let controlPhase { return RobotControlPhase(rawValue: controlPhase) }
        if start && paused != true { return ready ? .legacyActive : .initializing }
        if !ready { return .initializing }
        return paused == true ? .paused : .standby
    }

    var heartbeatIsCurrent: Bool { heartbeatAge.map { (0..<3).contains($0) } ?? true }
}

@MainActor
@Observable
final class TeleopModel {
    static let immersiveSpaceID = "teleop-immersive"
    static let mainWindowID = "main"

    let capture = CaptureModel()

    // MARK: 连接参数

    // 支持用环境变量预填，免去每次手输：
    //   真机调试：Xcode → Scheme → Run → Arguments → Environment
    //   模拟器：  xcrun simctl launch --console <dev> com.yifan.G1TeleopJointFollow 前设
    //            SIMCTL_CHILD_G1_HOST=127.0.0.1（simctl 会剥离 SIMCTL_CHILD_ 前缀）
    var host = ProcessInfo.processInfo.environment["G1_HOST"] ?? "192.168.123.164"
    var portText = ProcessInfo.processInfo.environment["G1_PORT"] ?? "8012"
    var panelPortText = ProcessInfo.processInfo.environment["G1_PANEL_PORT"] ?? "8090"
    /// 设 G1_AUTOCONNECT=1 时启动即连（联调/模拟器用，省掉手点）
    let autoConnectOnLaunch = ProcessInfo.processInfo.environment["G1_AUTOCONNECT"] == "1"
    /// 设 G1_AUTO_IMMERSIVE=1 时启动即进沉浸空间；只消费一次，
    /// 否则退出沉浸空间后窗口重开会再次触发，形成「进空间↔恢复窗口」死循环
    var autoImmersivePending = ProcessInfo.processInfo.environment["G1_AUTO_IMMERSIVE"] == "1"

    let discovery = RobotDiscovery()
    var discoveryEnabled = UserDefaults.standard.object(forKey: "discoveryEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(discoveryEnabled, forKey: "discoveryEnabled")
            updateDiscovery()
        }
    }
    private(set) var panelHost: String?
    @ObservationIgnored private var panelTask: Task<Void, Never>?
    @ObservationIgnored private var latestPanelPoll = UUID()

    func updateDiscovery() {
        guard discoveryEnabled else { discovery.stop(); return }
        discovery.start(token: { [weak self] in self?.capture.token ?? "" }) { [weak self] host, vuer, panel, capture in
            guard let self, self.discoveryEnabled else { return }
            if self.isConnected || self.connectionText == "连接中…" {
                guard self.host == host else { return }
            }
            self.host = host
            self.portText = String(vuer)
            self.panelPortText = String(panel)
            self.capture.port = capture
            if !self.isConnected && self.connectionText != "连接中…" { self.connect() }
        }
    }

    // MARK: 遥操参数

    var displayMode: DisplayMode = .immersive {
        didSet { immersionStyle = displayMode.immersionStyle }
    }
    var sendRateHz: Double = 90
    var sendRotations = false
    var useBrainCoFingerMapping = true {
        didSet { motion.useBrainCoFingerMapping = useBrainCoFingerMapping }
    }
    var wristFixMode: WristFixMode = .auto {
        didSet {
            motion.autoWristFix = (wristFixMode == .auto)
            if wristFixMode != .auto {
                motion.setWristFix(wristFixMode.matrix)
            } else {
                motion.resetAutoWristFix()
            }
        }
    }

    /// 显示两只手在自动模式下实际用到的跟踪来源。
    var wristFixText: String {
        wristFixMode == .auto ? motion.autoFixText : wristFixMode.title
    }
    var immersionStyle: any ImmersionStyle = .full

    // MARK: 状态

    var connectionText = "未连接"
    var isConnected = false
    var lastError: String?
    var isImmersive = false
    var motionReady = false

    // MARK: 统计

    var sendHz: Double = 0
    var handHz: Double = 0
    var imageHz: Double = 0
    var uplinkKBps: Double = 0
    var imageSizeText = "-"

    // MARK: 机器人控制面板（rec_web.py:8090，可选）

    private(set) var controlPhase: RobotControlPhase?
    private(set) var panelError: String?
    private(set) var commandError: String?
    private(set) var panelBusy = false
    private(set) var canPause = false
    private(set) var trackingAtRobot: Bool?
    private(set) var leftHandVisible = false
    private(set) var rightHandVisible = false
    private(set) var motionError: String?

    var controlTitle: String { controlPhase?.title ?? (isConnected ? "等待控制面板" : connectionText) }
    var canStop: Bool { controlPhase != nil && controlPhase != .stopping && !panelBusy }

    var startHint: String? {
        guard isConnected else { return "请连接机器人" }
        guard let controlPhase else { return panelError ?? "正在获取机器人状态" }
        if controlPhase == .stopping { return "等待遥操服务重新就绪" }
        if controlPhase == .initializing { return "等待机器人完成初始化" }
        if canPause { return nil }
        if !isImmersive { return "进入遥操后，让头显看到双手，再点「开始跟随」。" }
        if let motionError { return motionError }
        if !motionReady { return "正在启动手部追踪，请按头显提示授权" }
        if !leftHandVisible && !rightHandVisible { return "请将双手移到头显前方" }
        if !leftHandVisible { return "等待左手进入视野" }
        if !rightHandVisible { return "等待右手进入视野" }
        if trackingAtRobot == false { return "头显已看到双手，等待机器人收到动作帧" }
        return nil
    }

    var canToggleFollow: Bool {
        guard let controlPhase, !panelBusy, controlPhase != .stopping else { return false }
        return canPause || startHint == nil
    }

    // MARK: 图像

    private(set) var latestImage: CGImage?
    private(set) var imageSequence: Int = 0

    @ObservationIgnored private let client = VuerClient()
    @ObservationIgnored private let motion = MotionSource()
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var decodeBusy = false

    // 统计累加器
    @ObservationIgnored private var sentCounter = 0
    @ObservationIgnored private var imageCounter = 0
    @ObservationIgnored private var bytesCounter = 0
    @ObservationIgnored private var lastSentBytes = 0
    @ObservationIgnored private var lastFrames = (sent: 0, image: 0, hand: 0)

    init() {
        motion.onRawAnchor = { [weak self] anchor in self?.capture.accept(anchor) }
        client.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle:
                self.isConnected = false
                self.connectionText = "未连接"
            case .connecting:
                self.isConnected = false
                self.connectionText = "连接中…"
            case .connected:
                self.isConnected = true
                self.connectionText = "已连接"
                self.lastError = nil
            case let .failed(reason):
                self.isConnected = false
                self.connectionText = "连接失败"
                self.lastError = reason
            }
        }
        client.onImage = { [weak self] frame in
            guard let self else { return }
            Task { @MainActor in self.ingest(frame) }
        }
    }

    // MARK: 连接

    func connect() {
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 8012
        lastError = nil
        clearPanel(error: nil)
        commandError = nil
        panelHost = host
        panelTask?.cancel()
        panelTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshPanel()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        client.connect(host: host, port: port)
        startStatsLoop()
    }

    func disconnect() {
        discoveryEnabled = false
        panelTask?.cancel()
        panelHost = nil
        clearPanel(error: nil)
        commandError = nil
        stopTeleop()
        tickTask?.cancel(); tickTask = nil
        statsTask?.cancel(); statsTask = nil
        client.disconnect()
        isConnected = false
        connectionText = "未连接"
    }

    // MARK: 遥操启停

    func startTeleop() async {
        guard !motion.isRunning else { return }
        motionError = nil
        // 每次都重新量一遍腕部坐标系（换了佩戴者/换了手姿，量一次就够）
        motion.autoWristFix = (wristFixMode == .auto)
        if wristFixMode == .auto { motion.resetAutoWristFix() }
        do {
            try await motion.start()
            if Task.isCancelled {
                motion.stop()
                return
            }
            motionReady = motion.isRunning
            lastError = nil
            print("[G1][Teleop] 动捕已启动，开始 \(sendRateHz) Hz 上行")
        } catch {
            motionReady = false
            motionError = error.localizedDescription
            lastError = "动捕启动失败：\(error.localizedDescription)"
            print("[G1][Teleop] 动捕启动失败：\(error.localizedDescription)")
            return
        }
        startTickLoop()
    }

    func stopTeleop() {
        capture.stopWhenLeavingSpace()
        tickTask?.cancel(); tickTask = nil
        if motion.isRunning { motion.stop() }
        motionReady = false
        leftHandVisible = false
        rightHandVisible = false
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

    private func sendFrame(tick: Int) async {
        if isConnected || capture.phase == .recording {
            motion.sample()
            if leftHandVisible != motion.leftTracked { leftHandVisible = motion.leftTracked }
            if rightHandVisible != motion.rightTracked { rightHandVisible = motion.rightTracked }
        }
        guard isConnected else { return }
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)

        guard let left = motion.leftPoses, let right = motion.rightPoses else {
            // 一帧都发不出去时，每秒在日志里说清楚缺哪只手，别让现场瞎猜
            if tick % Int(max(sendRateHz, 1)) == 0 {
                print("[G1][Teleop] 跳过发送：左锚点=\(motion.leftAnchorPresent) 右锚点=\(motion.rightAnchorPresent) "
                      + "左位姿=\(motion.leftPoses != nil) 右位姿=\(motion.rightPoses != nil) "
                      + "累计手部帧=\(motion.totalHandUpdates) head=\(motion.headMatrix != nil)")
            }
            return
        }

        // 头部是双手的参考系。丢手时连同头部一起暂停，避免旧腕位置随头部移动。
        if tick % 3 == 0, let head = motion.headMatrix {
            await client.send(VuerProtocol.cameraMove(timestampMS: nowMS, matrix: head))
        }

        let message = VuerProtocol.handMove(
            timestampMS: nowMS,
            left: left,
            right: right,
            leftState: motion.leftState,
            rightState: motion.rightState,
            sendRotations: sendRotations
        )
        sentCounter += 1
        bytesCounter += message.count
        await client.send(message)

        // 每 2 秒报一次，确认「在发」以及「手部有没有新帧」
        if tick % (Int(max(sendRateHz, 1)) * 2) == 0 {
            print("[G1][Teleop] 发送中：已发=\(sentCounter) 手部累计帧=\(motion.totalHandUpdates) "
                  + "锚点 左=\(motion.leftAnchorPresent) 右=\(motion.rightAnchorPresent)")
        }
    }

    // MARK: 图传

    private func ingest(_ frame: VuerImageFrame) {
        imageCounter += 1
        guard !decodeBusy else { return } // 解码跟不上就丢帧，始终保持最新
        decodeBusy = true
        let jpeg = frame.jpeg
        Task.detached(priority: .userInitiated) {
            let image = Self.decodeJPEG(jpeg)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.decodeBusy = false
                if let image {
                    self.latestImage = image
                    self.imageSequence &+= 1
                    if self.imageSizeText != "\(image.width)×\(image.height)" {
                        self.imageSizeText = "\(image.width)×\(image.height)"
                    }
                }
            }
        }
    }

    nonisolated private static func decodeJPEG(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: true] as CFDictionary)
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
                let images = self.imageCounter - self.lastFrames.image
                let hands = self.motion.totalHandUpdates - self.lastFrames.hand
                let bytes = self.client.bytesSent - self.lastSentBytes

                self.sendHz = Double(sent) / seconds
                self.imageHz = Double(images) / seconds
                self.handHz = Double(hands) / seconds
                self.uplinkKBps = Double(bytes) / seconds / 1024

                self.lastFrames = (self.sentCounter, self.imageCounter, self.motion.totalHandUpdates)
                self.lastSentBytes = self.client.bytesSent
            }
        }
    }

    private func clearPanel(error: String?) {
        controlPhase = nil
        canPause = false
        trackingAtRobot = nil
        panelError = error
    }

    private func panelRequest(_ path: String) -> URLRequest? {
        guard panelHost == host, let url = URL(string: "http://\(host):\(panelPortText)/" + path) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        if !capture.token.isEmpty { request.setValue("Bearer " + capture.token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func httpError(_ code: Int?) -> String? {
        switch code {
        case 200: return nil
        case 401, 403: return "控制面板拒绝配对令牌，请在主窗口核对机器人令牌"
        case let value?: return "控制面板返回 HTTP \(value)"
        case nil: return "控制面板响应无效"
        }
    }

    func refreshPanel() async {
        guard let request = panelRequest("state") else { return }
        let poll = UUID()
        latestPanelPoll = poll
        func isCurrent() -> Bool {
            !Task.isCancelled && poll == latestPanelPoll && request.url == panelRequest("state")?.url
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard isCurrent() else { return }
            if let error = httpError((response as? HTTPURLResponse)?.statusCode) {
                clearPanel(error: error)
                return
            }
            let state = try JSONDecoder().decode(PanelState.self, from: data)
            if !state.heartbeatIsCurrent {
                clearPanel(error: "已连接面板，等待遥操进程的心跳")
                return
            }
            guard let phase = state.phase else {
                clearPanel(error: "机器人报告了未知控制状态")
                return
            }
            controlPhase = phase
            trackingAtRobot = state.trackingFresh
            canPause = state.start && !state.stop && state.paused != true
            panelError = nil
        } catch {
            guard isCurrent() else { return }
            clearPanel(error: "无法读取控制面板：\(error.localizedDescription)")
        }
    }

    func sendPanel(_ command: String) async {
        guard !panelBusy, controlPhase != nil, controlPhase != .stopping else { return }
        if command == "CMD_START", canPause { return }
        if command == "CMD_START", let reason = startHint {
            commandError = reason
            return
        }
        guard let request = panelRequest("cmd?c=\(command)") else { return }
        panelBusy = true
        defer { panelBusy = false }
        commandError = nil
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard request.url == panelRequest("cmd?c=\(command)")?.url else { return }
            if let error = httpError((response as? HTTPURLResponse)?.statusCode) {
                commandError = error
            } else if let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if reply["status"] as? String != "ok" {
                    commandError = reply["msg"] as? String ?? "机器人未确认控制指令"
                }
            } else {
                commandError = "控制面板响应无效"
            }
        } catch {
            commandError = "控制指令未获确认：\(error.localizedDescription)"
        }
        await refreshPanel()
    }
}
