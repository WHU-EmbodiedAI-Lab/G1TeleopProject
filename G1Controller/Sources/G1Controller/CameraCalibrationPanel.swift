import SwiftUI

/// Per-camera display settings share the front calibration with local N1.7.
/// The two wrist mounts stay relative to their own links as the arms move.
@MainActor struct CameraCalibrationPanel: View {
    @EnvironmentObject var app: Console
    @EnvironmentObject var cameras: CameraHub
    @State private var selected: USBCamera
    @State private var profile: FrontCalibration?
    @State private var issue: String?
    @State private var busy = false
    @State private var fps = 60
    @State private var quality = "auto"

    init(selected: USBCamera = .front) {
        _selected = State(initialValue: selected)
    }

    private var locked: Bool {
        busy || cameras.recording || (selected == .front && app.calibrationLocked)
    }

    var body: some View {
        GeometryReader { area in
            let side = min(344, max(295, area.size.width * 0.36))
            let previewWidth = max(310, area.size.width - side - 56)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Picker("选择相机", selection: $selected) {
                            ForEach(USBCamera.allCases) { camera in Text(camera.title).tag(camera) }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 380).disabled(busy)
                        Spacer()
                        Label("USB " + selected.port, systemImage: "cable.connector")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 14) {
                            CameraTile(feed: cameras.feed(selected))
                                .frame(height: 38 + min(500, previewWidth * 9 / 16))
                            previewConnection
                            displayControls
                        }
                        parameters.frame(width: side)
                    }
                }.padding(20)
            }
        }
        .task(id: selected) {
            let autoOpen = cameras.running || app.online || app.preview
            cameras.closeWristPreviews()
            let settings = CameraDisplaySettings.preference(selected)
            fps = settings.fps
            quality = settings.quality
            readProfile()
            if autoOpen { await openPreview(selected) }
        }
        .onChange(of: app.online) { _, online in
            if online { Task { await openPreview(selected) } }
        }
        .onDisappear { cameras.closeWristPreviews() }
    }

    @ViewBuilder private var previewConnection: some View {
        if app.simulated {
            Label("演示使用测试图，未套用实机标定。", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        } else if !cameras.running || !cameras.paired {
            HStack {
                Button("连接预览") { Task { await openPreview(selected) } }
                    .disabled(!CameraHub.allowsReal(app) || cameras.recording)
                Button("相机配对…") { app.page = .cameras }.buttonStyle(.link)
                Spacer()
                Text(cameras.issue ?? cameras.host).lineLimit(2)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var displayControls: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Header("预览显示", "display")
                    Spacer()
                    Button("恢复显示默认值") { saveDisplay(fps: selected.defaultFPS, quality: "auto") }
                        .buttonStyle(.link).controlSize(.small)
                }
                displayPicker("帧率", value: Binding(get: { fps }, set: { saveDisplay(fps: $0, quality: quality) })) {
                    ForEach(CameraDisplaySettings.rates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                displayPicker("画质", value: Binding(get: { quality }, set: { saveDisplay(fps: fps, quality: $0) })) {
                    ForEach(CameraDisplaySettings.qualities, id: \.self) {
                        Text(CameraDisplaySettings.label($0)).tag($0)
                    }
                }
                Text(cameras.recording ? "本机录制中，结束后可修改预览设置。" :
                    "仅调整这台相机的预览。实际帧率取决于采集速度和网络，PC2 原始录制与模型输入不受影响。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(busy || cameras.recording)
    }

    private func displayPicker<T: Hashable, Labels: View>(_ title: String, value: Binding<T>,
                                                          @ViewBuilder labels: () -> Labels) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Picker(title, selection: value, content: labels).labelsHidden().pickerStyle(.segmented)
        }
    }

    private var parameters: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Header("标定参数", "camera.aperture")
                    Spacer()
                    if busy {
                        ProgressView().controlSize(.small)
                    } else if let profile {
                        StatusDot(profile.title, .green)
                    }
                }
                if let profile {
                    let r = profile.report
                    Group {
                        LabeledContent("原始尺寸", value: "1920 × 1080")
                        LabeledContent("焦距 fx / fy", value: pair(r.fx, r.fy))
                        LabeledContent("主点 cx / cy", value: pair(r.cx, r.cy))
                        LabeledContent("校正焦距", value: pair(r.rectifiedFx, profile.optics.P[1][1]))
                        DisclosureGroup("鱼眼畸变系数") {
                            ForEach(0..<4, id: \.self) { i in
                                LabeledContent("k\(i + 1)", value: String(format: "%.9g", profile.optics.D[i]))
                            }
                        }
                        Divider()
                        LabeledContent("参考连杆", value: selected.parentLink)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("光心坐标 X / Y / Z（毫米）").foregroundStyle(.secondary)
                            Text(r.originM.map { String(format: "%.2f", $0 * 1000) }.joined(separator: "  /  "))
                        }
                        LabeledContent("标定编号", value: r.id)
                    }.monospacedDigit().textSelection(.enabled)
                    if !r.motionValidated {
                        Label("外参待复核，尚未通过实机运动验证。", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                    }
                }
                Divider()
                Button("导入标定文件夹…", action: chooseFolder)
                    .buttonStyle(.borderedProminent).disabled(locked)
                HStack {
                    Button("恢复默认") { Task { await configure(.useDefault) } }
                    Button("重新检查") { Task { await configure(.refresh) } }
                }.disabled(locked)
                if let issue { Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                Text(selected == .front
                     ? "头部标定同时用于概览、相机预览和本机 VLA。执行中不能切换标定。"
                     : "腕部外参相对于对应腕关节。更换机位后请重新标定。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func pair(_ a: Double, _ b: Double) -> String {
        String(format: "%.2f / %.2f px", a, b)
    }

    private func readProfile() {
        do {
            profile = try FrontCalibrationStore.local(for: selected).displayProfile()
            issue = nil
        } catch {
            profile = nil
            issue = error.localizedDescription
        }
    }

    private func openPreview(_ camera: USBCamera) async {
        if !app.simulated && !cameras.paired && CameraHub.allowsReal(app) {
            await cameras.findLocalPairing()
        }
        guard !Task.isCancelled, camera == selected, app.page == .calibration else { return }
        cameras.preview(camera, app: app)
    }

    private func saveDisplay(fps: Int, quality: String) {
        CameraDisplaySettings.save(selected, fps: fps, quality: quality)
        self.fps = fps
        self.quality = quality
        if cameras.running { cameras.preview(selected, app: app) }
    }

    private func chooseFolder() {
        let camera = selected
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入"
        panel.message = "选择含 \(camera.fileName) 和 handeye-extrinsics.json 的文件夹。仅更新\(camera.title)。"
        panel.begin { result in
            guard result == .OK, let url = panel.url, selected == camera, app.page == .calibration else { return }
            Task { await configure(.load(url)) }
        }
    }

    private func configure(_ request: FrontCalibrationStore.Request) async {
        guard !locked else { return }
        let camera = selected
        busy = true
        defer { busy = false }
        if camera == .front {
            await app.configureCalibration(request)
            readProfile()
            issue = app.calibrationUpdateIssue ?? app.calibrationIssue ?? issue
        } else {
            let store = FrontCalibrationStore.local(for: camera)
            do {
                profile = try await Task.detached { try store.perform(request) }.value
                issue = nil
            } catch {
                readProfile()
                issue = error.localizedDescription
            }
        }
        // Front is shared with the dashboard and must update even when navigating away mid-import.
        if cameras.running && (camera == .front || app.page == .calibration) {
            cameras.preview(camera, app: app)
        }
    }
}
