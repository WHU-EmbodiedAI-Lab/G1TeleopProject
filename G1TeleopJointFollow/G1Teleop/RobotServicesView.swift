import SwiftUI

private struct RobotServicesStatus: Decodable, Sendable {
    struct Service: Decodable, Identifiable {
        let id: String
        let unit: String
        let active_state: String
        let sub_state: String
        let load_state: String
    }

    let services: [Service]
    let services_error: String?
}

private struct RobotRecordingStatus: Decodable, Sendable {
    struct Session: Decodable {
        let state: String
        let name: String?
        let path: String?
        let sensors: Sensors?
    }
    struct Sensors: Decodable {
        let streams: [String: Stream]?
    }
    struct Stream: Decodable {
        let state: String
        let samples: Int?
        let dropped: Int?
        let error: String?
    }

    let active: Session?
    let default_root: String
}

private struct StatusRead<Snapshot> {
    var value: Snapshot?
    var error: String?
    var checked: Date?
}

private struct StatusTarget: Equatable {
    let host: String
    let controlPort: Int
    let recordingPort: Int
    let token: String
}

struct RobotServicesView: View {
    private let returnToControls: (() -> Void)?
    @Environment(TeleopModel.self) private var model
    @State private var expanded = false
    @State private var attempt = 0
    @State private var selectedTarget: StatusTarget?
    @State private var panel = StatusRead<PanelState>()
    @State private var services = StatusRead<RobotServicesStatus>()
    @State private var recording = StatusRead<RobotRecordingStatus>()

    private var target: StatusTarget {
        StatusTarget(host: model.host.trimmingCharacters(in: .whitespacesAndNewlines),
                     controlPort: Int(model.panelPortText) ?? 0, recordingPort: model.capture.port,
                     token: model.capture.token)
    }

    init(returnToControls: (() -> Void)? = nil) {
        self.returnToControls = returnToControls
    }

