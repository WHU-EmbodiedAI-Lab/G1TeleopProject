import SwiftUI

/// Collapsible output dock at the bottom of the console. Collapsed it shows
/// only the latest warning; expanded it shows the full VLA log with per-round
/// timestamps and intervals. The expand/collapse button stays in the far
/// bottom-right corner in both states.
struct BottomLogBar: View {
    @EnvironmentObject var app: Console

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if app.logExpanded {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(app.vlaLogLines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(line.time.formatted(date: .omitted, time: .standard))
                                    .foregroundStyle(.secondary)
                                if let interval = line.interval {
                                    Text(String(format: "+%.2fs", interval)).foregroundStyle(.secondary)
                                }
                                Text("[\(line.source)]")
                                    .foregroundStyle(line.source == "robot" ? .teal : .blue)
                                    .fontWeight(.medium)
                                Text(line.text).lineLimit(2)
                                    .textSelection(.enabled)
                            }
                            .font(.system(.caption, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 190)
                HStack {
                    Text("VLA 输出 · 完整记录已保存到本机日志（连接设置中可清理）")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        withAnimation { app.logExpanded = false }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .help("收起输出")
                    .accessibilityLabel("收起输出")
                }
                .padding(.horizontal, 14).padding(.bottom, 6)
            } else {
                HStack(spacing: 8) {
                    if let warning = app.events.last(where: {
                        $0.warning && Date().timeIntervalSince($0.time) < 10
                    }) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(warning.text).lineLimit(1)
                    } else if let last = app.vlaLogLines.first {
                        Text(last.text).lineLimit(1).foregroundStyle(.secondary)
                    } else {
                        Text("暂无输出").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        withAnimation { app.logExpanded = true }
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .help("展开完整输出")
                    .accessibilityLabel("展开完整输出")
                }
                .padding(.horizontal, 14)
                .frame(height: 30)
            }
        }
        .background(.background)
    }
}
