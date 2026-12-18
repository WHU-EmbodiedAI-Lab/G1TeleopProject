import SwiftUI

private extension CameraProfile.Quality {
    var title: String {
        switch self {
        case .auto: "自动"
        case .smooth: "流畅"
        case .balanced: "均衡"
        case .detail: "清晰"
        }
    }
}

/// 隐藏前向画面会关闭图传，保留画质、帧率、随头和窗口布局偏好。
struct CameraControls: View {
    @Environment(TeleopModel.self) private var model
    var compact = false

    var body: some View {
        Group {
            if model.cameras.paired {
                if compact {
                    let row = HStack(spacing: 12) {
                        switches
                        streamMenu
                        Spacer(minLength: 0)
                        status
                    }
                    ViewThatFits(in: .horizontal) {
                        row
                        row.labelStyle(.titleOnly)
                        VStack(alignment: .leading, spacing: 8) {
                            switches
                            HStack {
                                streamMenu
                                Spacer()
                                status
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            switches
                            Spacer(minLength: 0)
                            status
                        }
                        HStack {
                            Text("图传目标帧率")
                            Spacer()
                            ratePicker.pickerStyle(.segmented).frame(width: 260)
                        }
                        HStack {
                            Text("图传画质")
                            Spacer()
                            qualityPicker.pickerStyle(.menu)
                        }
                        Text("自动模式优先保持流畅。实际帧率取决于相机和网络，调整图传不会改变动作上行帧率。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Label("前向 USB 图传尚未配对", systemImage: "video.slash")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: compact ? 60 : 48, alignment: .leading)
    }

    private var switches: some View {
        let cameras = model.cameras
        return HStack(spacing: 12) {
            Toggle(isOn: Binding(
                get: { cameras.visible.contains(.front) },
                set: { cameras.visible = $0 ? [.front] : [] }
            )) {
                Label("前向广角", systemImage: cameras.visible.isEmpty ? "video.slash" : "video")
            }
            Toggle(isOn: Binding(
                get: { model.followingWindows.contains(.front) },
                set: { enabled in
                    if enabled { model.followingWindows.insert(.front) }
                    else { model.followingWindows.remove(.front) }
                }
            )) {
                Label("画面随头", systemImage: "visionpro")
            }
        }
        .toggleStyle(.button)
        .fixedSize()
    }

    private var ratePicker: some View {
        @Bindable var cameras = model.cameras
        return Picker("图传目标帧率", selection: $cameras.profile.fps) {
            ForEach(CameraProfile.rates, id: \.self) { fps in
                Text("\(fps) fps").tag(fps)
            }
        }
        .labelsHidden()
    }

    private var qualityPicker: some View {
        @Bindable var cameras = model.cameras
        return Picker("图传画质", selection: $cameras.profile.quality) {
            ForEach(CameraProfile.Quality.allCases, id: \.self) { quality in
                Text(quality == .auto ? "自动（流畅优先）" : quality.title).tag(quality)
            }
        }
        .labelsHidden()
    }

    private var streamMenu: some View {
        let profile = model.cameras.profile
        return Menu {
            Section("图传目标帧率") { ratePicker.pickerStyle(.inline) }
            Section("图传画质") { qualityPicker.pickerStyle(.inline) }
        } label: {
            Label("图传 · \(profile.fps) fps · \(profile.quality.title)", systemImage: "slider.horizontal.3")
        }
        .fixedSize()
        .accessibilityHint("选择前向画面的目标帧率和画质。")
    }

    @ViewBuilder private var status: some View {
        let cameras = model.cameras
        if cameras.visible.isEmpty {
            Text("图传已关闭").foregroundStyle(.secondary)
        } else if model.isImmersive {
            let status = cameras.front.status
            Text(status.fps > 0 ? "实测 " + status.label : status.label)
                .monospacedDigit()
                .foregroundStyle(status.live ? Color.mint : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
