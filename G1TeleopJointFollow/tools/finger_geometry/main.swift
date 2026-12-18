import Foundation
import simd

// Run verify.py to compare the Swift forward kinematics with both robot URDFs.
typealias V = SIMD3<Float>
let tips = BrainCoFingerMapping.tipIndices
let identity = matrix_identity_float4x4
func point(_ m: simd_float4x4) -> V { V(m[3].x, m[3].y, m[3].z) }
func near(_ a: V, _ b: V) -> Bool { simd_distance(a, b) < 0.00001 }

func hand(left: Bool, opposition: Float = 0, thumbFlex: Float = 0, finger: Int = 1, mcp: Float = 0, pip: Float = 0, dip: Float = 0) -> [simd_float4x4] {
    var joints = Array(repeating: identity, count: 25)
    let radial = V(left ? 1 : -1, 0, 0)
    let forward = V(0, 0, -1)
    let thumb = cos(opposition) * radial + sin(opposition) * forward
    var position = 0.03 * radial
    for j in 1...4 {
        joints[j][3] = SIMD4(position, 1)
        let bend = Float(j - 1) * thumbFlex
        position += 0.025 * (cos(bend) * thumb + sin(bend) * V(0, -1, 0))
    }
    for f in 1...4 {
        let k = tips[f] - 3
        let base = (Float(2 - f) * 0.018) * radial
        joints[k - 1][3] = SIMD4(base + 0.028 * forward, 1)
        position = base + 0.075 * forward
        joints[k][3] = SIMD4(position, 1)
        let angles: [Float] = f == finger ? [mcp, mcp + pip, mcp + pip + dip] : [0, 0, 0]
        for (knot, a) in angles.enumerated() {
            position += 0.025 * V(0, -sin(a), -cos(a))
            joints[k + 1 + knot][3] = SIMD4(position, 1)
        }
    }
    return joints
}

func flatten(_ matrices: [simd_float4x4]) -> [Float] {
    matrices.flatMap { matrix in (0..<4).flatMap { c in (0..<4).map { r in matrix[c][r] } } }
}

