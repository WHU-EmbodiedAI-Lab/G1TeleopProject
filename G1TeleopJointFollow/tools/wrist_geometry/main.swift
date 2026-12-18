// From the project root:
// swiftc Shared/PalmWristFrame.swift tools/wrist_geometry/main.swift -o /tmp/check-wrist && /tmp/check-wrist
import simd

func check(_ value: simd_float3x3?, equals expected: simd_float3x3, _ message: String) {
    guard let value else { fatalError("No wrist frame: \(message)") }
    for axis in 0..<3 {
        precondition(simd_length(value[axis] - expected[axis]) < 1e-4, message)
    }
    precondition(abs(simd_determinant(value) - 1) < 1e-4, "Wrist axes must form a rotation")
}

let identity = matrix_identity_float3x3
let turn = simd_float3x3(simd_quatf(angle: 1.2, axis: simd_normalize(SIMD3(1, 2, -3))))
let sensorOffset = simd_float3x3(simd_quatf(angle: 0.44, axis: SIMD3(0, 1, 0)))
for isLeft in [true, false] {
    let wrist = SIMD3<Float>(0.2, 1.2, -0.3)
    let side: Float = isLeft ? 1 : -1
    var frame = PalmWristFrame()
    func sample(_ rotation: simd_float3x3, curl: Bool) -> simd_float3x3? {
        // Match the Vuer hand layout. Flexing changes the tips (9,14,24);
        // MCPs (6,11,21) stay with the palm.
        var points = [SIMD3<Float>](repeating: wrist, count: 25)
        for (mcp, offset) in [(6, side * 0.030), (11, 0), (21, -side * 0.030)] {
            points[mcp] = wrist + rotation * SIMD3(offset, 0, -0.085)
            let tip = curl ? SIMD3<Float>(offset, -0.025, -0.057) : SIMD3<Float>(offset, 0, -0.17)
            points[mcp + 3] = wrist + rotation * tip
        }
        return frame.orientation(wrist: rotation * sensorOffset, position: wrist,
                                 indexKnuckle: points[6], middleKnuckle: points[11],
                                 littleKnuckle: points[21], isLeft: isLeft)
    }

    precondition(frame.orientation(wrist: sensorOffset, position: wrist, indexKnuckle: nil,
                                   middleKnuckle: nil, littleKnuckle: nil, isLeft: isLeft) == nil)
    var entering = PalmWristFrame()
    check(entering.orientation(wrist: sensorOffset, position: wrist,
                               indexKnuckle: wrist + SIMD3(side * 0.03, 0, -0.085),
                               middleKnuckle: nil, ringKnuckle: nil,
                               littleKnuckle: wrist + SIMD3(-side * 0.06, 0, -0.085),
                               isLeft: isLeft), equals: identity, "Missing middle knuckle on entry")
    check(sample(identity, curl: false), equals: identity, "Open palm, dorsal +Y, back +Z")
    check(sample(turn, curl: false), equals: turn, "Wrist turn")
    check(sample(turn, curl: true), equals: turn, "Wrist independent of curled fingers")
    let concealed = frame.orientation(wrist: sensorOffset, position: wrist, indexKnuckle: nil,
                                      middleKnuckle: nil, littleKnuckle: nil, isLeft: isLeft)
    check(concealed, equals: identity, "Occlusion still follows the current wrist")
    precondition(!frame.usedKnuckles)
    precondition(frame.orientation(wrist: simd_float3x3(), position: wrist, indexKnuckle: nil,
                                   middleKnuckle: nil, littleKnuckle: nil, isLeft: isLeft) == nil)
}
print("Passed left/right palm axes, wrist rotation, finger flexion, occlusion and invalid wrist checks.")
