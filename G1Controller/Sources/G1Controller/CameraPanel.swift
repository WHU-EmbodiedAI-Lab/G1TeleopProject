import SwiftUI

struct CameraPanel: View {
    @EnvironmentObject var cameras: CameraHub
    @EnvironmentObject var app: Console

    private var realAllowed: Bool {
        CameraHub.allowsReal(app)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Label("头部广角", systemImage: "video")
                    .font(.title2.weight(.semibold))
                if cameras.running {
                    if cameras.simulated {
                        StatusDot("演示测试卡", .orange)
                    } else {
                        Label(cameras.host, systemImage: "lock.shield")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                if cameras.recording { StatusDot("录制中", .red) }
                if cameras.running {
                    Button("关闭预览") { cameras.stop() }
                        .disabled(cameras.recording)
                } else if app.simulated {
                    Button("打开测试卡") { cameras.startDemo() }.buttonStyle(.borderedProminent)
                }
            }
            if !cameras.running && !app.simulated {
                if realAllowed {
                    setup.task { await cameras.findLocalPairing() }
                } else {
                    Label("请等待控制桥确认服务类型，再连接相机。", systemImage: "clock")
                        .foregroundStyle(.secondary)
                }
            }
            CameraTile(feed: cameras.front)
        }
        .padding(20)
        .onChange(of: app.simulated, initial: true) { _, simulation in
            if simulation, cameras.running, !cameras.simulated, !cameras.recording { cameras.stop() }
        }
        .onChange(of: app.preview, initial: true) { _, preview in
            guard preview, !cameras.recording else { return }
            if cameras.running && !cameras.simulated { cameras.stop() }
            if !cameras.running { cameras.startDemo() }
        }
    }

    private var setup: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Label("PC2", systemImage: "network")
                    TextField("主机名或 IPv4 地址", text: $cameras.host)
                        .textFieldStyle(.roundedBorder)
                        .help("仅填写主机地址，连接端口固定为 8102")
                    Button("连接相机") {
                        cameras.startReal(app)
                    }
                    .buttonStyle(.borderedProminent).disabled(!cameras.canConnect)
                }
                HStack(spacing: 10) {
                    Button(cameras.paired ? "更换配对文件…" : "导入配对文件…") {
                        cameras.importPairing()
                    }
                    if cameras.paired {
                        Label("已读取凭据", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Button("清除") { cameras.configure(nil) }.buttonStyle(.link)
                    } else {
                        Text(cameras.issue ?? "请选择 usb-cameras.xcconfig")
                            .foregroundStyle(cameras.issue == nil ? Color.secondary : .orange)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if !app.live {
                        Button("本机测试卡") { cameras.startDemo() }
                    }
                }
            }.disabled(cameras.recording)
        }
    }
}

struct CameraTile: View {
    @EnvironmentObject var cameras: CameraHub
    @EnvironmentObject var app: Console
    @ObservedObject var feed: CameraFeed

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let fresh = feed.fresh(at: ProcessInfo.processInfo.systemUptime)
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Circle().fill(color(fresh)).frame(width: 7, height: 7)
                    Text(readout(fresh)).font(.callout.weight(.medium))
                    Spacer(minLength: 4)
                    ViewThatFits(in: .horizontal) {
                        Text("848 × 480  ·  " + rate(fresh))
                        Text(rate(fresh))
                    }
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 13).frame(height: 38)
                ZStack {
                    Color(red: 0.055, green: 0.075, blue: 0.10)
                    if fresh, let image = feed.image {
                        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                            .accessibilityLabel(feed.camera.title + (cameras.simulated ? "演示" : "校正后实时") + "画面")
                    } else {
                        placeholder
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(.quaternary))
        }
    }

    private func color(_ fresh: Bool) -> Color {
        if fresh { return cameras.simulated ? .orange : .green }
        switch feed.state {
        case .idle: return .gray
        case .opening: return .yellow
        default: return .red
        }
    }

    private func rate(_ fresh: Bool) -> String {
        if fresh, let fps = feed.fps { return String(format: "%.1f fps", fps) }
        let fps = cameras.simulated ? 10 : feed.settings?.fps ?? CameraDisplaySettings.preference(feed.camera).fps
        return "目标 \(fps) fps"
    }

    private func readout(_ fresh: Bool) -> String {
        if fresh { return cameras.simulated ? "测试画面" : feed.camera.title + " · 已校正" }
        switch feed.state {
        case .idle: return "未连接"
        case .opening: return "连接中"
        default: return "失联"
        }
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 9) {
            switch feed.state {
            case .idle:
                Image(systemName: "video.slash").font(.title2)
                Text("等待预览")
            case .opening:
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("等待首帧")
            case .failed(let failure):
                Text(failure.rawValue).lineLimit(2).multilineTextAlignment(.center)
                Button("重连") { cameras.retry(feed.camera, app: app) }
                    .buttonStyle(.bordered)
                    .disabled(cameras.recording ||
                              (!cameras.simulated && !CameraHub.allowsReal(app)))
            case .live:
                Image(systemName: "wifi.exclamationmark")
                Text("画面已过期")
            }
        }.padding(.horizontal, 8).foregroundStyle(.white.opacity(0.78))
    }
}