let tracked = Array(repeating: true, count: 25)
var wireHands = [[Float]]()
for isLeft in [true, false] {
    var mapper = BrainCoFingerMapping()
    var straight = hand(left: isLeft)
    precondition(mapper.update(worlds: &straight, tracked: tracked, isLeft: isLeft))
    for (finger, idx) in tips.enumerated() {
        precondition(near(point(straight[idx]), BrainCoFingerMapping.localTip(finger: finger, flex: 0, opposition: 0, isLeft: isLeft)))
    }
    for finger in 1...4 {
        var independent = hand(left: isLeft, finger: finger, mcp: 0.4, pip: 0.7, dip: 0.25)
        precondition(mapper.update(worlds: &independent, tracked: tracked, isLeft: isLeft))
        for (f, tip) in tips.enumerated() {
            let flex: Float = f == finger ? (0.4 + 0.7 + 0.25) / 2.155 : 0
            precondition(near(point(independent[tip]), BrainCoFingerMapping.localTip(finger: f, flex: flex, opposition: 0, isLeft: isLeft)))
        }
    }
    var bentThumb = hand(left: isLeft, thumbFlex: 0.6)
    precondition(mapper.update(worlds: &bentThumb, tracked: tracked, isLeft: isLeft))
    precondition(near(point(bentThumb[4]), BrainCoFingerMapping.localTip(finger: 0, flex: 0.6, opposition: 0, isLeft: isLeft)))
    var opposed = hand(left: isLeft, opposition: 1.5)
    precondition(mapper.update(worlds: &opposed, tracked: tracked, isLeft: isLeft))
    precondition(simd_distance(point(straight[4]), point(opposed[4])) > 0.015)
    var bent = hand(left: isLeft, pip: 1.0, dip: 0.5)
    let source = bent
    precondition(mapper.update(worlds: &bent, tracked: tracked, isLeft: isLeft))
    precondition(near(point(bent[9]), BrainCoFingerMapping.localTip(finger: 1, flex: 1.5 / 2.155, opposition: 0, isLeft: isLeft)))
    precondition(simd_distance(point(straight[9]), point(bent[9])) > 0.02)
    for i in 0..<25 where !tips.contains(i) { precondition(bent[i] == source[i]) }
    for i in tips {
        for c in 0..<3 { precondition(bent[i][c] == source[i][c]) }
    }
    for idx in tips.dropFirst(2) { precondition(near(point(bent[idx]), point(straight[idx]))) }

    var transform = simd_float4x4(simd_quatf(angle: 0.94, axis: simd_normalize(V(1, 2, -1))))
    transform[3] = [0.35, 1.26, -0.6, 1]
    var transformed = source.map { transform * $0 }
    precondition(mapper.update(worlds: &transformed, tracked: tracked, isLeft: isLeft))
    for idx in tips { precondition(near(point(transformed[idx]), point(transform * bent[idx]))) }

    var hidden = tracked
    for j in 6...9 { hidden[j] = false }
    var hiddenIndex = hand(left: isLeft).map { transform * $0 }
    hiddenIndex[7][3] = [1, 2, 3, 1]
    precondition(mapper.update(worlds: &hiddenIndex, tracked: hidden, isLeft: isLeft))
    precondition(near(point(hiddenIndex[9]), point(transform * bent[9])))

    // The terminal tip disappears while the PIP remains visible. Change the
    // PIP with a fresh test frame and retain only the previous DIP angle.
    var noTip = tracked
    noTip[9] = false
    var partialIndex = hand(left: isLeft, pip: 0.3)
    precondition(mapper.update(worlds: &partialIndex, tracked: noTip, isLeft: isLeft))
    precondition(near(point(partialIndex[9]), BrainCoFingerMapping.localTip(finger: 1, flex: 0.8 / 2.155, opposition: 0, isLeft: isLeft)))

    // First frame can emit credible SDK tip translations, even with an untracked
    // bend or inferred tip, while the other four fingers use the robot mapping.
    var newlyTracked = BrainCoFingerMapping()
    var fresh = source
    precondition(newlyTracked.update(worlds: &fresh, tracked: hidden, isLeft: isLeft))
    precondition(near(point(fresh[9]), point(source[9])))
    precondition(near(point(fresh[14]), point(bent[14])))
    fresh = source
    precondition(newlyTracked.update(worlds: &fresh, tracked: tracked, isLeft: isLeft))
    precondition(near(point(fresh[9]), point(bent[9])))

    // With neither prior measurements nor a credible initial inferred tip, a
    // wrist-coincident placeholder must not seed the cache or enter the wire.
    var missing = BrainCoFingerMapping()
    var invalid = source
    invalid[9][3] = invalid[0][3]
    let unchanged = invalid
    precondition(!missing.update(worlds: &invalid, tracked: hidden, isLeft: isLeft))
    precondition(invalid == unchanged)
    var indexOnly = Array(repeating: false, count: 25)
    for j in [0, 6, 7, 8, 9] { indexOnly[j] = true }
    fresh = source
    precondition(missing.update(worlds: &fresh, tracked: indexOnly, isLeft: isLeft))
    precondition(near(point(fresh[9]), point(bent[9])))
    wireHands.append(flatten(transformed))
}

