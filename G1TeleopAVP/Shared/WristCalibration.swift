import simd

/// One calibration per hand and tracking session. Only the wrist basis changes.
/// All translations, including the fingertips used by DexPilot, stay in world space.
struct WristCalibration {
    private typealias V = SIMD3<Float>
    private var candidate: simd_float3x3?
    private var agreement = 0
    private var correction: simd_float3x3?
    private var lastStamp: Double?
    private var lastAccepted: Double?
    var ready: Bool { correction != nil }

    mutating func interrupt() {
        agreement = 0
        candidate = nil
    }

    /// The axial convention is fixed by the provider. Do not follow knuckle
    /// noise or replace the basis mid-stream when fingers bend or disappear.
    mutating func correct(_ worlds: inout [simd_float4x4], tracked: UInt32,
                          isLeft: Bool, timestamp: Double) -> Bool {
        guard timestamp.isFinite, lastStamp.map({ timestamp > $0 }) ?? true else { return false }
        // Rejected frames must not renew a calibration indefinitely.
        if let reference = lastAccepted ?? lastStamp, timestamp - reference > 0.150 { self = Self() }
        lastStamp = timestamp
        guard worlds.count == 25, tracked & 1 != 0,
              let basis = Self.wristBasis(worlds[0]),
              let palm = Self.palmAxes(worlds, isLeft: isLeft),
              Self.validPositions(worlds) else {
            interrupt()
            return false
        }

        let localX = basis.transpose * palm.x
        let localZ = basis.transpose * palm.z
        if correction == nil {
            // Index, middle and little MCP joints are well separated even
            // with a closed fist. Never calibrate on inferred knuckles.
            let required: UInt32 = (1 << 6) | (1 << 11) | (1 << 21)
            guard tracked & required == required,
                  let x = Self.axis(localX), let z = Self.axis(localZ),
                  simd_dot(x, z) == 0 else {
                interrupt()
                return false
            }
            let next = simd_float3x3(columns: (x, simd_cross(z, x), z))
            agreement = candidate == next ? agreement + 1 : 1
            candidate = next
            guard agreement >= 3 else { return false }
            correction = next
        }
        // A contradictory frame cannot change a locked calibration. Even
        // when occluded, use only current, geometrically consistent points.
        guard let correction, simd_dot(localX, correction[0]) > 0.7,
              simd_dot(localZ, correction[2]) > 0.7 else { return false }
        let aligned = basis * correction
        let radial = Self.xyz(worlds[6][3] - worlds[21][3])
        guard (isLeft ? 1 : -1) * simd_dot(aligned[0], radial) > 0.5 * simd_length(radial) else {
            return false
        }
        for i in 0..<3 { worlds[0][i] = SIMD4(aligned[i], 0) }
        lastAccepted = timestamp
        return true
    }

    private static func xyz(_ p: SIMD4<Float>) -> V { V(p.x, p.y, p.z) }

    private static func wristBasis(_ wrist: simd_float4x4) -> simd_float3x3? {
        let basis = simd_float3x3(columns: (xyz(wrist[0]), xyz(wrist[1]), xyz(wrist[2])))
        let gram = basis.transpose * basis
        guard abs(simd_determinant(basis) - 1) < 0.005,
              (0..<3).allSatisfy({ simd_distance(gram[$0], matrix_identity_float3x3[$0]) < 0.005 }) else {
            return nil
        }
        return basis
    }

    private static func palmAxes(_ worlds: [simd_float4x4], isLeft: Bool) -> (x: V, z: V)? {
        let back = xyz(worlds[0][3] - worlds[11][3])
        let span = xyz(worlds[6][3] - worlds[21][3])
        guard (0.03...0.18).contains(simd_length(back)), (0.02...0.13).contains(simd_length(span)) else {
            return nil
        }
        // OpenXR -Z points down the fingers. +X points toward the index
        // knuckle on the left hand and toward the little finger on the right.
        let z = simd_normalize(back)
        let across = simd_normalize(span)
        let x = across - simd_dot(across, z) * z
        guard simd_length(x) > 0.7 else { return nil }
        return ((isLeft ? 1 : -1) * simd_normalize(x), z)
    }

    private static func axis(_ v: V) -> V? {
        // A unique signed axis within ~20 degrees, never a reflection.
        for i in 0..<3 where abs(v[i]) > 0.94 {
            var result = V.zero
            result[i] = v[i] > 0 ? 1 : -1
            return result
        }
        return nil
    }

    private static func validPositions(_ worlds: [simd_float4x4]) -> Bool {
        for m in worlds {
            guard abs(m[3].w - 1) < 0.001, (0..<4).allSatisfy({ c in
                (0..<4).allSatisfy { m[c][$0].isFinite }
            }) else { return false }
        }
        var distinct = false
        for tip in [4, 9, 14, 19, 24] {
            let offset = xyz(worlds[tip][3] - worlds[0][3])
            guard (0.015...0.30).contains(simd_length(offset)) else { return false }
            if simd_length(xyz(worlds[tip][3] - worlds[4][3])) >= 0.001 { distinct = true }
        }
        return distinct
    }
}
