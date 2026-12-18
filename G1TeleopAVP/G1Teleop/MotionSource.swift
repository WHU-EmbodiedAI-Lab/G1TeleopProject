//
//  MotionSource.swift
//  G1Teleop
//
//  visionOS 原生动捕：ARKit 手部骨骼 + 头显位姿。
//
//  为什么能替掉网页版的 WebXR：
//  WebXR 交给网页的是 25 个关节的 4x4 位姿（OpenXR 约定：右手系、Y 朝上、
//  -Z 朝前，local-floor 参考系，列主序 16 个 float）。ARKit 的世界坐标系是
//  同一套约定，所以矩阵可以原样塞进 vuer 的 poses 数组，不需要任何变换——
//  坐标系换算全部由PC2 的运动控制模块 完成。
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

    /// 复用已计算的世界坐标。仅用于渲染的可见性掩码不改变上行数据。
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

    /// 腕部朝向补偿：ARKit 与 WebXR 的腕关节轴向如果整体差一个固定旋转，
    /// 用它对「腕关节」的旋转做后乘修正（平移不受影响，手臂到达不会变）。
    /// 手动模式下由界面下拉框指定，用于排查。
    private var wristFix = matrix_identity_float3x3

    /// 自动模式：从解剖结构量出腕关节本地轴向，吸附到轴对齐旋转后自动补偿。
    /// ARKit 的关节轴向 Apple 没有公开文档，而PC2 运动控制模块 是按
    /// WebXR/OpenXR 手部关节约定写的（-Z 沿骨骼指向指尖、-Y 从掌心向外），
    /// 所以这里不猜，直接量。
    var autoWristFix = true
    private var autoFix: [Bool: simd_float3x3] = [:]
    private(set) var autoFixText = "未校准"

    func setWristFix(_ fix: simd_float3x3) {
        wristFix = fix
    }

    /// 清掉已量出的结果，下次采样重新测量
    func resetAutoWristFix() {
        autoFix.removeAll()
        autoFixText = "未校准"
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

        // 重建一套全新的 session / provider（旧的已被 stop，不能复用）
        session = ARKitSession()
        handTracking = HandTrackingProvider()
        worldTracking = WorldTrackingProvider()
        leftKeypoints = nil
        rightKeypoints = nil
        leftPoses = nil
        rightPoses = nil
        lastLeftTimestamp = -1
        lastRightTimestamp = -1

        let auth = await session.requestAuthorization(for: [.handTracking, .worldSensing])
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
            try await session.run([handTracking, worldTracking])
            handTrackingReady = true
            worldTrackingReady = true
            log("ARKit 已启动：手部追踪 + 世界感知")
        } catch {
            log("world 一路失败（\(error.localizedDescription)），回退为仅手部追踪")
            do {
                if handTracking.state != .running {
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
        print("[G1][Motion] \(text)")
    }

    func stop() {
        isRunning = false
        anchorTask?.cancel()
        anchorTask = nil
        trackingGeneration &+= 1
        leftAnchorPresent = false
        rightAnchorPresent = false
        handTrackingReady = false
        worldTrackingReady = false
        leftKeypoints = nil
        rightKeypoints = nil
        leftPoses = nil
        rightPoses = nil
        leftTracked = false
        rightTracked = false
        lastLeftTimestamp = -1
        lastRightTimestamp = -1
        session.stop()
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
        return UplinkObservation.staleHands(left: lastLeftTimestamp, right: lastRightTimestamp,
                                            now: CACurrentMediaTime())
    }

    var handsFresh: Bool {
        isRunning && handTrackingReady && handTracking.state == .running &&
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
                    if self.firstAnchorIssue == nil {
                        self.firstAnchorIssue = UplinkObservation.anchor(
                            left: left, removed: update.event == .removed, tracked: anchor.isTracked,
                            skeleton: anchor.handSkeleton != nil, timestamp: anchor.timestamp, previous: previous)
                    }
                }
                if left { self.leftAnchorPresent = valid } else { self.rightAnchorPresent = valid }
                if !valid {
                    if left {
                        self.leftTracked = false
                        self.leftPoses = nil
                        self.leftKeypoints = nil
                    } else {
                        self.rightTracked = false
                        self.rightPoses = nil
                        self.rightKeypoints = nil
                    }
                    continue
                }
                self.absorb(anchor)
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

    private func absorb(_ anchor: HandAnchor) {
        let isLeft = anchor.chirality == .left
        guard anchor.isTracked, let skeleton = anchor.handSkeleton else {
            if isLeft {
                leftTracked = false
                leftKeypoints = nil
            } else {
                rightTracked = false
                rightKeypoints = nil
            }
            return
        }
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
            if collectsKeypoints && joint.isTracked && p.x.isFinite && p.y.isFinite && p.z.isFinite {
                visibleMask |= 1 << index
            }
        }
        if collectsKeypoints {
            let frame = KeypointFrame(positions: positions, visibleMask: visibleMask, timestamp: anchor.timestamp)
            if isLeft { leftKeypoints = frame } else { rightKeypoints = frame }
        }

        // 中指指尖(14) 到腕(0) 的距离，手指伸直约 8~10 cm，握拳约 4~5 cm
        let fingerCm = simd_length(positions[14] - positions[0]) * 100
        if isLeft { leftFingerCm = fingerCm } else { rightFingerCm = fingerCm }

        // 腕关节朝向校正：先量（若还没量过），再后乘到腕关节矩阵上。
        // 只改腕关节、不改其余 24 个关节的平移 —— 平移是物理点，
        // 本身不含坐标系约定；手指重定向会因为腕部坐标系对齐而自动变正确。
        let fix: simd_float3x3
        if autoWristFix {
            if let locked = autoFix[isLeft] {
                fix = locked
            } else if let measured = measureWristFix(wrist: worlds[0], positions: positions, isLeft: isLeft) {
                autoFix[isLeft] = measured
                let side = isLeft ? "左" : "右"
                autoFixText = "左\(Self.describe(autoFix[true])) 右\(Self.describe(autoFix[false]))"
                log("腕部自动校准[\(side)]：\(Self.describe(measured))")
                fix = measured
            } else {
                fix = matrix_identity_float3x3
            }
        } else {
            fix = wristFix
        }

        if fix != matrix_identity_float3x3 {
            var fix4 = matrix_identity_float4x4
            fix4.columns.0 = SIMD4(fix.columns.0, 0)
            fix4.columns.1 = SIMD4(fix.columns.1, 0)
            fix4.columns.2 = SIMD4(fix.columns.2, 0)
            worlds[0] = worlds[0] * fix4
        }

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
            leftPoses = poses
            leftState = state
            leftTracked = true
            lastLeftTimestamp = anchor.timestamp
        } else {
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

    // MARK: - 腕关节坐标系校准

    /// 从解剖结构反解「腕关节本地坐标系」的实际轴向。
    ///
    /// 用两个与约定无关的解剖方向做基准：
    ///   d = 腕 → 中指掌指关节   （沿骨骼，指向指尖）
    ///   u = 食指掌骨 → 小指掌骨 （横跨掌面，指向拇指侧）
    /// 把两者转到腕关节本地坐标系后，按 OpenXR/WebXR 的约定
    /// （骨骼方向 = -Z，掌心向外 = -Y）组成目标基，取两者的差当作校正量。
    ///
    /// 实测（用 HandVector 仓库里 8 组真实 ARKit 关节变换离线验证）：
    ///   ARKit 腕关节本地系是「+X 沿骨骼、掌心向外 = +Y」，
    ///   与 WebXR 差一个绕 (1,0,-1) 轴 180° 的旋转 —— 不是单轴 90°，
    ///   所以界面上那几个固定档位怎么试都对不上。
    ///
    /// 结果吸附到最近的「轴对齐旋转」（立方体旋转群 24 个元素，
    /// 已经包含上面的面对角线 180°），这样测量噪声不会让画面抖。
    private func measureWristFix(wrist: simd_float4x4,
                                 positions: [SIMD3<Float>],
                                 isLeft: Bool) -> simd_float3x3? {
        let dWorld = positions[11] - positions[0]
        let uWorld = positions[5] - positions[20]
        guard simd_length(dWorld) > 0.03, simd_length(uWorld) > 0.02 else { return nil }

        let r = simd_float3x3(
            SIMD3(wrist.columns.0.x, wrist.columns.0.y, wrist.columns.0.z),
            SIMD3(wrist.columns.1.x, wrist.columns.1.y, wrist.columns.1.z),
            SIMD3(wrist.columns.2.x, wrist.columns.2.y, wrist.columns.2.z)
        )
        let rt = r.transpose

        let d = simd_normalize(rt * dWorld)
        var u = rt * uWorld
        u -= d * simd_dot(u, d)                    // 去掉沿骨骼的分量，只留横跨掌面
        guard simd_length(u) > 1e-3 else { return nil }
        u = simd_normalize(u)

        // 掌心向外：右手 = -(d × u)，左手 = +(d × u)（左右手互为镜像）
        let palmOut = (isLeft ? 1.0 : -1.0) * simd_normalize(simd_cross(d, u))

        // 目标约定：Z = -骨骼方向，Y = -掌心向外，X = Y × Z
        let zAxis = -d
        let yAxis = -palmOut
        let xAxis = simd_normalize(simd_cross(yAxis, zAxis))

        // 吸附并要求贴合：手指张开程度不理想时这一帧不可信，等下一帧再来
        let measured = simd_float3x3(columns: (xAxis, yAxis, zAxis))
        let snapped = Self.snapToAxisAligned(measured)
        var residual: Float = 0
        for i in 0 ..< 3 { residual = max(residual, simd_length(snapped[i] - measured[i])) }
        guard residual < 0.25 else {
            log("腕部校准取样不理想（残差 \(String(format: "%.2f", residual))），继续等下一帧")
            return nil
        }
        return snapped
    }

    /// 在 24 个「带符号置换且行列式为 +1」的旋转里挑最贴合的那个
    private static func snapToAxisAligned(_ m: simd_float3x3) -> simd_float3x3 {
        let perms: [[Int]] = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var best = matrix_identity_float3x3
        var bestScore = -Float.greatestFiniteMagnitude
        for p in perms {
            for mask in 0 ..< 8 {
                let signs = [Float(mask & 1 == 0 ? 1 : -1),
                             Float(mask & 2 == 0 ? 1 : -1),
                             Float(mask & 4 == 0 ? 1 : -1)]
                var cols = [SIMD3<Float>]()
                for i in 0 ..< 3 {
                    var v = SIMD3<Float>(repeating: 0)
                    v[p[i]] = signs[i]
                    cols.append(v)
                }
                let cand = simd_float3x3(columns: (cols[0], cols[1], cols[2]))
                // 行列式必须为 +1（纯旋转，不含镜像）
                guard simd_determinant(cand) > 0.5 else { continue }
                var score: Float = 0
                for i in 0 ..< 3 { score += simd_dot(cand[i], m[i]) }
                if score > bestScore { bestScore = score; best = cand }
            }
        }
        return best
    }

    /// 把校正量写成可读文字：坐标轴上的写成「X+90°」，斜轴写成「斜轴180°(+1,0,-1)」
    private static func describe(_ m: simd_float3x3?) -> String {
        guard let m else { return "—" }
        if m == matrix_identity_float3x3 { return "无" }

        let tr = m[0][0] + m[1][1] + m[2][2]
        let cosT = max(-1, min(1, (tr - 1) / 2))
        let deg = acos(cosT) * 180 / .pi
        if deg < 1 { return "无" }

        // 轴角提取。sinθ 接近 0（即 180°）时改用对角元取轴
        let v = SIMD3<Float>(m[1][2] - m[2][1], m[2][0] - m[0][2], m[0][1] - m[1][0])
        let sinT = simd_length(v) / 2
        var axis: SIMD3<Float>
        if sinT > 0.01 {
            axis = simd_normalize(v)
        } else {
            let diag = SIMD3<Float>(m[0][0], m[1][1], m[2][2])
            let k = diag.x >= diag.y ? (diag.x >= diag.z ? 0 : 2) : (diag.y >= diag.z ? 1 : 2)
            var n = SIMD3<Float>(repeating: 0)
            n[k] = max(0, ((diag[k] + 1) / 2)).squareRoot()
            guard n[k] > 1e-4 else { return "复合" }
            for j in 0 ..< 3 where j != k { n[j] = m[k][j] / (2 * n[k]) }
            axis = simd_normalize(n)
        }

        let names = ["X", "Y", "Z"]
        for i in 0 ..< 3 {
            if abs(abs(axis[i]) - 1) < 0.01 {
                if abs(deg - 180) < 1 { return "\(names[i])180°" }
                let sign = (axis[i] > 0 ? "+" : "−")
                return "\(names[i])\(sign)\(Int(deg.rounded()))°"
            }
        }
        let a = String(format: "%+.0f,%+.0f,%+.0f", axis.x, axis.y, axis.z)
        return "斜轴\(Int(deg.rounded()))°(\(a))"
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
