import SwiftUI

struct CapturePanel: View {
    @Bindable var model: CaptureModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("同步录制").font(.headline)
            TextField("录制名称", text: $model.name)
            TextField("机器人保存目录（留空使用服务端默认目录）", text: $model.root)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            HStack {
                Text("录制服务端口")
                TextField("8091", value: $model.port, format: .number.grouping(.never))
                    .frame(width: 115)
            }
            SecureField("机器人配对令牌", text: $model.token)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Text("进入 Virtual Reality 后，用下方悬浮面板的「开始同步录制」采集机器人和头显数据。")
                .font(.caption)
            Text("头显相机 · " + model.cameraText).font(.caption)
            CaptureActions(model: model, host: nil)
        }
        .textFieldStyle(.roundedBorder)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .task { if model.phase == .retry { await model.recover() } }
    }
}

struct CaptureActions: View {
    let model: CaptureModel
    let host: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch model.phase {
            case .idle:
                if let host {
                    Button("开始同步录制") { Task { await model.start(host: host) } }
                        .disabled(model.token.isEmpty)
                }
            case .starting:
                Text("正在启动录制…")
            case .recording:
                Button("停止并归档") { Task { await model.stop() } }
                    .tint(.red)
                Text(model.cameraText).font(.caption)
                if !model.sensorText.isEmpty { Text(model.sensorText).font(.caption).lineLimit(3) }
            case .transferring: ProgressView()
            case .retry:
                Button("恢复并续传") { Task { await model.recover() } }
                    .disabled(model.token.isEmpty)
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption).lineLimit(host == nil ? nil : 2)
            }
        }
    }
}
