// xcrun swiftc G1Teleop/WindowGeometry.swift tools/test_window_geometry.swift -o build-sim/test-window-geometry
import simd

@main
struct WindowGeometryTests {
    typealias V = SIMD3<Float>
    static let x = V(1, 0, 0)
    static let y = V(0, 1, 0)
    static let z = V(0, 0, 1)
    static let identity = simd_quatf(angle: 0, axis: y)

    static func check(_ actual: V, _ expected: V, line: UInt = #line) {
        precondition(simd_distance(actual, expected) < 0.0001, "Mismatch at \(line): \(actual) vs \(expected)")
    }

    static func checkFollow(turn: simd_quatf, eye: V) -> Int {
        var count = 0
        for angle: Float in [-0.95, -0.35, 0, 0.35, 0.95] {
            let expected = turn * simd_quatf(angle: angle, axis: x)
            for roll: Float in [-0.57, 0, 0.57] {
                var head = simd_float4x4(expected * simd_quatf(angle: roll, axis: z))
                head.columns.3 = SIMD4(eye, 1)
                let pose = WindowGeometry.followPose(head, previous: nil)
                check(pose.columns.0.xyz, turn.act(x))
                check(pose.columns.1.xyz, expected.act(y))
                check(pose.columns.2.xyz, expected.act(z))
                check(pose.columns.3.xyz, eye)
                let follow = simd_quatf(pose)
                let localUp = follow.inverse.act(y)
                for item in SpatialItem.allCases {
                    let p = item.defaultCenter
                    let center = (pose * SIMD4(p, 1)).xyz
                    check(center, eye + expected.act(p))
                    // 同一个面板在抬头、低头时都应离开原来的高度，歪头不影响横边。
                    if angle != 0 {
                        precondition((center.y - eye.y - p.y) * angle > 0)
                    }
                    let local = WindowGeometry.facing(.zero, from: p, fallback: identity, upAxis: localUp)
                    let world = follow * local
                    check(world.act(z), simd_normalize(eye - center))
                    precondition(abs(world.act(x).y) < 0.0001 && world.act(y).y > 0)
                    // 逐帧按前一帧的法向更新横边，不能引入额外旋转。
                    let corrected = WindowGeometry.facing(local.act(z), from: .zero, fallback: local, upAxis: localUp)
                    check(corrected.act(x), local.act(x))
                }
                count += 1
            }
        }
        // 正上方与正下方的水平投影退化，保留上一次的水平右轴，俯仰仍跟随视线。
        let previous = simd_float4x4(turn * simd_quatf(angle: 1.2, axis: x))
        for sign: Float in [-1, 1] {
            let vertical = simd_float4x4(simd_quatf(angle: sign * .pi / 2, axis: x))
            let pose = WindowGeometry.followPose(vertical, previous: previous)
            check(pose.columns.0.xyz, turn.act(x))
            check(pose.columns.2.xyz, -sign * y)
            count += 1
        }
        return count
    }

    // Emulate hand samples arriving less often than headset poses. The last
    // visible grip must be exactly where the next follow frame starts.
    static func checkRelease() -> Int {
        var count = 0
        let head = simd_quatf(angle: 0.47, axis: y) * simd_quatf(angle: -0.21, axis: x)
        var first = simd_float4x4(head)
        first.columns.3 = SIMD4(0.43, 1.61, -0.38, 1)
        func world(_ pose: simd_float4x4, _ p: V) -> V { (pose * SIMD4(p, 1)).xyz }
        for item in SpatialItem.allCases {
            let center = item.defaultCenter
            let facing = WindowGeometry.facing(.zero, from: center, fallback: identity, upAxis: head.inverse.act(y))
            let scale: Float = item == .panel ? 1 : 1.2
            let base = WindowGeometry(center: center, rotation: facing, scale: scale)
            let grip = V(0.035, item == .panel ? -0.2 : -WindowGeometry.cameraSize.y * scale / 2 - 0.038, 0.008)
            let start = world(first, center + facing.act(grip))
            for sign: Float in [-1, 1] {
                let turn = simd_quatf(angle: 0.14 * sign, axis: y) * simd_quatf(angle: 0.1, axis: x)
                var last = simd_float4x4(head * turn)
                last.columns.3 = first.columns.3 + SIMD4(0.06 * sign, 0.045, -0.02, 0)
                last = WindowGeometry.followPose(last, previous: first)
                for delta: V in [[0.023, -0.031, 0.006], [0.12 * sign, -0.09, 0.04]] {
                    let end = start + delta
                    let drag = WindowDrag(initial: base, initialViewer: first, start: start, current: end)
                    let released = drag.placement(viewer: last, item: item, corner: nil)
                    check(world(last, released.center + released.rotation.act(grip)), end)
                    let next = WindowGeometry.facing(released.rotation.act(z), from: .zero,
                        fallback: released.rotation, upAxis: simd_quatf(last).inverse.act(y))
                    check(world(last, released.center + next.act(grip)), end)
                    check(next.act(x), released.rotation.act(x))
                    precondition(released.scale == scale)
                    // Subsequent motion follows only the new pose delta.
                    var later = last
                    later.columns.3 += SIMD4(0.012, -0.01, 0.008, 0)
                    check(world(later, released.center + next.act(grip)), end + V(0.012, -0.01, 0.008))
                    count += 1
                }
                guard item != .panel else { continue }
                for corner in WindowCorner.allCases {
                    let diag = facing.act(V(WindowGeometry.cameraSize * corner.signs, 0))
                    let opposite = world(first, center - diag * scale / 2)
                    let grip = world(first, center + diag * scale / 2)
                    let end = world(first, center + diag * (scale / 2 + 0.15))
                    let resize = WindowDrag(initial: base, initialViewer: first, start: grip, current: end)
                    let result = resize.placement(viewer: last, item: item, corner: corner)
                    let half = result.rotation.act(V(WindowGeometry.cameraSize * corner.signs, 0)) * result.scale / 2
                    check(world(last, result.center - half), opposite)
                    check(world(last, result.center + half), end)
                    precondition(abs(result.scale - scale - 0.15) < 0.0001)
                    count += 1
                }
            }
        }
        return count
    }

