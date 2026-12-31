import SwiftUI
import CoreGraphics

@MainActor @Observable
final class CameraOptions {
    #if targetEnvironment(simulator)
    let paired = true
    #else
    let paired = USBCameraStream.configured
    #endif
    var available: [SpatialItem] { paired ? [.front] : [] }
    @ObservationIgnored var onSettingsChange: (() -> Void)?
    var visible: Set<SpatialItem> = [] { didSet { onSettingsChange?() } }
    var profile = CameraProfile() {
        didSet { if profile != oldValue { onSettingsChange?() } }
    }
    let front = CameraFeed()

    init() {
        visible = Set(available)
    }
}

/// 系统窗口和随头视图只读取同一帧，切换布局不重连图传。
struct VideoContents: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        let feed = model.cameras.front
        let live = feed.status.live
        let status = feed.status.label
        ZStack {
            Color.black.opacity(0.86)
            if live {
                CameraPicture()
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash").font(.title)
                    Text(status).font(.callout)
                }
                .foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .topLeading) {
            HStack(spacing: 8) {
                Circle().fill(live ? Color.mint : Color.orange).frame(width: 9, height: 9)
                Text(SpatialItem.front.name).fontWeight(.semibold)
                if live { Text(status).monospacedDigit().foregroundStyle(.secondary) }
            }
            .font(.caption)
            .padding(.horizontal, 13).padding(.vertical, 7)
            .background(.black.opacity(0.55), in: .capsule)
            .padding(14)
            .allowsHitTesting(false)
        }
        .accessibilityLabel(SpatialItem.front.name + "，" + status)
    }
}

/// 将图像刷新限制在最内层，避免每帧重建标题和控制区域。
private struct CameraPicture: View {
    @Environment(TeleopModel.self) private var model

    var body: some View {
        if let frame = model.cameras.front.image {
            Image(decorative: frame, scale: 1)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }
}

@MainActor @Observable
final class CameraFeed {
    var image: CGImage?
    var status: USBCameraStream.Status = .waiting("连接中")
    @ObservationIgnored private var generation = 0

    func play(host: String?, profile: CameraProfile) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let id = generation
        image = nil
        status = .waiting(host == nil ? "未连接" : "连接中")
        guard let host else { return }
        defer {
            if generation == id {
                image = nil
                status = .waiting("未连接")
            }
        }
        #if targetEnvironment(simulator)
        var tick = 0
        let interval = Duration.seconds(1) / profile.fps
        var next = ContinuousClock.now
        var start = next
        var count = 0
        while !Task.isCancelled, generation == id {
            image = USBTestCard.image(tick: tick)
            if image != nil {
                if !status.live { status = .streaming(fps: 0, kbps: 0) }
                count += 1
            }
            tick &+= 1
            next += interval
            if next < .now { next = .now + interval }
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled, generation == id else { return }
            let now = ContinuousClock.now
            let span = now - start
            if span >= .seconds(1) {
                status = .streaming(fps: Double(count) / (span / Duration.seconds(1)), kbps: 0)
                start = now
                count = 0
            }
        }
        #else
        await USBCameraStream.run(host: host, profile: profile) { image in
            guard self.generation == id, !Task.isCancelled else { return }
            self.image = image
        } onStatus: { status in
            guard self.generation == id, !Task.isCancelled else { return }
            if !status.live { self.image = nil }
            TeleopDiagnostics.record("camera", status.label)
            self.status = status
        }
        #endif
    }
}

struct CameraPlayback: ViewModifier {
    private struct Request: Equatable {
        let host: String
        let profile: CameraProfile
    }

    @Environment(TeleopModel.self) private var model
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        let cameras = model.cameras
        let enabled = model.isImmersive && !model.leavingVR && phase == .active && cameras.paired && cameras.visible.contains(.front)
        // 只替换图传任务，窗口布局、动捕上行和机载录制均保持原状。
        let request = enabled ? Request(host: model.host, profile: cameras.profile) : nil
        content.task(id: request) {
            await cameras.front.play(host: request?.host, profile: request?.profile ?? CameraProfile())
        }
    }
}

#if targetEnvironment(simulator)
import UIKit
@MainActor
private enum USBTestCard {
    static func image(tick: Int) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let bounds = CGRect(x: 0, y: 0, width: 424, height: 240)
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { renderer in
            let context = renderer.cgContext
            let accent = UIColor.systemMint
            UIColor(white: 0.08, alpha: 1).setFill()
            context.fill(bounds)
            accent.withAlphaComponent(0.22).setFill()
            for x in stride(from: 12, to: 424, by: 40) { context.fill(CGRect(x: x, y: 0, width: 1, height: 240)) }
            for y in stride(from: 0, to: 240, by: 40) { context.fill(CGRect(x: 0, y: y, width: 424, height: 1)) }
            accent.setFill()
            context.fill(CGRect(x: 0, y: 234, width: (tick % 60) * 7, height: 6))
            let text = "FRONT · SIM" as NSString
            let style: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 40, weight: .bold), .foregroundColor: accent]
            text.draw(at: CGPoint(x: (424 - text.size(withAttributes: style).width) / 2, y: 97), withAttributes: style)
        }.cgImage
    }
}
#endif