    var body: some View {
        Group {
            if let returnToControls {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("机器人服务详情").font(.title2.bold())
                        Spacer()
                        Button("返回遥操", action: returnToControls)
                    }
                    ScrollView { details }
                }
            } else {
                DisclosureGroup("机器人服务详情", isExpanded: $expanded) {
                    if expanded { details }
                }
            }
        }
        .font(.headline)
        .padding(18)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .onAppear { if returnToControls != nil { selectedTarget = target } }
        .onChange(of: expanded) {
            selectedTarget = expanded ? target : nil
            panel = StatusRead()
            services = StatusRead()
            recording = StatusRead()
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(target.host.isEmpty ? "请填写机器人地址" : target.host)
                    .font(.subheadline.monospaced())
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") {
                    selectedTarget = target
                    attempt += 1
                }
            }
            if target == selectedTarget {
                controlDetails
                Divider()
                servicesDetails
                Divider()
                recordingDetails
            } else {
                warningText("连接设置已变更，点「刷新」查询当前机器人")
            }
        }
        .padding(.top, 8)
        .task(id: target == selectedTarget ? selectedTarget : nil) {
            if let selectedTarget, target == selectedTarget { await watch(selectedTarget) }
        }
        .id(attempt)
    }

    private var controlDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("连接与跟随", checked: panel.checked)
            detail("动作与图传", model.panelHost == target.host ? model.connectionText : "未连接此地址")
            if let state = panel.value {
                detail("控制阶段", state.heartbeatIsCurrent ? (state.phase?.title ?? "未知") : "遥操心跳已中断")
                if let age = state.heartbeatAge {
                    detail("上次心跳", age > 86400 || age < 0 ? "未收到近期心跳" : String(format: "%.1f 秒前", age))
                }
                if state.heartbeatIsCurrent, let fresh = state.trackingFresh {
                    detail("机器人收到双手帧", fresh ? "最近 0.75 秒内收到" : "等待新帧")
                }
                if let command = state.lastCommand, command != "none" { detail("最近控制指令", command) }
            } else {
                readMessage(panel.error)
            }
            if let error = model.motionError {
                detail("头显手部追踪", error)
            } else if model.motionReady {
                detail("头显手部追踪", "左手" + (model.leftHandVisible ? "可见" : "未跟踪") +
                       " · 右手" + (model.rightHandVisible ? "可见" : "未跟踪"))
            } else {
                detail("头显手部追踪", model.isImmersive ? "启动中" : "进入遥操后启动")
            }
        }
    }

    private var servicesDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("系统服务", checked: services.checked)
            if let status = services.value {
                if let warning = status.services_error { warningText(warning) }
                if status.services.isEmpty && status.services_error == nil {
                    warningText("面板未返回服务清单")
                }
                ForEach(status.services) { service in
                    VStack(alignment: .leading, spacing: 2) {
                        detail(serviceNames[service.id] ?? service.id,
                               service.load_state == "not-found" ? "未安装" : stateName(service.active_state))
                        Text("\(service.unit) · \(service.load_state) / \(service.active_state) / \(service.sub_state)")
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                }
            } else {
                readMessage(services.error)
            }
        }
    }

    private var recordingDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("录制与传感器", checked: recording.checked)
            if let status = recording.value {
                if let session = status.active {
                    detail("机器人录制", stateName(session.state))
                    if let name = session.name { detail("会话名称", name) }
                    if let path = session.path { detail("保存目录", path) }
                    if let streams = session.sensors?.streams, !streams.isEmpty {
                        ForEach(streams.keys.sorted(), id: \.self) { name in
                            if let stream = streams[name] {
                                VStack(alignment: .leading, spacing: 2) {
                                    detail(sensorNames[name] ?? name, streamText(stream))
                                    if let error = stream.error, !error.isEmpty { warningText(error) }
                                }
                            }
                        }
                    } else {
                        Text("等待服务端报告传感器采样数据").font(.caption)
                    }
                } else {
                    detail("机器人录制", "空闲")
                    detail("默认目录", status.default_root)
                    Text("当前未采样。开始录制后可查看各传感器的样本数和丢帧。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                readMessage(recording.error)
            }
        }
    }

    private func sectionTitle(_ title: String, checked: Date?) -> some View {
        HStack {
            Text(title).font(.subheadline.bold())
            Spacer()
            if let checked {
                Text("查询于 " + checked.formatted(date: .omitted, time: .standard))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).multilineTextAlignment(.trailing)
        }.font(.caption)
    }

    @ViewBuilder private func readMessage(_ error: String?) -> some View {
        if let error { warningText(error) }
        else { Text("正在查询…").font(.caption).foregroundStyle(.secondary) }
    }

    private func warningText(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.orange)
    }

    private func streamText(_ stream: RobotRecordingStatus.Stream) -> String {
        var fields = [stateName(stream.state)]
        if let samples = stream.samples { fields.append("\(samples) 个样本") }
        if let dropped = stream.dropped, dropped > 0 { fields.append("丢帧 \(dropped)") }
        return fields.joined(separator: " · ")
    }

    private func watch(_ target: StatusTarget) async {
        panel = StatusRead()
        services = StatusRead()
        recording = StatusRead()
        let control = CaptureAPI(host: target.host, port: target.controlPort, token: target.token)
        let capture = CaptureAPI(host: target.host, port: target.recordingPort, token: target.token)
        async let heartbeats: () = poll(control, path: "/state", as: PanelState.self) { panel = $0 }
        async let system: () = poll(control, path: "/services", as: RobotServicesStatus.self) { services = $0 }
        async let sessions: () = poll(capture, path: "/v1/status", as: RobotRecordingStatus.self) { recording = $0 }
        _ = await (heartbeats, system, sessions)
    }

    private func poll<T>(_ api: CaptureAPI, path: String, as type: T.Type,
                         publish: (StatusRead<T>) -> Void) async where T: Decodable & Sendable {
        while !Task.isCancelled {
            var result = StatusRead<T>()
            do {
                result.value = try await api.readStatus(path, as: type)
            } catch {
                switch (error as? CaptureFailure)?.status {
                case 401, 403: result.error = "配对令牌被拒绝，请在「同步录制」核对令牌"
                case 404: result.error = path == "/services"
                    ? "该面板版本未提供系统服务明细" : "此地址未提供该状态接口"
                default: result.error = "状态未知 · " + error.localizedDescription
                }
            }
            guard !Task.isCancelled else { return }
            result.checked = Date()
            publish(result)
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private let serviceNames = ["standby": "遥操与动作跟随", "panel": "控制面板", "discovery": "头显发现",
                                "capture": "同步录制", "camera": "机器人图传", "hand": "灵巧手", "mdns": "局域网广播"]
    private let sensorNames = ["body": "机身关节", "left_hand": "左灵巧手", "right_hand": "右灵巧手",
                               "rgb": "彩色相机", "depth": "深度相机", "lidar": "激光雷达"]
    private func stateName(_ state: String) -> String {
        ["active": "运行中", "inactive": "已停止", "failed": "故障", "activating": "启动中",
         "deactivating": "正在停止", "unknown": "未知", "starting": "正在开始", "recording": "采集中",
         "stopping": "正在停止", "waiting": "等待首个样本", "stale": "近期无样本",
         "disabled": "未启用", "unavailable": "不可用", "partial": "数据不完整",
         "complete": "已完成", "uploading": "等待头显上传"][state] ?? state
    }
}
