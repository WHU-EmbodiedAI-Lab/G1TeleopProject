import Foundation
import simd

/// One instance per hand. The Vuer/BrainCo receiver only uses wrist and fingertip
/// positions. Encode observed human bends as reachable targets on the robot hand.
struct BrainCoFingerMapping {
    static let tipIndices = [4, 9, 14, 19, 24]
    // Keep measured angular components separately: if the DIP is occluded, a
    // newly observed PIP or MCP still changes the reachable fingertip target.
    private var measurements = Array(repeating: [Float?](repeating: nil, count: 3), count: 5)
    private var observedThumbGaps = [SIMD3<Float>?](repeating: nil, count: 5)
    private var localTips = [SIMD3<Float>?](repeating: nil, count: 5)

    /// The wrist already has its final OpenXR orientation. On success only the
    /// five tips' translations change. The caller resets this cache on hand loss.
    mutating func update(worlds: inout [simd_float4x4], tracked: [Bool], isLeft: Bool) -> Bool {
        guard worlds.count == 25, tracked.count == 25, tracked[0] else { return false }
        let wrist = worlds[0]
        let basis = simd_float3x3(columns: (xyz(wrist[0]), xyz(wrist[1]), xyz(wrist[2])))
        let origin = xyz(wrist[3])
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite,
              abs(simd_determinant(basis) - 1) < 0.05 else { return false }
        let points = worlds.map { xyz($0[3]) }
        let dorsal = basis[1]
        let radial = isLeft ? basis[0] : -basis[0]
        func segment(_ start: Int) -> SIMD3<Float>? {
            guard tracked[start], tracked[start + 1] else { return nil }
            return Self.direction(points[start], points[start + 1])
        }

        for (finger, tip) in Self.tipIndices.enumerated() {
            let first = segment(tip - 3)
            let middle = segment(tip - 2)
            let last = segment(tip - 1)
            if let first {
                if finger == 0 {
                    // Basal sweep from the thumb side across the palm. A 30°
                    // abducted pose is open; 105° represents full opposition.
                    let sweep = Self.angle(first, radial)
                    let fraction = max(0, min(1, (sweep - .pi / 6) / (5 * .pi / 12)))
                    measurements[0][0] = fraction * 1.5184
                } else {
                    // Sideways splay in the palm plane must not close the hand.
                    measurements[finger][0] = max(0, asin(max(-1, min(1, -simd_dot(first, dorsal)))))
                }
            }
            if let first, let middle { measurements[finger][1] = Self.angle(first, middle) }
            if let middle, let last { measurements[finger][2] = Self.angle(middle, last) }
            let angles = measurements[finger]
            if let base = angles[0], let proximal = angles[1], let distal = angles[2] {
                // Each robot finger is mechanically coupled. Preserve the total
                // observed bend even when a straight MCP accompanies a flexed PIP.
                let flex = finger == 0 ? (proximal + distal) / 2 : (base + proximal + distal) / (1 + Self.distalRatio)
                localTips[finger] = Self.localTip(finger: finger, flex: flex, opposition: base, isLeft: isLeft)
                continue
            }

            // Retain the original SDK endpoint for this finger until its bends
            // can be observed. visionOS also predicts landmarks; accept a predicted
            // tip only with plausible wrist-to-tip and terminal-bone geometry.
            let relative = points[tip] - origin
            let length = simd_length(relative)
            let terminal = simd_distance(points[tip], points[tip - 1])
            if (0.022...0.26).contains(length),
               tracked[tip] || (0.006...0.055).contains(terminal) {
                localTips[finger] = basis.transpose * relative
            }
        }

        guard localTips.allSatisfy({ $0 != nil }) else { return false }
        guard let thumb = localTips[0] else { return false }
        let thumbIndex = Self.tipIndices[0]
        for (finger, index) in Self.tipIndices.enumerated() {
            guard var point = localTips[finger] else { return false }
            if finger != 0 {
                if tracked[index], tracked[thumbIndex],
                   (0.022...0.26).contains(simd_distance(points[index], origin)),
                   (0.022...0.26).contains(simd_distance(points[thumbIndex], origin)) {
                    observedThumbGaps[finger] = basis.transpose * (points[index] - points[thumbIndex])
                }
                if let gap = observedThumbGaps[finger] {
                    point = thumb + Self.contactGap(observed: gap, modeled: point - thumb)
                }
            }
            let world = origin + basis * point
            worlds[index][3] = SIMD4(world, worlds[index][3].w)
        }
        return true
    }

    /// DexPilot enters pinch at 30 mm and exits at 50 mm. Preserve both the
    /// measured gap and its direction through this entire band; farther away
    /// transition back to that finger's model without synthesizing a new pinch.
    private static func contactGap(observed: SIMD3<Float>, modeled: SIMD3<Float>) -> SIMD3<Float> {
        let distance = simd_length(observed)
        let release: Float = 0.05
        guard distance > release else { return observed }
        let modelDistance = simd_length(modeled)
        let observedDirection = observed / distance
        let modelDirection = modelDistance > 1e-6 ? modeled / modelDistance : observedDirection
        let targetDistance = max(modelDistance, min(distance, release + 0.002))
        let t = min(1, (distance - release) / 0.02)
        guard t < 1 else { return modelDirection * targetDistance }
        let weight = t * t * (3 - 2 * t)
        // Blend directions on the sphere so opposite vectors cannot cancel
        // each other and cross a false pinch threshold during the transition.
        let alignment = simd_quatf(from: observedDirection, to: modelDirection)
        let orientation = simd_slerp(simd_quatf(real: 1, imag: .zero), alignment, weight)
        return orientation.act(observedDirection) * (distance + weight * (targetDistance - distance))
    }

