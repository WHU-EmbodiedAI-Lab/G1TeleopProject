import RealityKit
import SwiftUI
import simd

/// 只有主动选择「随头」的窗口才进入这里；普通窗口完全由 visionOS 管理。
@MainActor
final class VideoScreen {
    let root = Entity()
    let hands = HandKeypoints()
    private let recoveryAnchor = AnchorEntity(.head)
    private let viewer = Entity()
    private var initialAnchor: AnchorEntity?
    private var lastViewer: simd_float4x4?
    private var updates: EventSubscription?
    private let panel = Entity()
    private weak var panelView: ViewAttachmentEntity?
    private var panelBounds = SIMD2<Float>.zero
    private let panelBar = CameraFrame.makeBar(width: 0.14, item: .panel)
    private var frames: [SpatialItem: CameraFrame] = [:]
    private weak var model: TeleopModel?
    private var drag: Drag?

    private struct Drag {
        let target: Entity
        let item: SpatialItem
        let corner: WindowCorner?
        var gesture: WindowDrag
    }

    init() {
        WindowTarget.registerComponent()
        root.addChild(recoveryAnchor)
        panel.addChild(panelBar)
        viewer.addChild(panel)
        for item in SpatialItem.videoWindows {
            let frame = CameraFrame(item: item)
            frames[item] = frame
            viewer.addChild(frame.node)
        }
    }

    func track(in content: RealityViewContent, from motion: MotionSource) {
        updates?.cancel()
        updates = content.subscribe(to: SceneEvents.Update.self) { [weak self, weak motion] _ in
            guard let self else { return }
            self.updatePanelSize()
            if let pose = motion?.currentViewerTransform() { self.updateViewer(pose) }
        }
    }

    func stopTracking() {
        updates?.cancel()
        updates = nil
        lastViewer = nil
        cancelDrag()
        model = nil
    }

    private var viewerUp: SIMD3<Float> {
        viewer.orientation.inverse.act([0, 1, 0])
    }

    private func updateViewer(_ pose: simd_float4x4) {
        let follow = WindowGeometry.followPose(pose, previous: lastViewer)
        lastViewer = follow
        if viewer.parent !== root {
            root.addChild(viewer)
            initialAnchor?.removeFromParent()
            initialAnchor = nil
        }
        viewer.transform.matrix = follow
        if let drag { display(drag, viewerPose: follow) }
        // 位置沿视线俯仰，独立消除侧面窗口经过俯仰后产生的滚转。
        let up = viewerUp
        for item in SpatialItem.allCases {
            let node = frames[item]?.node ?? panel
            guard node.isEnabled, drag?.item != item else { continue }
            let normal = node.orientation.act([0, 0, 1])
            node.orientation = WindowGeometry.facing(normal, from: .zero, fallback: node.orientation, upAxis: up)
        }
    }

    func attach(_ attachments: RealityViewAttachments, visible: Set<SpatialItem>) {
        for item in SpatialItem.allCases {
            let node = frames[item]?.node ?? panel
            node.isEnabled = visible.contains(item)
            guard node.isEnabled, let view = attachments.entity(for: item.rawValue) else { continue }
            if view.parent !== node { node.addChild(view) }
            if item == .panel {
                if panelView !== view { panelBounds = .zero }
                panelView = view
                updatePanelSize()
                continue
            }
            let size = view.attachment.bounds.extents
            guard size.x > 0, let width = frames[item]?.size.x else { continue }
            view.scale = .init(repeating: width / size.x)
        }
        if let recovery = attachments.entity(for: "recovery"), recovery.parent !== recoveryAnchor {
            // Centre both actions together, below the default panel and its grab bar.
            recovery.position = [0, -0.47, -0.84]
            let pitch = atan2(recovery.position.y, -recovery.position.z)
            recovery.orientation = simd_quatf(angle: pitch, axis: [1, 0, 0])
            recovery.scale = .init(repeating: 0.90)
            recoveryAnchor.addChild(recovery)
        }
    }

