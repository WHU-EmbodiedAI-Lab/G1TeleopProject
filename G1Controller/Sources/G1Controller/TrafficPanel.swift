import SwiftUI
import Charts

enum TrafficPeer: String, CaseIterable, Identifiable {
    case mac = "Mac", vision = "Vision Pro", api = "VLA / API"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .mac: "laptopcomputer"
        case .vision: "visionpro"
        case .api: "chevron.left.forwardslash.chevron.right"
        }
    }
    var channels: [(String, TrafficChannel)] {
        switch self {
        case .mac: [("状态与急停", .supervision), ("头部广角", .front), ("左手腕", .left), ("右手腕", .right)]
        case .vision: [("姿态追踪", .tracking), ("前向广角", .video)]
        case .api: [("接口请求与回复", .api)]
        }
    }
    var note: String {
        switch self {
        case .mac: "状态与急停统计 HTTP 请求与回复。三路相机分别按 JPEG 和确认消息计量，不含 SSH、TLS、WebSocket 封装。"
        case .vision: "按已配置的头显地址，每秒采样追踪与图传的 TCP 字节数。包括 TLS，不含启动器轮询，短连接和尾包可能漏计。"
        case .api: "汇总使用 API 身份的所有客户端，含已认证请求的 HTTP 报头与正文。需要机载流量上报，首次读数用作基线。"
        }
    }
    func flow(_ snapshot: TrafficSnapshot) -> TrafficSnapshot.Flow {
        snapshot.flow(channels.map(\.1))
    }
}

enum TrafficText {
    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        var amount = Double(value)
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var unit = 0
        while amount >= 1_000 && unit < units.count - 1 { amount /= 1_000; unit += 1 }
        let digits = unit == 0 || amount >= 100 ? 0 : amount >= 10 ? 1 : 2
        return String(format: "%.*f", digits, amount) + " " + units[unit]
    }
    static func rate(_ n: Int64?) -> String {
        n == nil ? "—" : bytes(n) + "/s"
    }
}

extension TrafficSnapshot {
    // Isolated, deterministic fixture for the offline demo. Never applied to the live meter.
    static var example: TrafficSnapshot {
        var rows: [TrafficChannel: Entry] = [:]
        for (index, channel) in TrafficChannel.allCases.enumerated() {
            let incoming = [2_110, 30, 117_000, 2_100, 12_400, 90, 90][index]
            let outgoing = [14_005, 304_000, 24_100, 313_300, 66_720, 216_000, 182_000][index]
            var entry = Entry()
            entry.last = 60
            for second in 0..<60 {
                let x = Double(second + 3 * index)
                let scale = 1 + sin(x / 4) / 7 + sin(x * 2.7) / 11
                let pair = BytePair(toG1: Int64(Double(incoming) * scale), fromG1: Int64(Double(outgoing) * scale))
                entry.seconds[second] = pair
                entry.total = entry.total + pair
            }
            rows[channel] = entry
        }
        return TrafficSnapshot(since: .now.addingTimeInterval(-60), now: 60, entries: rows)
    }
}

struct TrafficSummary: View {
    @EnvironmentObject var app: Console
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let sample = app.preview ? TrafficSnapshot.example : TrafficMeter.shared.snapshot()
            let data = TrafficPeer.mac.flow(sample)
            Button { app.page = .traffic } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.arrow.down").foregroundStyle(Color.accentColor)
                    Text("Mac ↔ G1").fontWeight(.medium)
                    Spacer()
                    Text(TrafficText.rate(data.rate?.sum)).monospacedDigit()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.padding(.horizontal, 15).padding(.vertical, 11)
                    .background(.background, in: RoundedRectangle(cornerRadius: 13))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看所有设备的双向速率和累计传输量")
        }
    }
}

struct TrafficPanel: View {
    let demo: Bool
    let simulation: Bool
    @State private var selected = TrafficPeer.mac
    @State private var snapshot = TrafficMeter.shared.snapshot()
    @State private var confirm = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    if demo {
                        Label("离线演示 · 示例数据", systemImage: "info.circle").foregroundStyle(.orange)
                    } else {
                        Text("本机统计始于 " + snapshot.since.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("每秒刷新").font(.callout).foregroundStyle(.secondary)
                    Button("清零…") { confirm = true }.disabled(demo || snapshot.entries.isEmpty)
                }
                TrafficContents(snapshot: demo ? .example : snapshot, selected: $selected)
            }.padding(20)
        }
        .task(id: demo) {
            while !Task.isCancelled && !demo {
                snapshot = TrafficMeter.shared.snapshot()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .alert("清零本机统计？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("清零", role: .destructive) {
                TrafficMeter.shared.clear()
                snapshot = TrafficMeter.shared.snapshot()
            }
        } message: {
            Text("清除本次累计值和速率曲线。连接、机器人状态与录制文件不受影响。")
        }
    }
}

