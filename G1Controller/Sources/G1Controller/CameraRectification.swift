import CoreGraphics
import Foundation

/// A per-stream inverse fisheye map in the PC2 preview's pixel coordinates.
/// Precomputation and rendering run on the reader task, never the dashboard.
struct CameraRectification: Sendable {
    let width, height: Int
    private struct Tap: Sendable {
        let index: Int32
        let dx, dy: UInt16
    }
    private let map: [Tap]
    private static let bitmap = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    // PC2 uses a half-size IDCT then retains sample floor(i * half / size).
    // Invert that sampling grid, including its nonuniform one- or two-pixel gaps.
    private static func previewPosition(_ source: Double, half: Int, size: Int) -> Double {
        let r = (source - 0.5) * 0.5
        let last = Double((size - 1) * half / size)
        if r <= 0 { return 0 }
        if r >= last { return Double(size - 1) }
        let i = ((Int(r) + 1) * size - 1) / half
        let lo = i * half / size
        let hi = (i + 1) * half / size
        return Double(i) + (r - Double(lo)) / Double(hi - lo)
    }

    init(_ optics: CameraOptics, width: Int = 848, height: Int = 480) throws {
        let preview = width == 848 && height == 480
        guard preview || (width == 1920 && height == 1080) else { throw CameraFailure.invalid }
        self.width = width
        self.height = height
        let k = optics.K, d = optics.D, p = optics.P
        for matrix in [k, p] {
            guard matrix.count == 3, matrix.allSatisfy({ $0.count == 3 }),
                  matrix[0][0] > 0, matrix[1][1] > 0 else { throw CameraFailure.calibration }
        }
        guard d.count == 4 else { throw CameraFailure.calibration }
        var table = [Tap]()
        table.reserveCapacity(width * height)
        for row in 0..<height {
            if row.isMultiple(of: 16) { try Task.checkCancellation() }
            let y = ((Double(row) + 0.5) * 1080 / Double(height) - 0.5 - p[1][2]) / p[1][1]
            for column in 0..<width {
                let x = ((Double(column) + 0.5) * 1920 / Double(width) - 0.5 - p[0][2]) / p[0][0]
                let radius = (x * x + y * y).squareRoot()
                let theta = atan(radius), z = theta * theta
                let scale = radius == 0 ? 1 : theta / radius *
                    (1 + z * (d[0] + z * (d[1] + z * (d[2] + z * d[3]))))
                let rawX = k[0][0] * x * scale + k[0][2]
                let rawY = k[1][1] * y * scale + k[1][2]
                guard (0...1919).contains(rawX), (0...1079).contains(rawY) else {
                    throw CameraFailure.calibration
                }
                let u = preview ? Self.previewPosition(rawX, half: 960, size: width) : rawX
                let v = preview ? Self.previewPosition(rawY, half: 540, size: height) : rawY
                let ix = min(Int(u), width - 2), iy = min(Int(v), height - 2)
                table.append(Tap(index: Int32(iy * width + ix),
                                 dx: UInt16(((u - Double(ix)) * 256).rounded()),
                                 dy: UInt16(((v - Double(iy)) * 256).rounded())))
            }
        }
        map = table
    }

    func samplePosition(x: Int, y: Int) -> (Double, Double) {
        let tap = map[y * width + x]
        return (Double(Int(tap.index) % width) + Double(tap.dx) / 256,
                Double(Int(tap.index) / width) + Double(tap.dy) / 256)
    }

    func render(_ image: CGImage) throws -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        func buffer() -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: 4 * width, space: space, bitmapInfo: Self.bitmap)
        }
        guard image.width == width, image.height == height,
              let source = buffer(), let target = buffer(),
              let input = source.data?.assumingMemoryBound(to: SIMD4<UInt8>.self),
              let output = target.data?.assumingMemoryBound(to: SIMD4<UInt8>.self) else {
            throw CameraFailure.invalid
        }
        source.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        withExtendedLifetime(source) {
            for i in map.indices {
                let tap = map[i], index = Int(tap.index)
                let dx = UInt32(tap.dx), dy = UInt32(tap.dy)
                let top = SIMD4<UInt32>(truncatingIfNeeded: input[index]) &* (256 &- dx) &+ SIMD4<UInt32>(truncatingIfNeeded: input[index + 1]) &* dx
                let bottom = SIMD4<UInt32>(truncatingIfNeeded: input[index + width]) &* (256 &- dx) &+
                             SIMD4<UInt32>(truncatingIfNeeded: input[index + width + 1]) &* dx
                let sum = top &* (256 &- dy) &+ bottom &* dy &+ 32768
                output[i] = SIMD4<UInt8>(truncatingIfNeeded: sum &>> 16)
            }
        }
        guard let corrected = target.makeImage() else { throw CameraFailure.invalid }
        return corrected
    }
}
