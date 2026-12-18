import simd

/// OpenXR wrist axes in tracking space. Each hand keeps its own local correction
/// so a temporarily occluded knuckle can fall back to the current ARKit wrist.
struct PalmWristFrame {
    private var wristFromPalm: simd_float3x3?
    private(set) var usedKnuckles = false

    mutating func orientation(
        wrist: simd_float3x3,
        position: SIMD3<Float>,
        indexKnuckle: SIMD3<Float>?,
        middleKnuckle: SIMD3<Float>?,
        ringKnuckle: SIMD3<Float>? = nil,
        littleKnuckle: SIMD3<Float>?,
        isLeft: Bool
    ) -> simd_float3x3? {
        let gram = wrist.transpose * wrist
        guard simd_determinant(wrist) > 0.95,
              simd_length(gram[0] - SIMD3(1, 0, 0)) < 0.05,
              simd_length(gram[1] - SIMD3(0, 1, 0)) < 0.05,
              simd_length(gram[2] - SIMD3(0, 0, 1)) < 0.05 else { return nil }

        if let indexKnuckle, let middleKnuckle, let littleKnuckle,
           let palm = Self.basis(
               towardFingers: middleKnuckle - position,
               towardIndex: indexKnuckle - littleKnuckle,
               isLeft: isLeft
           ) {
            wristFromPalm = wrist.transpose * palm
            usedKnuckles = true
            return palm
        }

        if let wristFromPalm {
            usedKnuckles = false
            return wrist * wristFromPalm
        }

        // Bootstrap with the outermost visible knuckles when one digit is
        // hidden on entry. Interpolate the middle MCP only between observations.
        let knuckles = [indexKnuckle, middleKnuckle, ringKnuckle, littleKnuckle]
        guard let radial = knuckles.firstIndex(where: { $0 != nil }),
              let ulnar = knuckles.lastIndex(where: { $0 != nil }),
              radial < ulnar, radial <= 1, ulnar >= 1,
              let a = knuckles[radial], let b = knuckles[ulnar] else { return nil }
        let center = middleKnuckle ?? (a + (b - a) * (Float(1 - radial) / Float(ulnar - radial)))
        guard let palm = Self.basis(
            towardFingers: center - position, towardIndex: a - b, isLeft: isLeft
        ) else { return nil }
        wristFromPalm = wrist.transpose * palm
        usedKnuckles = true
        return palm
    }

    private static func basis(
        towardFingers: SIMD3<Float>, towardIndex: SIMD3<Float>, isLeft: Bool
    ) -> simd_float3x3? {
        let length = simd_length(towardFingers)
        let width = simd_length(towardIndex)
        guard (0.02...0.18).contains(length), (0.015...0.13).contains(width) else { return nil }
        let forward = towardFingers / length
        let normal = simd_cross(forward, towardIndex / width)
        let normalLength = simd_length(normal)
        guard normalLength > 0.5 else { return nil }

        // +Y is dorsal for both hands. The index-to-little direction mirrors
        // between hands. +Z points back towards the wrist, away from the fingers.
        let y = (isLeft ? -normal : normal) / normalLength
        let z = -forward
        return simd_float3x3(columns: (simd_cross(y, z), y, z))
    }
}
