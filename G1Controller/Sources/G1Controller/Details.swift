import SwiftUI

struct JointList: View {
    @EnvironmentObject var app: Console
    let joints: [Double]?
    @State private var group = 0
    @State private var radians = false
    static let names = ["髋俯仰","髋侧摆","髋旋转","膝关节","踝俯仰","踝侧摆"]
    static let arms = ["肩俯仰","肩侧摆","肩旋转","肘关节","腕滚转","腕俯仰","腕偏航"]
    struct JointSection: Identifiable {
        let title: String
        let labels: [String]
        let first: Int
        let group: Int
        var id: String { title }
        var indices: Range<Int> { first..<(first + labels.count) }
    }
    static let sections: [JointSection] = [
        .init(title: "左臂", labels: arms, first: 15, group: 1),
        .init(title: "右臂", labels: arms, first: 22, group: 1),
        .init(title: "腰部", labels: ["腰偏航","腰滚转","腰俯仰"], first: 12, group: 2),
        .init(title: "左腿", labels: names, first: 0, group: 3),
        .init(title: "右腿", labels: names, first: 6, group: 3)
    ]
    var body: some View {
        VStack(spacing:0) {
            HStack {
                Picker("部位",selection:$group) {
                    Text("全部").tag(0)
                    Text("双臂").tag(1)
                    Text("腰部").tag(2)
                    Text("双腿").tag(3)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:300)
                Spacer()
                Picker("单位",selection:$radians) {
                    Text("度").tag(false)
                    Text("弧度").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:111)
            }.padding(18)
            Divider()
            List {
                ForEach(Self.sections) { section in
                    if group == 0 || group == section.group {
                        Section(section.title) {
                            // List flattens its sections. Local row numbers collide across limbs.
                            ForEach(section.indices, id: \.self) { i in
                                let q = joints?.count == 29 ? joints?[i] : nil
                                HStack(spacing:14) {
                                    Text(String(format:"%02d",i)).foregroundStyle(.secondary).font(.system(.callout,design:.monospaced))
                                    Text(section.labels[i - section.first]).frame(width:62,alignment:.leading)
                                    if Part.axes.indices.contains(i), let bounds = Part.axes[i].limits {
                                        let low=bounds[0], high=bounds[1]
                                        Text(format(low)).frame(width:72,alignment:.trailing).foregroundStyle(.secondary)
                                        Gauge(value:min(high,max(low,q ?? 0)),in:low...high) { EmptyView() }
                                            .gaugeStyle(.linearCapacity).opacity(q == nil ? 0.18 : 1)
                                            .tint(q.map{(low...high).contains($0)} == false ? .orange : .accentColor)
                                        Text(format(high)).frame(width:72,alignment:.leading).foregroundStyle(.secondary)
                                    }
                                    Text(q.map(format) ?? "—").fontWeight(.medium).frame(width:86,alignment:.trailing)
                                }.monospacedDigit().padding(.vertical,5)
                            }
                        }
                    }
                }
            }.listStyle(.inset)
            Divider()
            HStack(spacing: 14) {
                Text("SDK 关节序号 0–28 · 刻度为模型行程").foregroundStyle(.secondary)
                Button("查看灵巧手") { app.page = .hands }.buttonStyle(.link)
            }.font(.callout).padding(11)
        }
    }
    private func format(_ v: Double) -> String {
        radians ? String(format:"%.3f",v) : v.angle
    }
}
struct Connections: View {
    @EnvironmentObject var app: Console
    var body: some View {
        Form {
            Section {
                TextField("G1 机器人地址",text:$app.host,prompt:Text("PC2 地址"))
                    .monospaced().disabled(app.monitoring || app.connecting)
                LabeledContent("连接状态") {
                    Text(app.linkTitle)
                    if app.connecting {
                        ProgressView().controlSize(.small)
                        Button("取消") { app.endSession() }
                    } else if app.monitoring {
                        Button(app.requiresExitConfirmation ? "断开连接…" : "断开连接") { app.disconnect() }
                    } else {
                        Button("连接") { app.connect() }.buttonStyle(.borderedProminent)
                            .disabled(!app.canConnect).keyboardShortcut(.defaultAction)
                    }
                }
                DisclosureGroup("高级设置") {
                    TextField("首选本机端口",text:$app.port).disabled(app.monitoring || app.connecting)
                }
            } header: { Text("机载控制桥") }
            footer: {
                Text("连接后可查看机器人状态和发送急停。首次登录时请核对 PC2 指纹。")
            }
            ConnectionCheck()
            Section("急停快捷键") {
                LabeledContent("前台",value:app.spaceStopActive ? "0.5 秒内连按两次空格，或按 ⌘ ." : "⌘ .")
                LabeledContent("全局",value:app.hotKeyActive ? "⌃⌥⌘ ." : "未注册，请使用菜单栏")
            }
            Section("机载反馈") {
                LabeledContent("双臂状态",value:app.armActivity)
                if let s=app.snapshot {
                    if let runtime=s.runtimeReady {
                        LabeledContent("机载程序",value:runtime ? "已就绪" : "尚未就绪")
                    }
                    if let error=s.holdErrorRad, s.ready, s.active != false {
                        LabeledContent("最大持位误差",value:error.angle).monospacedDigit()
                    }
                }
                LabeledContent("机载状态码",value:app.snapshot?.reason ?? "—")
            }
            Section("相机") {
                Button("配置头部广角与左右手腕相机…") { app.page = .calibration }
            }
            Section("VLA 日志管理") {
                LabeledContent("日志目录",value:Console.logsDirectory.path)
                    .textSelection(.enabled)
                LabeledContent("删除") {
                    HStack(spacing: 8) {
                        TextField("天数",value:$logDays,format:.number)
                            .frame(width: 56).multilineTextAlignment(.trailing)
                        Button("删除 \(logDays) 天前") { app.deleteVlaLogs(olderThanDays: logDays) }
                            .disabled(logDays < 1)
                        Button("删除全部") { app.deleteVlaLogs(olderThanDays: nil) }
                    }
                }
            }
        }.formStyle(.grouped)
    }
    @State private var logDays = 7
}
struct EventLog: View {
    @EnvironmentObject var app: Console
    var body: some View {
        List(app.events) { event in
            HStack(alignment:.firstTextBaseline,spacing:14) {
                Image(systemName:event.warning ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(event.warning ? Color.orange : .secondary)
                Text(event.time.formatted(date:.omitted,time:.standard))
                    .monospacedDigit().foregroundStyle(.secondary)
                Text(event.text).textSelection(.enabled)
            }.padding(.vertical,6)
        }.listStyle(.inset)
            .overlay {
                if app.events.isEmpty { ContentUnavailableView("暂无事件",systemImage:"clock",description:Text("连接、跟随和急停事件将显示在此处。")) }
            }
            .safeAreaInset(edge:.bottom) {
                Text("本次运行最近 200 条事件 · 仅保存在内存中").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity).padding(10).background(.bar)
            }
    }
}