    /// SwiftUI 可能晚一帧才完成排版。保持宽高比，并把拖条放在实际内容下方。
    private func updatePanelSize() {
        guard panel.isEnabled, let view = panelView else { return }
        let size = view.attachment.bounds.extents
        let bounds = SIMD2(size.x, size.y)
        guard bounds != panelBounds, size.x > 0, size.y > 0, size.x.isFinite, size.y.isFinite else { return }
        panelBounds = bounds
        let scale = WindowGeometry.panelWidth / size.x
        view.scale = .init(repeating: scale)
        panelBar.position = [0, -size.y * scale / 2 - 0.044, 0.008]
    }

    #if targetEnvironment(simulator)
    var testRecoveryRow: Bool {
        guard recoveryAnchor.children.count == 1,
              let row = recoveryAnchor.children.first as? ViewAttachmentEntity else { return false }
        let size = row.attachment.bounds.extents
        return row.position.x == 0 && row.position.y < 0 && row.position.z < 0
            && size.y > 0 && size.x > 2 * size.y
    }

    var testPanelSize: SIMD2<Float>? {
        guard panel.isEnabled, let view = panelView, panelBounds.x > 0 else { return nil }
        let size = panelBounds * SIMD2(view.scale.x, view.scale.y)
        guard panelBar.position.y + 0.034 < -size.y / 2 else { return nil }
        return size
    }
    #endif

    func resetPlacement(_ model: TeleopModel, restoring: Bool = true) {
        cancelDrag()
        self.model = model
        if let pose = model.motion.currentViewerTransform() ?? lastViewer {
            updateViewer(pose)
        } else {
            initialAnchor?.removeFromParent()
            let initial = AnchorEntity(.head, trackingMode: .once)
            initialAnchor = initial
            root.addChild(initial)
            initial.addChild(viewer)
            viewer.transform = .identity
        }
        hands.attach(world: root, preview: viewer)
        for item in SpatialItem.allCases {
            let node = frames[item]?.node ?? panel
            let saved = restoring ? model.savedPlacement(for: item) : nil
            let center = saved?.center ?? item.defaultCenter
            node.position = center
            node.orientation = WindowGeometry.facing(.zero, from: center, fallback: simd_quatf(angle: 0, axis: [0,1,0]), upAxis: viewerUp)
            frames[item]?.magnify(saved?.scale ?? 1)
        }
    }

    func move(_ target: Entity, from start: SIMD3<Float>, to point: SIMD3<Float>) {
        guard let part = target.components[WindowTarget.self] else { return }
        let frame = frames[part.item]
        let node = frame?.node ?? panel
        guard node.isEnabled else { return }
        guard drag == nil || drag?.target === target else { return }
        let pose = lastViewer ?? viewer.transformMatrix(relativeTo: root)
        if drag == nil {
            let initial = WindowGeometry(center: node.position, rotation: node.orientation, scale: node.scale.x)
            drag = Drag(target: target, item: part.item, corner: part.corner,
                        gesture: WindowDrag(initial: initial, initialViewer: pose, start: start, current: point))
        }
        drag?.gesture.current = point
        if let drag { display(drag, viewerPose: pose) }
    }

    private func display(_ drag: Drag, viewerPose: simd_float4x4) {
        let result = drag.gesture.placement(viewer: viewerPose, item: drag.item, corner: drag.corner)
        let frame = frames[drag.item]
        let node = frame?.node ?? panel
        if drag.corner != nil { frame?.magnify(result.scale) }
        node.position = result.center
        node.orientation = result.rotation
    }

    /// 松手时只保存随头容器中的局部位置和缩放，头显的世界位姿不会写入偏好。
    func endDrag(_ target: Entity) {
        guard drag?.target === target else { return }
        guard let drag, let model, model.attachedItems.contains(drag.item) else {
            cancelDrag()
            return
        }
        self.drag = nil
        let node = frames[drag.item]?.node ?? panel
        guard node.position != drag.gesture.initial.center || node.scale.x != drag.gesture.initial.scale else { return }
        model.savePlacement(for: drag.item, center: node.position, scale: node.scale.x)
    }

    func cancelDrag() {
        guard let drag else { return }
        self.drag = nil
        let node = frames[drag.item]?.node ?? panel
        node.position = drag.gesture.initial.center
        node.orientation = drag.gesture.initial.rotation
        frames[drag.item]?.magnify(drag.gesture.initial.scale)
    }
}
