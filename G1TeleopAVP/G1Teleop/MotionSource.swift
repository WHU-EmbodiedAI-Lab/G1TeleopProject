//
//  MotionSource.swift
//  G1Teleop
//
//  visionOS 原生动捕：ARKit 手部骨骼 + 头显位姿。
//
//  为什么能替掉网页版的 WebXR：
//  WebXR 交给网页的是 25 个关节的 4x4 位姿（OpenXR 约定：右手系、Y 朝上、
//  -Z 朝前，local-floor 参考系，列主序 16 个 float）。
//  手腕旋转在发送前按掌指关节校正到 OpenXR，关节位置保持世界坐标。
//  PC2 再将 OpenXR 变换到机器人坐标系。
//
//  关节顺序必须与 vuer 客户端 HAND_MODEL_JOINT_KEYS 完全一致：
//    wrist, thumb×4, index×5, middle×5, ring×5, pinky×5
//  ARKit 的 HandSkeleton 有同名 25 个关节，一一对应。
//
//  双手分别按锚点事件更新，移除、失踪或超时均中断上行。
//

import Foundation
import ARKit
import QuartzCore
import simd

@MainActor
final class MotionSource {
    /// 与 vuer HAND_MODEL_JOINT_KEYS 顺序一致的 25 个关节
    static let jointOrder: [HandSkeleton.JointName] = [
        .wrist,
        .thumbKnuckle, .thumbIntermediateBase, .thumbIntermediateTip, .thumbTip,
        .indexFingerMetacarpal, .indexFingerKnuckle, .indexFingerIntermediateBase, .indexFingerIntermediateTip, .indexFingerTip,
        .middleFingerMetacarpal, .middleFingerKnuckle, .middleFingerIntermediateBase, .middleFingerIntermediateTip, .middleFingerTip,
        .ringFingerMetacarpal, .ringFingerKnuckle, .ringFingerIntermediateBase, .ringFingerIntermediateTip, .ringFingerTip,
        .littleFingerMetacarpal, .littleFingerKnuckle, .littleFingerIntermediateBase, .littleFingerIntermediateTip, .littleFingerTip,
    ]

    /// 注意：ARKit 不允许复用已经 stop 的 provider（再 run 会抛
    /// NSInternalInconsistencyException 直接把 App 干掉），
    /// 所以每次 start 都重建一套 session + provider。
    private var session = ARKitSession()
    private var handTracking = HandTrackingProvider()
    private var worldTracking = WorldTrackingProvider()

    /// 防止 start 重入（沉浸空间 .task 可能在短时间内触发两次）
    private var starting = false

    // 最新一帧
    private(set) var leftPoses: [Float]?
    private(set) var rightPoses: [Float]?
    private(set) var leftState = HandState()
    private(set) var rightState = HandState()
    private(set) var leftTracked = false
    private(set) var rightTracked = false

    /// 显示和校准共用追踪标志，关闭关键点显示不会关闭校准。
    struct KeypointFrame {
        let positions: [SIMD3<Float>]
        let visibleMask: UInt32
        let timestamp: TimeInterval
    }

    private(set) var leftKeypoints: KeypointFrame?
    private(set) var rightKeypoints: KeypointFrame?
    var collectsKeypoints = false {
        didSet {
            if !collectsKeypoints {
                leftKeypoints = nil
                rightKeypoints = nil
            }
        }
    }

    /// 中指指尖到手腕的距离（cm）——张合手指时应当明显变化。
    /// 面板上直接显示，用来判断「数据侧有没有手指动作」，
    /// 免得手指不动时分不清是 App 没采到还是机器人端没用上。
    private(set) var leftFingerCm: Float = 0
    private(set) var rightFingerCm: Float = 0

    /// 累计手部新帧数（每个新 timestamp 记一次），用于统计动捕 Hz
    private(set) var totalHandUpdates = 0
    private(set) var lastLeftTimestamp: TimeInterval = -1
    private(set) var lastRightTimestamp: TimeInterval = -1

    var isRunning = false

    private var leftCalibration = WristCalibration()
    private var rightCalibration = WristCalibration()

    var calibrationIssue: String? {
        guard isRunning else { return nil }
        if !leftCalibration.ready && !rightCalibration.ready { return "请摊开双手，让头显看清双腕和指根" }
        if !leftCalibration.ready { return "请摊开左手，让头显看清左腕和指根" }
        if !rightCalibration.ready { return "请摊开右手，让头显看清右腕和指根" }
        return nil
    }

