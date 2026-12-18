//
//  MotionSource.swift
//  G1Teleop
//
//  visionOS 原生动捕：ARKit 手部骨骼 + 头显位姿。
//
//  为什么能替掉网页版的 WebXR：
//  WebXR 交给网页的是 25 个关节的 4x4 位姿（OpenXR 约定：右手系、Y 朝上、
//  -Z 朝前，local-floor 参考系，列主序 16 个 float）。ARKit 的世界坐标系是
//  同一套世界坐标约定。手腕的本地轴向通过掌骨关节换算为 OpenXR 约定。
//
//  关节顺序必须与 vuer 客户端 HAND_MODEL_JOINT_KEYS 完全一致：
//    wrist, thumb×4, index×5, middle×5, ring×5, pinky×5
//  ARKit 的 HandSkeleton 有同名 25 个关节，一一对应。
//
//  采样策略：不订阅 anchorUpdates，而是在每个发送周期（10~11 ms）读一次
//  latestAnchors —— 永远拿最新一帧，天然不会积压。手部锚点自带 timestamp，
//  用它统计真实「动捕帧率」（visionOS 手追踪本身是 30~90 Hz 之间浮动的）。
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
    private(set) var headMatrix: [Float]?
    private(set) var leftTracked = false
    private(set) var rightTracked = false

    /// 累计手部新帧数（每个新 timestamp 记一次），用于统计动捕 Hz
    private(set) var totalHandUpdates = 0
    private var lastLeftTimestamp: TimeInterval = -1
    private var lastRightTimestamp: TimeInterval = -1

    // latestAnchors 读过后可能暂时为空，允许跨越数个采样帧。
    private var lastTrackedArrival: [Bool: CFTimeInterval] = [:]
    private static let maxHandAge: CFTimeInterval = 0.2

    // 留存的是相对当前手部锚点的姿态，手移动时不会冻结在旧的世界位置。
    private var lastJointTransforms: [Bool: [simd_float4x4?]] = [:]
    private var leftFingerMapping = BrainCoFingerMapping()
    private var rightFingerMapping = BrainCoFingerMapping()
    var useBrainCoFingerMapping = true {
        didSet {
            guard oldValue != useBrainCoFingerMapping else { return }
            leftFingerMapping = BrainCoFingerMapping()
            rightFingerMapping = BrainCoFingerMapping()
            clearOutput(isLeft: true)
            clearOutput(isLeft: false)
        }
    }

    var onRawAnchor: ((HandAnchor) -> Void)?
    var isRunning = false

    /// 腕部朝向补偿：ARKit 与 WebXR 的腕关节轴向如果整体差一个固定旋转，
    /// 用它对「腕关节」的旋转做后乘修正（平移不受影响，手臂到达不会变）。
    /// 手动模式下由界面下拉框指定，用于排查。
    private var wristFix = matrix_identity_float3x3

    var autoWristFix = true
    private var leftWristFrame = PalmWristFrame()
    private var rightWristFrame = PalmWristFrame()
    var autoFixText: String {
        func source(_ frame: PalmWristFrame, _ tracked: Bool) -> String {
            guard tracked else { return "等待" }
            return frame.usedKnuckles ? "掌骨" : "腕追踪"
        }
        return "左\(source(leftWristFrame, leftTracked)) 右\(source(rightWristFrame, rightTracked))"
    }

    func setWristFix(_ fix: simd_float3x3) {
        wristFix = fix
    }

    func resetAutoWristFix() {
        leftWristFrame = PalmWristFrame()
        rightWristFrame = PalmWristFrame()
    }

    // MARK: 生命周期

    /// 两路能力分别记录，界面与日志都能看出哪一路没起来
    private(set) var handTrackingReady = false
    private(set) var worldTrackingReady = false
    /// 启动失败原因（不抛给上层，方便界面上直接显示）
    private(set) var startFailure: String?

    func start() async throws {
        guard !isRunning, !starting else { return }
        starting = true
        defer { starting = false }
        startFailure = nil
        guard HandTrackingProvider.isSupported else {
            throw MotionError.notAuthorized("当前设备不支持手部追踪，请在 Vision Pro 真机上进入遥操")
        }

        // 重建一套全新的 session / provider（旧的已被 stop，不能复用）
        session = ARKitSession()
        handTracking = HandTrackingProvider()
        worldTracking = WorldTrackingProvider()
        resetTrackingFrames()

        let auth = await session.requestAuthorization(for: [.handTracking, .worldSensing])
        try Task.checkCancellation()
        log("授权 hand=\(String(describing: auth[.handTracking])) world=\(String(describing: auth[.worldSensing]))")
        if let hand = auth[.handTracking], hand != .allowed {
            startFailure = "手部追踪权限未授予（\(hand)），请到 设置 > 隐私与安全 > 手部追踪 里打开"
            log(startFailure!)
            throw MotionError.notAuthorized(startFailure!)
        }

        // 关键：两路解耦。
        // 世界感知（头显位姿）在 .full 沉浸下可能拿不到授权或不受支持，
        // 一旦把它和手部追踪塞进同一次 run()，它一失败就把动捕整体带崩 ——
        // 表现就是机器人一帧都收不到。手部追踪失败才真的没法遥操。
        do {
            if WorldTrackingProvider.isSupported && auth[.worldSensing] != .denied {
                try await session.run([handTracking, worldTracking])
                worldTrackingReady = true
            } else {
                try await session.run([handTracking])
                worldTrackingReady = false
            }
            handTrackingReady = true
        } catch {
            log("world 一路失败（\(error.localizedDescription)），回退为仅手部追踪")
            do {
                try Task.checkCancellation()
                if handTracking.state != .running {
                    // 失败的组合可能已使 provider 停止。ARKit 需要一个全新的 provider。
                    session.stop()
                    session = ARKitSession()
                    handTracking = HandTrackingProvider()
                    try await session.run([handTracking])
                }
                handTrackingReady = true
                worldTrackingReady = false
                log("ARKit 已启动：仅手部追踪（无头显位姿，手臂位移会少一层头→腰换算）")
            } catch {
                handTrackingReady = false
                worldTrackingReady = false
                startFailure = "手部追踪启动失败：\(error.localizedDescription)"
                log(startFailure!)
                throw MotionError.notAuthorized(startFailure!)
            }
        }

        isRunning = true
        log("动捕就绪 running=\(isRunning) hands=\(handTrackingReady) world=\(worldTrackingReady)")
    }

    /// 打点到系统日志，真机上用 `devicectl --console` 或 Xcode 控制台都能看到
    private func log(_ text: String) {
        print("[G1][Motion] \(text)")
    }

    func stop() {
        isRunning = false
        handTrackingReady = false
        worldTrackingReady = false
        resetTrackingFrames()
        session.stop()
    }

    private func resetTrackingFrames() {
        clearHand(isLeft: true)
        clearHand(isLeft: false)
        headMatrix = nil
        leftAnchorPresent = false
        rightAnchorPresent = false
        lastLeftTimestamp = -1
        lastRightTimestamp = -1
        resetAutoWristFix()
    }

    // MARK: 每个发送周期采一次

    /// 锚点「是否存在」与「是否被追踪」要分开看：
    /// 有锚点但 isTracked=false，说明手在视野外/被遮挡；
    /// 连锚点都没有，说明 provider 根本没在出数据。
    private(set) var leftAnchorPresent = false
    private(set) var rightAnchorPresent = false

    func sample() {
        guard isRunning else { return }
        sampleHead()

        let anchors = handTracking.latestAnchors
        let now = CACurrentMediaTime()
        leftAnchorPresent = anchors.leftHand != nil
        rightAnchorPresent = anchors.rightHand != nil
        if let left = anchors.leftHand { absorb(left, now: now) }
        if let right = anchors.rightHand { absorb(right, now: now) }
        if let arrival = lastTrackedArrival[true], now - arrival > Self.maxHandAge { clearHand(isLeft: true) }
        if let arrival = lastTrackedArrival[false], now - arrival > Self.maxHandAge { clearHand(isLeft: false) }
    }

    private func clearHand(isLeft: Bool) {
        lastTrackedArrival.removeValue(forKey: isLeft)
        lastJointTransforms.removeValue(forKey: isLeft)
        if isLeft {
            leftFingerMapping = BrainCoFingerMapping()
        } else {
            rightFingerMapping = BrainCoFingerMapping()
        }
        clearOutput(isLeft: isLeft)
    }

    private func clearOutput(isLeft: Bool) {
        if isLeft {
            leftPoses = nil
            leftTracked = false
        } else {
            rightPoses = nil
            rightTracked = false
        }
    }

    private func absorb(_ anchor: HandAnchor, now: CFTimeInterval) {
        onRawAnchor?(anchor)
        let isLeft = anchor.chirality == .left
        guard anchor.isTracked, let skeleton = anchor.handSkeleton,
              skeleton.joint(.wrist).isTracked else {
            clearHand(isLeft: isLeft)
            return
        }
        let previous = isLeft ? lastLeftTimestamp : lastRightTimestamp
        guard anchor.timestamp > previous else { return }
        if isLeft { lastLeftTimestamp = anchor.timestamp } else { lastRightTimestamp = anchor.timestamp }
        lastTrackedArrival[isLeft] = now

        var poses = [Float](repeating: 0, count: VuerProtocol.floatsPerHand)
        var positions = [SIMD3<Float>](repeating: .zero, count: VuerProtocol.jointsPerHand)
        let anchorMatrix = anchor.originFromAnchorTransform
        var worlds = [simd_float4x4](repeating: matrix_identity_float4x4, count: VuerProtocol.jointsPerHand)

        var tracked = [Bool](repeating: false, count: VuerProtocol.jointsPerHand)
        var lastLocal = lastJointTransforms[isLeft] ?? [simd_float4x4?](repeating: nil, count: VuerProtocol.jointsPerHand)
        for (index, name) in Self.jointOrder.enumerated() {
            let joint = skeleton.joint(name)
            let local = joint.anchorFromJointTransform
            let finite = Self.isFinite(local)
            tracked[index] = joint.isTracked && finite
            if tracked[index] { lastLocal[index] = local }
            // ARKit may provide a finite inferred pose for an occluded joint. Preserve
            // it for raw mode and for a plausible tip before the first measured bend.
            worlds[index] = anchorMatrix * (finite ? local : lastLocal[index] ?? local)
            positions[index] = SIMD3(worlds[index].columns.3.x, worlds[index].columns.3.y, worlds[index].columns.3.z)
        }

        lastJointTransforms[isLeft] = lastLocal
        guard tracked[0], Self.isFinite(worlds[0]) else {
            clearHand(isLeft: isLeft)
            return
        }
        let wrist = worlds[0]
        let raw = simd_float3x3(columns: (
            SIMD3(wrist[0].x, wrist[0].y, wrist[0].z),
            SIMD3(wrist[1].x, wrist[1].y, wrist[1].z),
            SIMD3(wrist[2].x, wrist[2].y, wrist[2].z)
        ))
        let rotation: simd_float3x3
        if autoWristFix {
            // 用掌指关节而非指尖或挤在腕部的掌骨根。握拳时这几个点仍在掌部。
            func trackedPoint(_ index: Int) -> SIMD3<Float>? {
                tracked[index] ? positions[index] : nil
            }
            var frame = isLeft ? leftWristFrame : rightWristFrame
            guard let basis = frame.orientation(
                wrist: raw, position: positions[0],
                indexKnuckle: trackedPoint(6),
                middleKnuckle: trackedPoint(11),
                ringKnuckle: trackedPoint(16),
                littleKnuckle: trackedPoint(21),
                isLeft: isLeft
            ) else {
                clearHand(isLeft: isLeft)
                return
            }
            rotation = basis
            if isLeft { leftWristFrame = frame } else { rightWristFrame = frame }
        } else {
            rotation = raw * wristFix
        }
        worlds[0].columns.0 = SIMD4(rotation.columns.0, 0)
        worlds[0].columns.1 = SIMD4(rotation.columns.1, 0)
        worlds[0].columns.2 = SIMD4(rotation.columns.2, 0)

        if useBrainCoFingerMapping {
            let ready: Bool
            if isLeft {
                ready = leftFingerMapping.update(worlds: &worlds, tracked: tracked, isLeft: true)
            } else {
                ready = rightFingerMapping.update(worlds: &worlds, tracked: tracked, isLeft: false)
            }
            // The mapper keeps any measurements it could make while other digits were hidden.
            guard ready else {
                clearOutput(isLeft: isLeft)
                return
            }
        }

        for index in 0 ..< VuerProtocol.jointsPerHand {
            let base = index * 16
            // 列主序展开，与 three.js / WebXR 的 matrix.elements 排列一致
            for column in 0 ..< 4 {
                let c = worlds[index][column]
                guard c.x.isFinite, c.y.isFinite, c.z.isFinite, c.w.isFinite else {
                    clearOutput(isLeft: isLeft)
                    return
                }
                poses[base + column * 4 + 0] = c.x
                poses[base + column * 4 + 1] = c.y
                poses[base + column * 4 + 2] = c.z
                poses[base + column * 4 + 3] = c.w
            }
        }

        let state = Self.makeState(positions: positions)
        if isLeft {
            leftPoses = poses
            leftState = state
            leftTracked = true
        } else {
            rightPoses = poses
            rightState = state
            rightTracked = true
        }
        totalHandUpdates &+= 1
    }

    private static func isFinite(_ matrix: simd_float4x4) -> Bool {
        for c in 0..<4 {
            let v = matrix[c]
            if !v.x.isFinite || !v.y.isFinite || !v.z.isFinite || !v.w.isFinite { return false }
        }
        return true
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

    private func sampleHead() {
        guard worldTrackingReady, let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()),
              anchor.isTracked
        else { return }
        let m = anchor.originFromAnchorTransform
        var flat = [Float](repeating: 0, count: 16)
        for column in 0 ..< 4 {
            let c = m[column]
            flat[column * 4 + 0] = c.x
            flat[column * 4 + 1] = c.y
            flat[column * 4 + 2] = c.z
            flat[column * 4 + 3] = c.w
        }
        headMatrix = flat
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
