import SwiftUI

/// Motor positions are normalized feedback. Only the tactile service provides touch.
struct HandPanel: View {
    @EnvironmentObject private var app: Console

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            content(app.livePoint(at: ProcessInfo.processInfo.systemUptime))
        }
    }

    private func content(_ point: TapePoint?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Header("实时电机位置", "waveform.path.ecg")
                    if app.simulated { StatusDot("模拟数据", .orange) }
                    Spacer()
                    if let ms = point?.handAgeMs, point?.handLeft != nil || point?.handRight != nil {
                        Text(String(format: "反馈距采样 %.0f ms", ms)).monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Text(app.online ? "暂无有效反馈" : "未连接").foregroundStyle(.secondary)
                    }
                }
                HStack(alignment: .top, spacing: 14) {
                    MotorPanel(title: "左手", values: point?.handLeft, color: .blue)
                    MotorPanel(title: "右手", values: point?.handRight, color: .teal)
                }
                Panel {
                    TactileReadings(point: point, simulated: app.simulated, context: .live)
                }
                Text("电机位置按 0–1 显示。录制时会保存左右手位置、关节角和可用的指尖触觉。持续触发的参考值单独保存，不计入有效触觉。缺失或过期的读数不会补零。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(20)
        }
    }
}

private struct MotorPanel: View {
    let title: String
    let values: [Double]?
    let color: Color
    private let labels = ["拇指弯曲", "拇指辅助", "食指", "中指", "无名指", "小指"]

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text(title).font(.title3.weight(.semibold))
                    Spacer()
                    StatusDot(values == nil ? "无数据" : "6 / 6", values == nil ? .secondary : color)
                }
                Divider()
                ForEach(labels.indices, id: \.self) { index in
                    let value = values?[index]
                    HStack(spacing: 13) {
                        Text(labels[index]).frame(width: 58, alignment: .leading)
                        ProgressView(value: value ?? 0).tint(color).opacity(value == nil ? 0.25 : 1)
                        Text(value.map { String(format: "%.3f", $0) } ?? "—")
                            .font(.body.monospacedDigit().weight(.medium)).frame(width: 53, alignment: .trailing)
                    }.frame(height: 21)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title + labels[index])
                    .accessibilityValue(value.map { String(format: "%.3f", $0) } ?? "无数据")
                }
            }
        }
    }
}