    // MARK: 生命周期

    /// 两路能力分别记录，界面与日志都能看出哪一路没起来
    private(set) var handTrackingReady = false
    private(set) var worldTrackingReady = false
    /// 启动失败原因（不抛给上层，方便界面上直接显示）
    private(set) var startFailure: String?

    func start() async throws {
        guard !isRunning else { return }
        guard !starting, !Task.isCancelled else { throw CancellationError() }
        stop()
        starting = true
        startFailure = nil
        let attempt = ARKitSession()
        session = attempt
        let hands = HandTrackingProvider()
        let world = WorldTrackingProvider()
        handTracking = hands
        worldTracking = world
        defer {
            if session === attempt { starting = false }
        }
        func checkAttempt() throws {
            guard !Task.isCancelled, starting, session === attempt else {
                attempt.stop()
                throw CancellationError()
            }
        }
        guard HandTrackingProvider.isSupported, WorldTrackingProvider.isSupported else {
            let message = "当前环境不支持双手与头部联合追踪，无法开始遥操"
            startFailure = message
            log(message)
            throw MotionError.notAuthorized(message)
        }
        let auth = await attempt.requestAuthorization(for: [.handTracking, .worldSensing])
        try checkAttempt()
        log("授权 hand=\(String(describing: auth[.handTracking])) world=\(String(describing: auth[.worldSensing]))")
        if let hand = auth[.handTracking], hand != .allowed {
            let message = "请在设置的「隐私与安全」中允许手部追踪，再重新进入沉浸空间"
            startFailure = message
            log(message)
            throw MotionError.notAuthorized(message)
        }
        // A hand-only session cannot satisfy the PC2 camera timestamp check.
        // On failure TeleopModel may start a separate viewer-only session.
        do {
            try await attempt.run([hands, world])
        } catch {
            try checkAttempt()
            attempt.stop()
            let message = "双手和头部追踪启动失败，请检查权限并重新进入沉浸空间。\(error.localizedDescription)"
            startFailure = message
            log(message)
            throw MotionError.notAuthorized(message)
        }
        try checkAttempt()
        handTrackingReady = true
        worldTrackingReady = true
        isRunning = true
        observeHands()
        log("动捕就绪 running=\(isRunning) hands=\(handTrackingReady) world=\(worldTrackingReady)")
    }

    /// 手部权限不可用时仍可摆放和跟随窗口。此路径不启动动作上行。
    func startViewerOnly() async {
        guard !Task.isCancelled, !isRunning, !starting, !worldTrackingReady,
              WorldTrackingProvider.isSupported else { return }
        session.stop()
        let viewerSession = ARKitSession()
        let provider = WorldTrackingProvider()
        session = viewerSession
        worldTracking = provider
        do {
            try await viewerSession.run([provider])
            guard !Task.isCancelled, viewerSession === session else {
                viewerSession.stop()
                return
            }
            worldTrackingReady = true
        } catch {
            log("窗口定位不可用：\(error.localizedDescription)")
        }
    }

    /// 打点到系统日志，真机上用 `devicectl --console` 或 Xcode 控制台都能看到
    private func log(_ text: String) {
        TeleopDiagnostics.record("arkit", text)
        print("[G1][Motion] \(text)")
    }

    func stop() {
        starting = false
        firstAnchorIssue = nil
        isRunning = false
        anchorTask?.cancel()
        anchorTask = nil
        trackingGeneration &+= 1
        leftAnchorPresent = false
        rightAnchorPresent = false
        handTrackingReady = false
        worldTrackingReady = false
        leftCalibration = WristCalibration()
        rightCalibration = WristCalibration()
        leftKeypoints = nil
        rightKeypoints = nil
        leftPoses = nil
        rightPoses = nil
        leftTracked = false
        rightTracked = false
        lastLeftTimestamp = -1
        lastRightTimestamp = -1
        session.stop()
        session = ARKitSession()
    }

    // Consume each anchor event once. A removal invalidates the active stream
    // even if reacquisition occurs before the next network frame.
    private var anchorTask: Task<Void, Never>?
    private(set) var trackingGeneration = 0
    private(set) var interruptedPair = 0

    var waitingForPair: Bool {
        isRunning && handTrackingReady && handTracking.state == .running &&
        (!leftAnchorPresent || !rightAnchorPresent) &&
        VisionGate.freshPair(left: lastLeftTimestamp, right: lastRightTimestamp,
                             now: CACurrentMediaTime())
    }

