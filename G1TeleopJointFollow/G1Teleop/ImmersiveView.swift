//
//  ImmersiveView.swift
//  G1Teleop
//
//  沉浸式场景：一块贴在眼前的视频平面，显示机器人头部相机画面。
//
//  摆位方式和 vuer 的 ImageBackground 完全一致：
//    height = 1.4 m，distanceToCamera = 0.8 m（immersive）
//    height = 0.75 m，distanceToCamera = 2.0 m（ego）
//  用 AnchoringComponent(.head) 让它随头显以原生帧率跟随，
//  不需要每帧手动改 transform。
//

import SwiftUI
import RealityKit
import CoreGraphics

@MainActor
final class VideoScreen {
    /// 头锚点：让画面以原生帧率跟着头显走，不需要每帧手动改 transform
    let root = AnchorEntity(.head)
    let entity = ModelEntity()
    private var texture: TextureResource?
    private var material = UnlitMaterial()
    private var currentHeight: Float = 1.4
    private var currentDistance: Float = 0.8
    private var currentAspect: Float = 4.0 / 3.0

    init() {
        material.color = .init(tint: .white)
        entity.model = ModelComponent(
            mesh: .generatePlane(width: 1.86, height: 1.4),
            materials: [material]
        )
        entity.position = [0, 0, -0.8]
        root.addChild(entity)
    }

    /// 按显示模式调整尺寸/距离（参数来自机器人端配置：单目 640x480）
    func configure(height: Float, distance: Float, aspect: Float) {
        let aspect = aspect > 0.1 ? aspect : 4.0 / 3.0
        guard height != currentHeight || distance != currentDistance || abs(aspect - currentAspect) > 0.001 else {
            entity.isEnabled = height > 0
            return
        }
        currentHeight = height
        currentDistance = distance
        currentAspect = aspect
        entity.isEnabled = height > 0
        guard height > 0 else { return }
        let width = height * aspect
        entity.model?.mesh = .generatePlane(width: width, height: height)
        entity.position = [0, 0, -distance]
    }

    func apply(_ image: CGImage?) async {
        guard let image else { return }
        // 每帧都要上传 640x480，别生成 mipmap
        let options = TextureResource.CreateOptions(semantic: .color, mipmapsMode: .none)
        if let texture {
            try? texture.replace(withImage: image, options: options)
        } else if let created = try? await TextureResource(image: image, withName: "robot-head", options: options) {
            texture = created
            material.color = .init(tint: .white, texture: .init(created))
            entity.model?.materials = [material]
        }
    }
}

struct ImmersiveView: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var screen = VideoScreen()

    var body: some View {
        RealityView { content, attachments in
            content.add(screen.root)
            if let hud = attachments.entity(for: "hud") {
                // 头锚点组件随头一起转，面板中心应位于正前方视线内。
                hud.position = [0, -0.18, -0.72]
                hud.scale = .init(repeating: 0.68)
                screen.root.addChild(hud)
            }
            screen.configure(
                height: model.displayMode.planeHeight,
                distance: model.displayMode.planeDistance,
                aspect: 4.0 / 3.0
            )
        } attachments: {
            Attachment(id: "hud") {
                ImmersiveHUD()
                    .environment(model)
            }
        }
        .task {
            await model.startTeleop()
        }
        .onChange(of: model.imageSequence) { _, _ in
            Task { await screen.apply(model.latestImage) }
        }
        .onChange(of: model.displayMode) { _, mode in
            screen.configure(height: mode.planeHeight, distance: mode.planeDistance, aspect: 4.0 / 3.0)
        }
        .onAppear { model.isImmersive = true }
        .onDisappear {
            model.isImmersive = false
            model.stopTeleop()
            // 退出沉浸空间（含系统手势退出）后把主窗口还回来，否则 App 会没有窗口
            openWindow(id: TeleopModel.mainWindowID)
        }
    }
}

/// 沉浸状态下的小面板：帧率 + 暂停/退出
struct ImmersiveHUD: View {
    @Environment(TeleopModel.self) private var model
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var showingServices = false

    var body: some View {
        if showingServices {
            RobotServicesView(returnToControls: { showingServices = false })
                .frame(width: 540, height: 370)
                .glassBackgroundEffect()
        } else {
            controls
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Text(model.controlTitle).font(.headline)
            if let detail = model.startHint {
                Text(detail).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.commandError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 14) {
                metric("动捕", String(format: "%.0f Hz", model.handHz))
                metric("上行", String(format: "%.0f Hz", model.sendHz))
                metric("图传", String(format: "%.0f fps", model.imageHz))
                FollowButton()
                Button("退出") { Task { await dismissImmersiveSpace() } }
                    .buttonStyle(.bordered)
            }
            Button("服务详情") { showingServices = true }
            CaptureActions(model: model.capture, host: model.motionReady ? model.host : nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassBackgroundEffect()
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.system(size: 13)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded))
        }
    }
}


struct FollowButton: View {
    @Environment(TeleopModel.self) private var model
    var body: some View {
        let pause = model.canPause
        Button {
            Task { await model.sendPanel(pause ? "CMD_PAUSE" : "CMD_START") }
        } label: {
            Label(pause ? "暂停跟随" : "开始跟随", systemImage: pause ? "pause.fill" : "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .disabled(!model.canToggleFollow)
    }
}