private struct TrafficContents: View {
    let snapshot: TrafficSnapshot
    @Binding var selected: TrafficPeer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                VStack(spacing: 4) {
                    labels("设备链路")
                    ForEach(TrafficPeer.allCases) { peer in
                        let flow = peer.flow(snapshot)
                        Button { selected = peer } label: {
                            HStack(spacing: 6) {
                                HStack(spacing: 9) {
                                    Image(systemName: peer.symbol).foregroundStyle(Color.accentColor).frame(width: 22)
                                    Text(peer.rawValue + " ↔ G1").fontWeight(.medium)
                                    Spacer(minLength: 1)
                                }.frame(maxWidth: .infinity)
                                values(flow)
                            }
                            .padding(.horizontal, 10).frame(height: 42)
                            .background(selected == peer ? Color.accentColor.opacity(0.11) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(selected == peer ? .isSelected : [])
                            .help("查看 " + peer.rawValue + " 的通道与趋势")
                    }
                }
            }
            Panel {
                let flow = selected.flow(snapshot)
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Header(selected.rawValue + " ↔ G1", selected.symbol)
                        Text("最近 60 秒").foregroundStyle(.secondary)
                        Spacer()
                        Label("发往 G1", systemImage: "arrow.up.right").foregroundStyle(.blue)
                        Label("来自 G1", systemImage: "arrow.down.left").foregroundStyle(.teal)
                    }
                    if flow.history.contains(where: { $0.sum > 0 }) {
                        TrafficChart(values: flow.history).frame(height: 116)
                    } else {
                        VStack(spacing: 7) {
                            Image(systemName: "chart.xyaxis.line").font(.title2)
                            Text(flow.total == nil ? "暂无数据" : "近期无传输记录")
                        }.foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 116)
                    }
                    labels("通道")
                    ForEach(selected.channels, id: \.1) { title, channel in
                        Divider()
                        HStack(spacing: 6) {
                            Text(title).frame(maxWidth: .infinity, alignment: .leading)
                            values(snapshot.flow([channel]))
                        }.padding(.horizontal, 10)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(selected.note)
                Text("速率取最近两个完整秒的均值。缺少新读数时显示「—」。累计值保留至清零或退出，仅统计与 G1 的上述链路。")
            }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.lineLimit(1).minimumScaleFactor(0.78)
    }

    private func labels(_ first: String) -> some View {
        HStack(spacing: 6) {
            Text(first).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(["发往 G1", "来自 G1", "累计发往", "累计来自", "合计"], id: \.self) { title in
                Text(title).frame(width: 93, alignment: .trailing)
            }
        }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10)
    }

    @ViewBuilder private func values(_ flow: TrafficSnapshot.Flow) -> some View {
        Group {
            Text(TrafficText.rate(flow.rate?.toG1)).foregroundStyle(flow.rate == nil ? Color.secondary : .blue)
            Text(TrafficText.rate(flow.rate?.fromG1)).foregroundStyle(flow.rate == nil ? Color.secondary : .teal)
            Text(TrafficText.bytes(flow.total?.toG1))
            Text(TrafficText.bytes(flow.total?.fromG1))
            Text(TrafficText.bytes(flow.total?.sum)).fontWeight(.medium)
        }.monospacedDigit().frame(width: 93, alignment: .trailing)
    }
}

private struct TrafficChart: View {
    let values: [BytePair]
    var body: some View {
        Chart {
            ForEach(values.indices, id: \.self) { i in
                let pair = values[i]
                LineMark(x: .value("秒", i - 59), y: .value("发往 G1", Double(pair.toG1)), series: .value("方向", "上行"))
                    .foregroundStyle(.blue).lineStyle(StrokeStyle(lineWidth: 1.7))
                LineMark(x: .value("秒", i - 59), y: .value("来自 G1", Double(pair.fromG1)), series: .value("方向", "下行"))
                    .foregroundStyle(.teal).lineStyle(StrokeStyle(lineWidth: 1.7))
            }
        }.chartXAxis {
            AxisMarks(values: [-59, -45, -30, -15, 0]) { point in
                AxisGridLine()
                AxisValueLabel {
                    if let second = point.as(Int.self) { Text(second == 0 ? "现在" : "\(second) 秒") }
                }
            }
        }.chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { point in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = point.as(Double.self), bytes >= 0 { Text(TrafficText.rate(Int64(bytes))) }
                }
            }
        }.chartYScale(domain: .automatic(includesZero: true))
    }
}