    // Retain the first invalidation even if ARKit reacquires before the
    // next send. Reset only after a new explicit preparation succeeds.
    private var firstAnchorIssue: String?
    func clearAnchorIssue() { firstAnchorIssue = nil }

    var trackingIssue: String? {
        if let firstAnchorIssue { return firstAnchorIssue }
        guard isRunning, handTrackingReady, handTracking.state == .running else { return "手部追踪未运行" }
        if let calibrationIssue { return calibrationIssue }
        return UplinkObservation.staleHands(left: lastLeftTimestamp, right: lastRightTimestamp,
                                            now: CACurrentMediaTime())
    }

    var handsFresh: Bool {
        isRunning && handTrackingReady && handTracking.state == .running &&
        leftCalibration.ready && rightCalibration.ready &&
        leftAnchorPresent && rightAnchorPresent && leftTracked && rightTracked &&
        leftPoses != nil && rightPoses != nil &&
        VisionGate.freshPair(left: lastLeftTimestamp, right: lastRightTimestamp,
                             now: CACurrentMediaTime())
    }

    private func observeHands() {
        anchorTask?.cancel()
        let provider = handTracking
        anchorTask = Task { @MainActor [weak self] in
            for await update in provider.anchorUpdates {
                guard let self, !Task.isCancelled, self.isRunning else { return }
                let anchor = update.anchor
                let left = anchor.chirality == .left
                let previous = left ? self.lastLeftTimestamp : self.lastRightTimestamp
                let valid = update.event != .removed && anchor.isTracked && anchor.handSkeleton != nil
                    && anchor.timestamp.isFinite && anchor.timestamp >= previous
                // A temporarily untracked update clears the missing pose below.
                // Never extend the time of the last valid hand. A removed
                // anchor, clock discontinuity or expired pair ends the stream.
                if !valid { self.interruptedPair &+= 1 }
                if !VisionGate.continuousAnchor(removed: update.event == .removed,
                                                stamp: anchor.timestamp, previous: previous) {
                    self.trackingGeneration &+= 1
                    if update.event == .removed || !anchor.timestamp.isFinite || anchor.timestamp < previous {
                        if left { self.leftCalibration = WristCalibration() }
                        else { self.rightCalibration = WristCalibration() }
                    }
                    if self.firstAnchorIssue == nil {
                        self.firstAnchorIssue = UplinkObservation.anchor(
                            left: left, removed: update.event == .removed, tracked: anchor.isTracked,
                            skeleton: anchor.handSkeleton != nil, timestamp: anchor.timestamp, previous: previous)
                    }
                }
                if valid {
                    self.absorb(anchor)
                } else {
                    self.clearPose(left)
                    if left { self.leftCalibration.interrupt() } else { self.rightCalibration.interrupt() }
                    if left { self.leftKeypoints = nil } else { self.rightKeypoints = nil }
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.leftAnchorPresent = false
            self.rightAnchorPresent = false
            self.trackingGeneration &+= 1
            if self.firstAnchorIssue == nil { self.firstAnchorIssue = "手部追踪事件流已结束" }
        }
    }
    private(set) var leftAnchorPresent = false
    private(set) var rightAnchorPresent = false

    private func clearPose(_ left: Bool) {
        if left {
            leftAnchorPresent = false
            leftTracked = false
            leftPoses = nil
        } else {
            rightAnchorPresent = false
            rightTracked = false
            rightPoses = nil
        }
    }

    private func absorb(_ anchor: HandAnchor) {
        let isLeft = anchor.chirality == .left
        guard let skeleton = anchor.handSkeleton else { return }
        let previous = isLeft ? lastLeftTimestamp : lastRightTimestamp
        // 手部锚点没更新就跳过重算（90 Hz 发、30~90 Hz 采，省 CPU）
        guard anchor.timestamp != previous else { return }

        var poses = [Float](repeating: 0, count: VuerProtocol.floatsPerHand)
        var positions = [SIMD3<Float>](repeating: .zero, count: VuerProtocol.jointsPerHand)
        let anchorMatrix = anchor.originFromAnchorTransform
        var worlds = [simd_float4x4](repeating: matrix_identity_float4x4, count: VuerProtocol.jointsPerHand)

        var visibleMask: UInt32 = 0
        for (index, name) in Self.jointOrder.enumerated() {
            let joint = skeleton.joint(name)
            worlds[index] = anchorMatrix * joint.anchorFromJointTransform
            let p = worlds[index].columns.3
            positions[index] = SIMD3(p.x, p.y, p.z)
            if joint.isTracked && p.x.isFinite && p.y.isFinite && p.z.isFinite {
                visibleMask |= 1 << index
            }
        }
        if collectsKeypoints {
            let frame = KeypointFrame(positions: positions, visibleMask: visibleMask, timestamp: anchor.timestamp)
            if isLeft { leftKeypoints = frame } else { rightKeypoints = frame }
        }

        // No invalid or uncalibrated pose can advance the accepted timestamp
        // or complete a pair captured before a suspended camera send.
        let aligned = isLeft
            ? leftCalibration.correct(&worlds, tracked: visibleMask, isLeft: true, timestamp: anchor.timestamp)
            : rightCalibration.correct(&worlds, tracked: visibleMask, isLeft: false, timestamp: anchor.timestamp)
        guard aligned else {
            interruptedPair &+= 1
            clearPose(isLeft)
            return
        }
        let fingerCm = simd_length(positions[14] - positions[0]) * 100
        if isLeft { leftFingerCm = fingerCm } else { rightFingerCm = fingerCm }

        for index in 0 ..< VuerProtocol.jointsPerHand {
            let base = index * 16
            // 列主序展开，与 three.js / WebXR 的 matrix.elements 排列一致
            for column in 0 ..< 4 {
                let c = worlds[index][column]
                poses[base + column * 4 + 0] = c.x
                poses[base + column * 4 + 1] = c.y
                poses[base + column * 4 + 2] = c.z
                poses[base + column * 4 + 3] = c.w
            }
        }

        let state = Self.makeState(positions: positions)
        if isLeft {
            leftAnchorPresent = true
            leftPoses = poses
            leftState = state
            leftTracked = true
            lastLeftTimestamp = anchor.timestamp
        } else {
            rightAnchorPresent = true
            rightPoses = poses
            rightState = state
            rightTracked = true
            lastRightTimestamp = anchor.timestamp
        }
        totalHandUpdates &+= 1
    }

    /// 复刻 vuer 客户端 Hands 组件里的捏合/握拳判据（单位：米）
    private static func makeState(positions: [SIMD3<Float>]) -> HandState {
        func distance(_ a: Int, _ b: Int) -> Double {
            Double(simd_length(positions[a] - positions[b]))
        }
        // 4 = thumb-tip，9 = index-finger-tip；
        // 14 = middle-finger-tip，11 = middle-finger-phalanx-proximal
        // （vuer 原式：middle-finger-tip 与 middle-finger-phalanx-proximal 的距离）
        let pinch = distance(4, 9)
        let squeeze = distance(14, 11)
        var state = HandState()
        state.pinchValue = pinch
        state.pinch = pinch < 0.01
        state.squeezeValue = squeeze
        state.squeeze = squeeze < 0.07
        state.tapValue = pinch
        state.tap = pinch < 0.01
        return state
    }

    /// 布局和动捕共用同一个 provider，读取布局位姿不会改变上行帧或消费手部样本。
    func currentViewerTransform() -> simd_float4x4? {
        guard worldTrackingReady, worldTracking.state == .running,
              let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()),
              anchor.isTracked else { return nil }
        return anchor.originFromAnchorTransform
    }

    // Query a tracked pose at this precise monotonic instant. Never re-stamp
    // the last good transform when the provider cannot supply a new one.
    func headSample(at timestamp: Double) -> [Float]? {
        guard isRunning, worldTrackingReady, worldTracking.state == .running,
              let anchor = worldTracking.queryDeviceAnchor(atTimestamp: timestamp),
              anchor.isTracked, anchor.trackingState == .tracked else { return nil }
        let m = anchor.originFromAnchorTransform
        var flat = [Float](repeating: 0, count: 16)
        for column in 0 ..< 4 {
            let c = m[column]
            flat[column * 4 + 0] = c.x
            flat[column * 4 + 1] = c.y
            flat[column * 4 + 2] = c.z
            flat[column * 4 + 3] = c.w
        }
        return flat.allSatisfy(\.isFinite) ? flat : nil
    }
}

enum MotionError: LocalizedError {
    case notAuthorized(String)

    var errorDescription: String? {
        switch self {
        case let .notAuthorized(text): return text
        }
    }
}
