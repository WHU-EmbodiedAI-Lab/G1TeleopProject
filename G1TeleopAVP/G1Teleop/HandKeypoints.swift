//
//  HandKeypoints.swift
//  G1Teleop
//

import Observation
import QuartzCore
import RealityKit
import UIKit
import simd

/// 两手共用球体和圆柱网格，均不添加碰撞体或交互组件。
@MainActor @Observable
final class HandKeypoints {
    /// 与 MotionSource.jointOrder 对齐。沿腕部至各指尖连线，横向连接四指的掌指关节。
    nonisolated static let edges: [(Int, Int)] = [
        (0, 1), (1, 2), (2, 3), (3, 4),
        (0, 5), (5, 6), (6, 7), (7, 8), (8, 9),
        (0, 10), (10, 11), (11, 12), (12, 13), (13, 14),
        (0, 15), (15, 16), (16, 17), (17, 18), (18, 19),
        (0, 20), (20, 21), (21, 22), (22, 23), (23, 24),
        (6, 11), (11, 16), (16, 21),
    ]

    @MainActor
    private final class Skeleton {
        let container = Entity()
        let points: [ModelEntity]
        let bones: [ModelEntity]
        var previous: MotionSource.KeypointFrame?

        init(points: [ModelEntity], bones: [ModelEntity]) {
            self.points = points
            self.bones = bones
            container.isEnabled = false
            for point in points { container.addChild(point) }
            for bone in bones { container.addChild(bone) }
        }
    }

    /// 仅在有效关键点出现或全部消失时更新 SwiftUI 的真实手部显示偏好。
    private(set) var hasCurrentPoints = false
    @ObservationIgnored private var generation = 0
    private let root = Entity()
    @ObservationIgnored private lazy var mesh = MeshResource.generateSphere(radius: 0.0045)
    @ObservationIgnored private lazy var segment = MeshResource.generateCylinder(height: 1, radius: 0.00135)
    @ObservationIgnored private lazy var left = markers(tint: UIColor(red: 0.12, green: 0.91, blue: 1, alpha: 1))
    @ObservationIgnored private lazy var right = markers(tint: UIColor(red: 1, green: 0.57, blue: 0.13, alpha: 1))

    func attach(world: Entity, preview: Entity) {
        #if targetEnvironment(simulator)
        // 重置窗口时一并找回手形样例，样例不参与动捕或发送。
        preview.addChild(root)
        #else
        // 真机坐标已经转换到 ARKit 世界空间，不能再叠加头部锚点的变换。
        if root.parent !== world { world.addChild(root) }
        #endif
    }

