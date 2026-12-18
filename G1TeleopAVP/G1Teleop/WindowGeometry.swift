import simd

enum SpatialItem: String, CaseIterable, Identifiable, Sendable {
    case front, panel

    static let videoWindows: [Self] = [.front]

    /// 跟随模式与系统窗口采用相同的方位。
    var defaultCenter: SIMD3<Float> {
        switch self {
        case .front: [0, 0, -1.80]
        case .panel: [0, -0.36, -1.10]
        }
    }

    var id: String { rawValue }
    var name: String {
        switch self {
        case .front: "前向广角"
        case .panel: "控制面板"
        }
    }
}

enum WindowCorner: CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
    var signs: SIMD2<Float> {
        switch self {
        case .topLeft: [-1, 1]
        case .topRight: [1, 1]
        case .bottomLeft: [-1, -1]
        case .bottomRight: [1, -1]
        }
    }
}

/// 窗口正面为 +Z。随头坐标系可俯仰，upAxis 表示其局部坐标中的重力反方向。
struct WindowGeometry {
    typealias Point = SIMD3<Float>
    static let cameraSize = SIMD2<Float>(0.80, 0.80 * 480 / 848)
    static let cameraScale: ClosedRange<Float> = 0.45...3.5
    static let panelWidth: Float = 0.84

    let center: Point
    let rotation: simd_quatf
    let scale: Float

    /// 保留头显的平移和完整视线方向，只去掉绕视线的侧倾。
    /// 直视正上方或正下方时，沿用之前的水平右轴，避免横向翻转。
    static func followPose(_ pose: simd_float4x4, previous: simd_float4x4?) -> simd_float4x4 {
        let raw = Point(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
        guard simd_length_squared(raw) > 0.0001 else { return previous ?? matrix_identity_float4x4 }
        var back = simd_normalize(raw)
        var right = simd_cross(Point(0, 1, 0), back)
        if simd_length_squared(right) < 0.0004 {
            let prior = (previous ?? pose).columns.0
            right = Point(prior.x, 0, prior.z)
            if simd_length_squared(right) < 0.0001 { right = [1, 0, 0] }
            right = simd_normalize(right)
            back = simd_normalize(back - right * simd_dot(back, right))
        } else {
            right = simd_normalize(right)
        }
        let up = simd_cross(back, right)
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), pose.columns.3))
    }

    /// 输入使用 ARKit 米制坐标，返回窗口上的点和透视倍率。
    static func project(_ position: Point, eye: SIMD4<Float>, matrix: simd_float4x4) -> Point? {
        let direction = matrix * SIMD4(position, 1) - eye
        guard direction.z < -0.001 else { return nil }
        let ratio = -eye.z / direction.z
        guard ratio > 0, ratio.isFinite, ratio < 40 else { return nil }
        return Point(eye.x + ratio * direction.x, eye.y + ratio * direction.y, ratio)
    }

    static func facing(_ viewer: Point, from center: Point, fallback: simd_quatf, upAxis: Point = [0, 1, 0]) -> simd_quatf {
        let delta = viewer - center
        guard simd_length_squared(delta) > 0.0001 else { return fallback }
        let forward = simd_normalize(delta)
        let side = simd_cross(upAxis, forward)
        guard simd_length_squared(side) > 0.0001 else { return fallback }
        let right = simd_normalize(side)
        let up = simd_cross(forward, right)
        return simd_quatf(simd_float3x3(columns: (right, up, forward)))
    }

    /// 跟随模式下直接使用三维抓取点，不锁定半径。摆高时向下、摆低时向上，
    /// 始终以重力决定横边，不读佩戴者的侧倾角。
    func moved(start: Point, current: Point, upAxis: Point = [0, 1, 0]) -> Self {
        let delta = current - start
        guard simd_length_squared(delta) > 0.0000001 else { return self }
        let grip = rotation.inverse.act(start - center)
        var next = center + delta
        var orientation = rotation
        let progress = min(simd_length(delta) / 0.12, 1)
        for _ in 0..<4 {
            next.z = min(next.z, -0.48)
            let target = Self.facing(.zero, from: next, fallback: rotation, upAxis: upAxis)
            let blend = simd_slerp(rotation, target, progress)
            // 和松手后的逐帧姿态校正一致，短距离拖动也不会在松手后突然转正。
            orientation = Self.facing(blend.act([0, 0, 1]), from: .zero, fallback: blend, upAxis: upAxis)
            next = current - orientation.act(grip)
        }
        next.z = min(next.z, -0.48)
        return Self(center: next, rotation: orientation, scale: scale)
    }

    /// 把捏取射线交点投影到窗口平面对角线。缩放过程中对角点和宽高比保持不变。
    func resize(corner: WindowCorner, size: SIMD2<Float>, limits: ClosedRange<Float>,
                start: Point, current: Point, initialEye: Point, eye: Point) -> Self {
        let normal = rotation.act(Point(0, 0, 1))
        func project(_ p: Point, eye: Point) -> Point? {
            let dir = p - eye
            let denominator = simd_dot(dir, normal)
            guard abs(denominator) > 0.001 else { return nil }
            let t = simd_dot(center - eye, normal) / denominator
            guard t.isFinite, t > 0 else { return nil }
            return eye + dir * t
        }
        guard let a = project(start, eye: initialEye), let b = project(current, eye: eye) else { return self }
        let diagonal = rotation.act(Point(size * corner.signs, 0))
        let square = simd_length_squared(diagonal)
        guard square > 0.0001 else { return self }
        let target = scale + simd_dot(b - a, diagonal) / square
        let result = min(max(target, limits.lowerBound), limits.upperBound)
        return Self(center: center + diagonal * ((result - scale) / 2), rotation: rotation, scale: result)
    }
}

/// 只存抓取那一刻的窗口、头部变换和场景中的捏取点。每帧从原始数据重算，
/// 头部和手部的更新先后顺序不会累积误差，也无需在结束时重新挂载实体。
struct WindowDrag {
    typealias Point = WindowGeometry.Point
    let initial: WindowGeometry
    let initialViewer: simd_float4x4
    let start: Point
    var current: Point

    func placement(viewer: simd_float4x4, item: SpatialItem, corner: WindowCorner?) -> WindowGeometry {
        let local = viewer.inverse
        let relative = local * initialViewer
        func point(_ matrix: simd_float4x4, _ p: Point) -> Point {
            let v = matrix * SIMD4(p, 1)
            return Point(v.x, v.y, v.z)
        }
        let base = WindowGeometry(center: point(relative, initial.center),
                                  rotation: simd_quatf(relative) * initial.rotation, scale: initial.scale)
        let a = point(local, start)
        let b = point(local, current)
        if let corner, item != .panel {
            return base.resize(corner: corner, size: WindowGeometry.cameraSize, limits: WindowGeometry.cameraScale,
                               start: a, current: b, initialEye: point(relative, .zero), eye: .zero)
        }
        return base.moved(start: a, current: b, upAxis: simd_quatf(viewer).inverse.act([0, 1, 0]))
    }
}
