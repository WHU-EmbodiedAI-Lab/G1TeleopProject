import RealityKit
import UIKit

/// 跟随模式只让角落和下方拖条响应手势。默认的系统窗口没有这些实体。
struct WindowTarget: Component {
    let item: SpatialItem
    var corner: WindowCorner?
}

@MainActor
final class CameraFrame {
    let node = Entity()
    let bar: ModelEntity
    let limits = WindowGeometry.cameraScale
    let size: SIMD2<Float>
    private var corners: [(WindowCorner, ModelEntity)] = []

    init(item: SpatialItem) {
        size = WindowGeometry.cameraSize
        bar = Self.makeBar(width: 0.155, item: item)
        node.addChild(bar)

        var accent = UnlitMaterial(color: .white)
        accent.blending = .transparent(opacity: .init(floatLiteral: 0.12))
        var highlight = HoverEffectComponent.HighlightHoverEffectStyle.default
        highlight.opacityFunction = .full
        for corner in WindowCorner.allCases {
            let sign = corner.signs
            let grip = ModelEntity(mesh: .generateBox(size: [0.030, 0.005, 0.004], cornerRadius: 0.002),
                                   materials: [accent])
            let vertical = ModelEntity(mesh: .generateBox(size: [0.005, 0.030, 0.004], cornerRadius: 0.002),
                                       materials: [accent])
            vertical.position = [sign.x * 0.0125, -sign.y * 0.0125, 0]
            grip.addChild(vertical)
            grip.components.set(InputTargetComponent())
            grip.components.set(HoverEffectComponent(.highlight(highlight)))
            let hit = ShapeResource.generateBox(size: [0.082, 0.082, 0.012])
                .offsetBy(translation: [sign.x * 0.007, -sign.y * 0.012, 0])
            grip.components.set(CollisionComponent(shapes: [hit]))
            grip.components.set(WindowTarget(item: item, corner: corner))
            node.addChild(grip)
            corners.append((corner, grip))
        }
        magnify(1)
    }

    static func makeBar(width: Float, item: SpatialItem) -> ModelEntity {
        let bar = ModelEntity(mesh: .generateBox(size: [width, 0.009, 0.009], cornerRadius: 0.0045),
                              materials: [UnlitMaterial(color: .white)])
        bar.components.set(InputTargetComponent())
        bar.components.set(HoverEffectComponent())
        bar.components.set(CollisionComponent(shapes: [
            .generateBox(size: [width + 0.05, 0.068, 0.026])
        ]))
        bar.components.set(WindowTarget(item: item))
        return bar
    }

    /// 缩放网格时抵消拖柄的缩放，避免小窗缩小后捏不到角落。
    func magnify(_ value: Float) {
        let s = min(max(value, limits.lowerBound), limits.upperBound)
        node.scale = .init(repeating: s)
        bar.scale = .init(repeating: 1 / s)
        bar.position = [0, -size.y / 2 - 0.038 / s, 0.009 / s]
        for (corner, grip) in corners {
            grip.scale = .init(repeating: 1 / s)
            let offset = size / 2 - SIMD2<Float>(0.003, -0.009) / s
            grip.position = SIMD3(offset * corner.signs, 0.014 / s)
        }
    }
}