    /// 由 SwiftUI .task(id:) 控制生命周期，关闭后不再采集可见性或刷新球体。
    func run(visible: Bool, from motion: MotionSource, overlay: WindowHands) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        hasCurrentPoints = false
        root.isEnabled = visible
        overlay.frame = nil
        #if targetEnvironment(simulator)
        guard visible else { return }
        showPreview(left, side: -1)
        showPreview(right, side: 1)
        hasCurrentPoints = true
        overlay.frame = .init(eye: .zero, left: left.previous, right: right.previous)
        #else
        motion.collectsKeypoints = visible
        guard visible else { return }
        let session = generation
        defer {
            // 快速切换时旧任务可能稍后才退出，避免覆盖下一次开启的状态。
            if generation == session {
                hasCurrentPoints = false
                root.isEnabled = false
                overlay.frame = nil
                motion.collectsKeypoints = false
            }
        }
        while !Task.isCancelled, generation == session {
            let now = CACurrentMediaTime()
            let leftVisible = update(left, motion.leftKeypoints, now: now)
            let rightVisible = update(right, motion.rightKeypoints, now: now)
            let anyVisible = leftVisible || rightVisible
            if hasCurrentPoints != anyVisible { hasCurrentPoints = anyVisible }
            if anyVisible, let pose = motion.currentViewerTransform() {
                let eye = pose.columns.3
                overlay.frame = .init(eye: [eye.x, eye.y, eye.z], left: left.previous, right: right.previous)
            } else if overlay.frame != nil {
                overlay.frame = nil
            }
            do { try await Task.sleep(for: .milliseconds(16)) }
            catch { return }
        }
        #endif
    }

    private func markers(tint: UIColor) -> Skeleton {
        // 在不透明相机画面之后绘制，保留 ARKit 的世界坐标和双眼视差。
        var material = UnlitMaterial(color: tint)
        material.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        material.readsDepth = false
        material.writesDepth = false
        let points = MotionSource.jointOrder.indices.map { index in
            let point = ModelEntity(mesh: mesh, materials: [material])
            point.components.set(ModelSortGroupComponent(group: .planarUIAlwaysInFront, order: 1))
            // 腕部与各指尖略大，便于快速看出手形和捏合状态。
            if index == 0 || index % 5 == 4 { point.scale = .init(repeating: 1.35) }
            return point
        }
        material.blending = .transparent(opacity: .init(floatLiteral: 0.82))
        let bones = Self.edges.map { _ in
            let bone = ModelEntity(mesh: segment, materials: [material])
            bone.components.set(ModelSortGroupComponent(group: .planarUIAlwaysInFront, order: 0))
            return bone
        }
        let skeleton = Skeleton(points: points, bones: bones)
        root.addChild(skeleton.container)
        return skeleton
    }

    #if targetEnvironment(simulator)
    /// 按 MotionSource.jointOrder 排列，单位为毫米。左右手镜像，拇指相对。
    private func showPreview(_ skeleton: Skeleton, side: Float) {
        let hand: [SIMD2<Float>] = [
            [0, 0],
            [-27, 26], [-48, 48], [-65, 63], [-82, 76],
            [-21, 46], [-31, 91], [-38, 127], [-43, 149], [-48, 168],
            [-7, 48], [-10, 94], [-11, 136], [-12, 162], [-13, 183],
            [8, 46], [12, 88], [19, 125], [23, 149], [27, 168],
            [23, 40], [35, 77], [46, 104], [54, 122], [62, 138],
        ]
        let positions = hand.map { SIMD3(side * (0.15 + $0.x / 1000), -0.14 + $0.y / 1000, -0.70) }
        let now = CACurrentMediaTime()
        let frame = MotionSource.KeypointFrame(positions: positions, visibleMask: (1 << hand.count) - 1, timestamp: now)
        _ = update(skeleton, frame, now: now)
    }
    #endif

    private func update(_ hand: Skeleton, _ frame: MotionSource.KeypointFrame?, now: CFTimeInterval) -> Bool {
        // 关键点显示独立于双手上行，渲染时可以保留上帧。
        // 但一只手停止更新超过 200 ms 时，立即隐藏这只手的全部点和线。
        guard let frame, frame.visibleMask != 0, abs(now - frame.timestamp) <= 0.2 else {
            if hand.previous != nil {
                hand.container.isEnabled = false
                hand.previous = nil
            }
            return false
        }
        let previous = hand.previous
        guard frame.timestamp != previous?.timestamp else { return true }
        let mask = frame.visibleMask
        var changed = mask ^ (previous?.visibleMask ?? 0)
        for (index, point) in hand.points.enumerated() {
            let bit: UInt32 = 1 << index
            let visible = mask & bit != 0
            if previous == nil || changed & bit != 0 { point.isEnabled = visible }
            if visible && (changed & bit != 0 || previous?.positions[index] != frame.positions[index]) {
                point.position = frame.positions[index]
                changed |= bit
            }
        }
        for (index, edge) in Self.edges.enumerated() {
            let (from, to) = edge
            let ends: UInt32 = (1 << from) | (1 << to)
            guard previous == nil || changed & ends != 0 else { continue }
            let bone = hand.bones[index]
            guard mask & ends == ends else {
                bone.isEnabled = false
                continue
            }
            let start = frame.positions[from]
            let delta = frame.positions[to] - start
            let length = simd_length(delta)
            guard length.isFinite, length > 0.0001 else {
                bone.isEnabled = false
                continue
            }
            bone.transform = Transform(scale: [1, length, 1],
                                       rotation: simd_quatf(from: [0, 1, 0], to: delta / length),
                                       translation: start + delta * 0.5)
            if !bone.isEnabled { bone.isEnabled = true }
        }
        if previous == nil { hand.container.isEnabled = true }
        hand.previous = frame
        return true
    }
}