    static func main() {
        let size = WindowGeometry.cameraSize
        let limits = WindowGeometry.cameraScale
        precondition(SpatialItem.videoWindows == [.front])
        precondition(Set(SpatialItem.allCases) == [.front, .panel])
        precondition(abs(size.x / size.y - 848.0 / 480) < 0.0001)
        var poses = 0, drags = 0, resizes = 0
        let front = SpatialItem.front.defaultCenter
        check(front, [0, 0, -1.8])
        precondition(SpatialItem.panel.defaultCenter.y < front.y - size.y / 2)
        // 全沉浸下的原生窗口投影：沿同一条视线移动，投影位置保持不变。
        let viewer = SIMD4<Float>(0, 0, 2, 1)
        check(WindowGeometry.project([0.5, -0.2, 1], eye: viewer, matrix: matrix_identity_float4x4)!, [1, -0.4, 2])
        check(WindowGeometry.project([0.25, -0.1, 1.5], eye: viewer, matrix: matrix_identity_float4x4)!, [1, -0.4, 4])
        precondition(WindowGeometry.project([0, 1, 3], eye: viewer, matrix: matrix_identity_float4x4) == nil)
        for item in SpatialItem.allCases {
            let p = item.defaultCenter
            let rotation = WindowGeometry.facing(.zero, from: p, fallback: identity)
            let base = WindowGeometry(center: p, rotation: rotation, scale: 1)
            let grip = V(0.02, -0.20, 0)
            let touch = p + rotation.act(grip)
            for offset: V in [[-0.1,0.4,0.1], [0.35,-0.16,0], [0.10,0,-0.35], [0,0,0.30]] {
                let end = touch + offset
                let moved = base.moved(start: touch, current: end)
                check(moved.center + moved.rotation.act(grip), end)
                precondition(abs(moved.rotation.act([1,0,0]).y) < 0.00001)
                precondition(simd_dot(moved.rotation.act(z), simd_normalize(-moved.center)) > 0.9999)
                if offset.z > 0.2 { precondition(moved.center.z > p.z + 0.15) }
                drags += 1
            }
        }
        let eye = V(0.8, 1.68, 0.2)
        for yaw: Float in [-2.2, -0.65, 0, 0.53, 2.4] {
            let turn = simd_quatf(angle: yaw, axis: y)
            poses += checkFollow(turn: turn, eye: eye)
            for item in SpatialItem.videoWindows {
                let size = WindowGeometry.cameraSize
                let center = eye + turn.act(item.defaultCenter)
                let facing = WindowGeometry.facing(eye, from: center, fallback: identity)
                let base = WindowGeometry(center: center, rotation: facing, scale: 0.8)
                for corner in WindowCorner.allCases {
                    let diagonal = facing.act(V(size * corner.signs, 0))
                    let opposite = base.center - diagonal * base.scale / 2
                    let start = base.center + diagonal * base.scale / 2
                    for delta: Float in [0, 0.35, -0.15, 4, -2] {
                        let to = start + diagonal * delta
                        let changed = base.resize(corner: corner, size: size, limits: limits,
                                                  start: start, current: eye + (to - eye) * 0.9,
                                                  initialEye: eye, eye: eye)
                        precondition(abs(changed.scale - min(limits.upperBound, max(limits.lowerBound, base.scale + delta))) < 0.0001)
                        check(changed.center - diagonal * changed.scale / 2, opposite)
                        check(changed.rotation.act(y), facing.act(y))
                        let tapped = changed.moved(start: changed.center, current: changed.center)
                        check(tapped.center, changed.center)
                        check(tapped.rotation.act(z), changed.rotation.act(z))
                        resizes += 1
                    }
                }
            }
        }
        print("PASS hand projection, \(poses) follow poses, \(drags) free 3D drags and \(resizes) follow-view corner resizes")
        print("PASS \(checkRelease()) moving-viewer drag and resize releases")
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