    private func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x, v.y, v.z) }

    private static func direction(_ start: SIMD3<Float>, _ end: SIMD3<Float>) -> SIMD3<Float>? {
        let delta = end - start
        let length = simd_length(delta)
        guard (0.002...0.14).contains(length) else { return nil }
        return delta / length
    }

    private static func angle(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        atan2(simd_length(simd_cross(a, b)), simd_dot(a, b))
    }

    private static let xAxis = SIMD3<Float>(1, 0, 0)
    private static let yAxis = SIMD3<Float>(0, 1, 0)
    private static let zAxis = SIMD3<Float>(0, 0, 1)
    private static let distalRatio: Float = 1.155

    private static func rotation(_ rpy: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: rpy.z, axis: zAxis) * simd_quatf(angle: rpy.y, axis: yAxis)
            * simd_quatf(angle: rpy.x, axis: xAxis)
    }

    // Dimensions, origin rotations, joint limits and mimic ratios in brainco_left.urdf
    // and brainco_right.urdf. The four non-thumb chains all bend around local +Y.
    private struct Finger {
        let origin: SIMD3<Float>
        let rotation: simd_quatf
        let proximalLength: Float
        let distalPitch: Float
        let tip: SIMD3<Float>

        init(_ origin: SIMD3<Float>, _ rpy: SIMD3<Float>, _ length: Float, _ pitch: Float, _ tip: SIMD3<Float>) {
            self.origin = origin
            self.rotation = BrainCoFingerMapping.rotation(rpy)
            self.proximalLength = length
            self.distalPitch = pitch
            self.tip = tip
        }

        func position(at flex: Float) -> SIMD3<Float> {
            let proximal = max(0, min(1.4661, flex))
            let distal = min(1.693, proximal * BrainCoFingerMapping.distalRatio)
            let bend = simd_quatf(angle: proximal, axis: BrainCoFingerMapping.yAxis)
            let end = simd_quatf(angle: distalPitch + distal, axis: BrainCoFingerMapping.yAxis).act(tip)
            return origin + rotation.act(bend.act(SIMD3(0, 0, proximalLength) + end))
        }
    }

    private static let left = [
        Finger([-0.0021349, -0.029578, 0.080876], [0.11819, 0.14743, 0.17422], 0.032, 0, [0.0125, 0, 0.031]),
        Finger([-0.0045935, -0.010061, 0.084993], [0.039468, 0.1483, 0.057975], 0.037, 0.12654, [0.01, 0, 0.038]),
        Finger([-0.0046876782, 0.0100262714, 0.0839819549], [-0.0394618479, 0.1472091771, -0.0579317909], 0.035, 0.12654, [0.01, 0, 0.037]),
        Finger([-0.0023733, 0.029356, 0.078694], [-0.11815, 0.14491, -0.17392], 0.029, 0, [0.0125, 0, 0.03])
    ]
    private static let right = [
        Finger([-0.0021181, 0.029568, 0.080876], [-0.11819, 0.14743, -0.17422], 0.032, 0, [0.0125, 0, 0.031]),
        Finger([-0.0045767, 0.010051, 0.084993], [-0.039468, 0.1483, -0.057975], 0.037, 0, [0.0145, 0, 0.0365]),
        Finger([-0.0046709, -0.010037, 0.083982], [0.039462, 0.14721, 0.057932], 0.035, 0, [0.0145, 0, 0.036]),
        Finger([-0.0023566, -0.029366, 0.078694], [0.11815, 0.14491, 0.17392], 0.029, 0, [0.0125, 0, 0.03])
    ]
    private static let baseRotation = rotation([1.57, 3.14, 0])
    private static let leftThumbBase = rotation([0, 0, 0.16787])
    private static let rightThumbBase = rotation([3.1416, 0, 2.9637])
    private static let leftThumbProximal = rotation([0.17488, -0.23736, 2.9737])
    private static let rightThumbProximal = rotation([-2.9667, -0.23736, 2.9737])

    /// Forward kinematics in the robot base_link frame, then back through
    /// tv_wrapper's T_TO_UNITREE_HAND * T_ROBOT_OPENXR, (x,y,z) -> (y,z,x).
    static func localTip(finger: Int, flex: Float, opposition: Float, isLeft: Bool) -> SIMD3<Float> {
        let point: SIMD3<Float>
        if finger == 0 {
            let flexion = max(0, min(1.0472, flex))
            let bend = simd_quatf(angle: flexion, axis: xAxis)
            let swing = simd_quatf(angle: max(0, min(1.5184, opposition)), axis: zAxis)
            let metacarpal = isLeft ? leftThumbBase : rightThumbBase
            let proximal = isLeft ? leftThumbProximal : rightThumbProximal
            let origin: SIMD3<Float> = isLeft ? [0.0045, -0.019, 0.027825] : [0.005619, 0.019867, 0.027825]
            let offset = SIMD3<Float>(0, isLeft ? -0.014227 : 0.014227, 0)
            let thumb = bend.act(SIMD3(0, 0.052, 0) + bend.act(SIMD3(0, 0.0265, 0)))
            point = origin + metacarpal.act(swing.act(offset + proximal.act(thumb)))
        } else {
            point = (isLeft ? left : right)[finger - 1].position(at: flex)
        }
        let robot = baseRotation.act(point)
        return SIMD3(robot.z, robot.x, robot.y)
    }
}