// Preserve each of multiple simultaneous thumb contacts and the 30/50 mm
// DexPilot latch through a continuous close/open sweep and rigid hand motion.
for isLeft in [true, false] {
    var mapper = BrainCoFingerMapping()
    var previousDistance: Float?
    var previousTargets = [V]()
    for distance: Float in [0.10, 0.070001, 0.069999, 0.055, 0.050001, 0.049999, 0.030001,
                            0.029999, 0.010, 0.004, 0.030001, 0.049999, 0.050001, 0.08] {
        var sample = hand(left: isLeft)
        let thumb = point(sample[4])
        let direction = simd_normalize(V(0.3, -0.6, -0.5))
        sample[9][3] = SIMD4(thumb + direction * distance, 1)
        sample[14][3] = SIMD4(thumb - direction * (distance * 0.8), 1)
        let observed = sample
        precondition(mapper.update(worlds: &sample, tracked: tracked, isLeft: isLeft))
        for i in tips.dropFirst() {
            let raw = point(observed[i]) - point(observed[4])
            let encoded = point(sample[i]) - point(sample[4])
            if simd_length(raw) <= 0.05 { precondition(near(raw, encoded)) }
            if simd_length(raw) > 0.05 { precondition(simd_length(encoded) > 0.05) }
            precondition((simd_length(raw) < 0.03) == (simd_length(encoded) < 0.03))
        }
        let targets = [point(sample[9]), point(sample[14])]
        if let last = previousDistance, abs(distance - last) < 0.000003 {
            for i in targets.indices { precondition(simd_distance(targets[i], previousTargets[i]) < 0.0001) }
        }
        previousDistance = distance
        previousTargets = targets
        var rotated = simd_float4x4(simd_quatf(angle: 0.73, axis: simd_normalize(V(1, 2, 3))))
        rotated[3] = [0.71, 1.1, -0.45, 1]
        var moved = observed.map { rotated * $0 }
        precondition(mapper.update(worlds: &moved, tracked: tracked, isLeft: isLeft))
        for i in tips { precondition(near(point(moved[i]), point(rotated * sample[i]))) }
    }
}

struct CapturedPose: Decodable { let positions: [[Float]] }
let captureFile = URL(fileURLWithPath: CommandLine.arguments[1])
let capture = try JSONDecoder().decode(CapturedPose.self, from: Data(contentsOf: captureFile))
var captured = capture.positions.map { values -> simd_float4x4 in
    var joint = identity
    joint[3] = SIMD4(values[0], values[1], values[2], 1)
    return joint
}
var palm = PalmWristFrame()
let capturedBasis = palm.orientation(wrist: matrix_identity_float3x3, position: point(captured[0]),
                                     indexKnuckle: point(captured[6]), middleKnuckle: point(captured[11]),
                                     littleKnuckle: point(captured[21]), isLeft: true)!
for c in 0..<3 { captured[0][c] = SIMD4(capturedBasis[c], 0) }
let measuredOK = point(captured[9]) - point(captured[4])
precondition((0.003...0.007).contains(simd_length(measuredOK)))
var capturedMapper = BrainCoFingerMapping()
precondition(capturedMapper.update(worlds: &captured, tracked: tracked, isLeft: true))
precondition(near(point(captured[9]) - point(captured[4]), measuredOK))

for sendRotations in [true, false] {
    let packet = VuerProtocol.handMove(timestampMS: 1000, left: wireHands[0], right: wireHands[1],
                                       leftState: HandState(), rightState: HandState(), sendRotations: sendRotations)
    let value = try MPReader.decode(packet)["value"]!
    for (index, side) in ["left", "right"].enumerated() {
        let array = value[side]!.arrayValue!
        precondition(array.count == 400)
        for j in 0..<16 { precondition(Float(array[j].doubleValue!) == wireHands[index][j]) }
        for tip in tips {
            for offset in 12...14 {
                let k = tip * 16 + offset
                precondition(Float(array[k].doubleValue!) == wireHands[index][k])
            }
        }
    }
}

for side in ["left", "right"] {
    for f in 0..<5 {
        for (q, opp): (Float, Float) in [(-0.4, -0.3), (0, 0), (0.42, 0.85), (1.0472, 1.5184), (3.0, 2.0)] {
            let v = BrainCoFingerMapping.localTip(finger: f, flex: q, opposition: opp, isLeft: side == "left")
            print(side, f, q, opp, v.x, v.y, v.z)
        }
    }
}
