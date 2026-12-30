// Build with Shared/WristCalibration.swift, MsgPack.swift and VuerProtocol.swift.
import Foundation
import simd

private typealias V = SIMD3<Float>
private typealias Pose = simd_float4x4
private let identity = matrix_identity_float4x4
private let all: UInt32 = (1 << 25) - 1
private let native = simd_float3x3(columns: (V(0, 0, -1), V(0, -1, 0), V(-1, 0, 0)))

private func hand(left: Bool, closed: Bool = false) -> [Pose] {
    let side: Float = left ? 1 : -1
    var wrist = identity
    wrist[3] = [-side * 0.22, 1.25, -0.35, 1]
    var joints = Array(repeating: wrist, count: 25)
    for i in 0..<3 { joints[0][i] = SIMD4(native[i], 0) }
    for j in 1...4 {
        joints[j][3] += SIMD4(side * 0.016, -0.005, -0.018, 0) * Float(j)
    }
    for finger in 0..<4 {
        let mcp = 6 + finger * 5
        let x = side * Float(1 - finger) * 0.019
        joints[mcp - 1][3] += SIMD4(x, 0, -0.025, 0)
        joints[mcp][3] += SIMD4(x, 0, -0.085, 0)
        for j in 1...3 {
            let segment = closed ? [V(0, -0.038, -0.005), V(0, -0.05, 0.02), V(0, -0.04, 0.04)][j - 1]
                                 : V(0, 0, -0.03 * Float(j))
            joints[mcp + j][3] = joints[mcp][3] + SIMD4(segment, 0)
        }
    }
    return joints
}

private func flatten(_ joints: [Pose]) -> [Float] {
    joints.flatMap { matrix in (0..<4).flatMap { c in (0..<4).map { r in matrix[c][r] } } }
}

private func calibrate(_ input: [Pose], left: Bool) -> [Pose] {
    var state = WristCalibration()
    var joints = input
    for i in 1...3 {
        let ok = state.correct(&joints, tracked: all, isLeft: left, timestamp: 0.01 * Double(i))
        precondition(ok == (i == 3) && state.ready == ok)
        if !ok { precondition(joints == input) }
    }
    precondition(joints.dropFirst() == input.dropFirst() && joints[0][3] == input[0][3])
    return joints
}

private func checkTracking(left: Bool) {
    let input = hand(left: left)
    let turned = Pose(simd_quatf(angle: 1.1, axis: simd_normalize(V(1, -2, 3))))
    var state = WristCalibration()
    func accept(_ poses: [Pose], _ ms: Int, mask: UInt32 = all) -> Bool {
        var sample = poses
        let ok = state.correct(&sample, tracked: mask, isLeft: left, timestamp: Double(ms) / 1000)
        if !ok { precondition(sample == poses) }
        return ok
    }
    let hiddenMCP = all & ~(1 << 6)
    precondition(!accept(input, 10) && !accept(input, 20) && !accept(input, 30, mask: hiddenMCP))
    precondition(!accept(input, 40) && !accept(input, 40) && !accept(input, 50))
    precondition(accept(input, 60) && state.ready)
    var moving = hand(left: left, closed: true).map { turned * $0 }
    precondition(state.correct(&moving, tracked: hiddenMCP, isLeft: left, timestamp: 0.07))
    for i in 0..<3 { precondition(simd_distance(moving[0][i], turned[i]) < 1e-5) }

    var wrong = input
    for i in 0..<3 { wrong[0][i] = identity[i] }
    precondition(!accept(wrong, 80) && !accept(wrong, 90) && !accept(wrong, 100))
    precondition(accept(input, 110), "A conflicting observation changed the locked basis")
    var degenerate = input
    degenerate[6] = degenerate[21]
    precondition(!accept(degenerate, 120))
    var missingTip = input
    missingTip[9][3] = missingTip[0][3]
    precondition(!accept(missingTip, 130))
    var collapsed = input
    for tip in [9, 14, 19, 24] { collapsed[tip][3] = input[4][3] }
    precondition(!accept(collapsed, 135))
    var reflected = input
    reflected[0][0] *= -1
    precondition(!accept(reflected, 140))
    for ms in stride(from: 150, through: 270, by: 20) { precondition(!accept(input, ms, mask: all & ~1)) }
    precondition(!state.ready)
    precondition(!accept(input, 280) && !accept(input, 290) && accept(input, 300))
    precondition(!accept(input, 500) && !state.ready)
    // A provider that already produces OpenXR wrist axes is not rotated twice.
    let aligned = calibrate(wrong, left: left)
    precondition(aligned == wrong)
    var pinch = input
    pinch[9][3] = pinch[4][3]
    precondition(calibrate(pinch, left: left)[9][3] == input[4][3])
}

private func json(_ value: MPValue) -> Any {
    switch value {
    case let .map(items): return Dictionary(uniqueKeysWithValues: items.map { ($0.0, json($0.1)) })
    case let .array(items): return items.map(json)
    case let .float32(x): return x
    case let .int(x): return x
    case let .double(x): return x
    case let .string(x): return x
    case let .bool(x): return x
    default: fatalError("Unexpected wire type")
    }
}

@main
struct WristCheck {
    static func main() throws {
        checkTracking(left: true)
        checkTracking(left: false)
        var exports: [String: Any] = [:]
        var camera = identity
        camera[3].y = 1.5
        exports["camera"] = json(try MPReader.decode(VuerProtocol.cameraMove(timestampMS: 1, matrix: flatten([camera]))))
        for gesture in ["raw", "corrected", "closed"] {
            let hands = [true, false].map { left -> [Float] in
                let input = hand(left: left, closed: gesture == "closed")
                if gesture == "raw" { return flatten(input) }
                let joints = calibrate(input, left: left)
                for i in 0..<3 { precondition(joints[0][i] == identity[i]) }
                return flatten(joints)
            }
            let data = VuerProtocol.handMove(timestampMS: 2, left: hands[0], right: hands[1],
                                            leftState: HandState(), rightState: HandState())
            exports[gesture] = json(try MPReader.decode(data))
        }
        if CommandLine.arguments.count == 2 {
            try JSONSerialization.data(withJSONObject: exports).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print("Wrist calibration and pose encoding passed")
    }
}
