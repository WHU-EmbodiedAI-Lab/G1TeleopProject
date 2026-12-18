import SwiftUI
import RealityKit
import simd

/// 在全沉浸模式，系统窗口会遮住空间实体。共用一份关节快照，在窗口内部补画被遮住的部分。
@MainActor @Observable
final class WindowHands {
    struct Frame {
        let eye: SIMD3<Float>
        let left: MotionSource.KeypointFrame?
        let right: MotionSource.KeypointFrame?
    }

    var frame: Frame?
    @ObservationIgnored var immersiveFromWorld = matrix_identity_float4x4

    func configure(_ content: RealityViewContent) {
        func point(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let q = content.convert(point: p, from: .scene, to: .immersiveSpace)
            return SIMD3(Float(q.x), Float(q.y), Float(q.z))
        }
        let origin = point(.zero)
        immersiveFromWorld = simd_float4x4(columns: (
            SIMD4(point([1, 0, 0]) - origin, 0), SIMD4(point([0, 1, 0]) - origin, 0),
            SIMD4(point([0, 0, 1]) - origin, 0), SIMD4(origin, 1)
        ))
        #if targetEnvironment(simulator)
        // 模拟器没有 ARKit 位姿，示例关节相对默认的模拟观察点给出。
        immersiveFromWorld.columns.3 += immersiveFromWorld.columns.1 * 1.60
        #endif
    }
}

struct WindowHandOverlay: View {
    let hands: WindowHands
    @State private var localFromImmersive: simd_float4x4?

    var body: some View {
        let frame = hands.frame
        let transform = localFromImmersive.map { $0 * hands.immersiveFromWorld }
        let edges = HandKeypoints.edges
        Canvas { context, size in
            guard let frame, let transform else { return }
            let eye = transform * SIMD4(frame.eye, 1)
            guard eye.z > 0.001 else { return }
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -20, dy: -20)
            let scale = simd_length(transform.columns.0)
            func draw(_ hand: MotionSource.KeypointFrame?, _ color: Color) {
                guard let hand else { return }
                let points: [(CGPoint, CGFloat)?] = hand.positions.enumerated().map { index, position in
                    guard hand.visibleMask & (1 << index) != 0,
                          let p = WindowGeometry.project(position, eye: eye, matrix: transform) else { return nil }
                    let radius = CGFloat(min(28, 0.0045 * scale * p.z))
                    return (CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)), radius)
                }
                var bones = Path()
                var dots = Path()
                var lineWidth: CGFloat = 3
                for (a, b) in edges {
                    guard let (start, r) = points[a], let (end, _) = points[b],
                          bounds.contains(start) || bounds.contains(end) else { continue }
                    bones.move(to: start)
                    bones.addLine(to: end)
                    lineWidth = r * 0.6
                }
                for (i, point) in points.enumerated() {
                    guard let (p, radius) = point, bounds.contains(p) else { continue }
                    let r = radius * (i == 0 || i % 5 == 4 ? 1.35 : 1)
                    dots.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                }
                context.stroke(bones, with: .color(color.opacity(0.88)), lineWidth: lineWidth)
                context.fill(dots, with: .color(color))
            }
            draw(frame.left, Color(red: 0.12, green: 0.91, blue: 1))
            draw(frame.right, Color(red: 1, green: 0.57, blue: 0.13))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onGeometryChange3D(for: AffineTransform3D?.self) { proxy in
            proxy.transform(in: .immersiveSpace)
        } action: { value in
            guard let m = value?.matrix else {
                localFromImmersive = nil
                return
            }
            let matrix = simd_float4x4(columns: (
                SIMD4(SIMD3<Float>(m.columns.0), 0), SIMD4(SIMD3<Float>(m.columns.1), 0),
                SIMD4(SIMD3<Float>(m.columns.2), 0), SIMD4(SIMD3<Float>(m.columns.3), 1)
            ))
            localFromImmersive = abs(matrix.determinant) > 0.000001 ? matrix.inverse : nil
        }
    }
}
