import SwiftUI

extension Double {
    var degrees: Double { self * 180 / .pi }
    var angle: String { String(format:"%.1f°",degrees) }
}
struct StatusDot: View {
    let label: String, color: Color
    init(_ label: String, _ color: Color) { self.label = label; self.color = color }
    var body: some View {
        HStack(spacing:6) {
            Circle().fill(color).frame(width:7,height:7)
            Text(label).font(.callout)
        }.lineLimit(1).fixedSize()
    }
}
struct Panel<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content.frame(maxWidth:.infinity,alignment:.leading)
            .padding(18)
            .background(.background,in:RoundedRectangle(cornerRadius:17,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:17,style:.continuous).stroke(.quaternary,lineWidth:0.75))
    }
}
struct Header: View {
    let title: String, icon: String
    init(_ title:String, _ icon:String){ self.title=title; self.icon=icon }
    var body: some View {
        Label(title,systemImage:icon).font(.headline).labelStyle(.titleAndIcon)
    }
}
struct Dashboard: View {
    @EnvironmentObject var app: Console
    @EnvironmentObject var cameras: CameraHub
    @State private var focus = "全身"
    @State private var reset = 0
    @Environment(\.colorScheme) var scheme
    var state: Snapshot? { app.snapshot }
    var body: some View {
        GeometryReader { geo in
            HStack(spacing:16) {
                VSplitView {
                    ZStack {
                        RoundedRectangle(cornerRadius:20)
                            .fill(LinearGradient(colors:scheme == .dark ? [Color(red:0.12,green:0.16,blue:0.21),Color(red:0.14,green:0.15,blue:0.17)] :
                                [Color(red:0.94,green:0.965,blue:0.99),Color(red:0.86,green:0.905,blue:0.965)],
                                startPoint:.topLeading,endPoint:.bottomTrailing))
                        VStack(spacing:0) {
                            HStack {
                                VStack(alignment:.leading,spacing:3) {
                                    Text("Unitree G1").font(.title2.weight(.semibold))
                                    Text(state?.joints == nil ? "参考模型 · 无实时姿态" : (app.simulated ? "模拟姿态 · 29 轴" : "实测姿态 · 29 轴"))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button { reset += 1 } label: { Image(systemName:"viewfinder").frame(width:21,height:23) }
                                    .buttonStyle(.bordered).buttonBorderShape(.circle)
                                    .help("复位视角").accessibilityLabel("复位视角")
                            }.padding(.horizontal,20).padding(.top,18)
                            RobotView(q:state?.joints ?? Snapshot.neutral, rpy:state?.rpy ?? [0,0,0],
                                      fingers: state.flatMap { s in
                                          guard let l = s.handLeft, let r = s.handRight,
                                                l.count == 6 && r.count == 6 else { return nil }
                                          return l + r
                                      },
                                      focus:focus,reset:reset)
                                .help("双指轻滑旋转，捏合缩放，也可使用鼠标拖动")
                                .accessibilityLabel("G1 姿态，双指滑动旋转视角")
                            Text("双指滑动旋转 · 捏合缩放").font(.caption).foregroundStyle(.secondary).padding(.bottom,8)
                            Picker("视角",selection:$focus) {
                                Text("全身").tag("全身")
                                Text("上半身").tag("上半身")
                            }.labelsHidden().pickerStyle(.segmented).frame(width:165).padding(.bottom,18)
                            Divider().padding(.horizontal,18)
                            HStack(spacing:0) {
                                ForEach(0..<3,id:\.self) { i in
                                    VStack(spacing:5) {
                                        Text(["横滚","俯仰","偏航"][i]).font(.callout).foregroundStyle(.secondary)
                                        Text(state?.rpy?[i].angle ?? "—").font(.title3.weight(.medium)).monospacedDigit()
                                    }.frame(maxWidth:.infinity)
                                    if i != 2 { Divider().frame(height:30) }
                                }
                            }.padding(.vertical,15)
                        }
                    }.clipShape(RoundedRectangle(cornerRadius:20))
                        .frame(minHeight: 300, idealHeight: 470, maxHeight: .infinity)
                    // The front preview lives in its own panel below the
                    // model; drag the splitter to redistribute the height.
                    CameraTile(feed: cameras.front)
                        .padding(10)
                        .frame(minHeight: 150, idealHeight: 210, maxHeight: .infinity)
                }
                ScrollView {
                    VStack(spacing:13) {
                        if !app.monitoring {
                            // Fixed-size panel: connecting feedback must never
                            // move the buttons or resize the panel.
                            Panel {
                                VStack(alignment:.leading,spacing:12) {
                                    Text("连接到控制桥").font(.headline)
                                    HStack(spacing:7) {
                                        StatusDot(app.linkTitle,
                                                  app.awaitingStop ? .red : app.simulated ? .orange : app.online ? .green : .secondary)
                                        Text("G1 · "+app.host).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    HStack {
                                        if app.connecting {
                                            Button("取消连接") { app.endSession() }
                                        } else {
                                            Button("连接") { app.connect() }.buttonStyle(.borderedProminent).disabled(!app.canConnect)
                                            Button("设置…") { app.page = .links }
                                        }
                                    }
                                }
                                .frame(minHeight: 118, maxHeight: 118)
                            }
                        }
                        OnboardRecordPanel()
                        if app.monitoring { N17Panel() }
                        ArmPanel()
                        if app.monitoring, app.preview || !app.simulated { TrafficSummary() }
                    }.padding(1)
                }.scrollIndicators(.hidden).frame(width:min(426,max(347,geo.size.width*0.46)))
            }
        }.padding(20)
            .task(id: "\(app.monitoring)-\(app.online)") {
                // The dashboard embeds the front preview. Connect it fully
                // automatically: wait until the bridge delivers its first
                // status, read the local pairing once, then open the camera.
                if app.live && !app.simulated && cameras.simulated && !cameras.recording { cameras.stop() }
                guard app.monitoring, !cameras.running, !cameras.simulated else { return }
                for _ in 0..<40 {
                    if CameraHub.allowsReal(app) { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard CameraHub.allowsReal(app) else { return }
                if !cameras.paired { await cameras.findLocalPairing() }
                guard cameras.paired else { return }
                cameras.startReal(app)
            }
            .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
                // Reconnect a lost preview automatically while the bridge is live.
                guard app.monitoring, CameraHub.allowsReal(app), cameras.running,
                      case .failed = cameras.front.state else { return }
                cameras.retry(app: app)
            }
    }
}

// Keep the stop affordance visible even while another app has keyboard focus.
private struct EmergencyStopStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? Color(red:0.82,green:0.12,blue:0.15) : Color.secondary.opacity(0.12),in:Capsule())
            .brightness(configuration.isPressed ? -0.12 : 0)
    }
}

private struct ArmPanel: View {
    @EnvironmentObject var app: Console
    private var state: Snapshot? { app.snapshot }
    private var activityColor: Color {
        guard let s=state else { return .secondary }
        if app.awaitingStop || s.locked || !s.ready || s.reason == "return_timeout" { return .red }
        if s.isReturning || s.trackingHold == true || s.trackingRecovery == true { return .orange }
        if s.visionFollowing || s.apiOnline { return .accentColor }
        return s.holdConfirmed ? .green : .secondary
    }

    var body: some View {
        Panel {
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Header("双臂状态","figure.stand")
                    Spacer()
                    StatusDot(app.armActivity, activityColor)
                }
                if let s=state, s.ready, let error=s.holdErrorRad, s.active != false {
                    LabeledContent("最大持位误差",value:error.angle)
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(app.awaitingStop ? "正在等待机载急停回执。" : state?.authorityHint ?? app.roleHint)
                    .font(.callout).foregroundStyle(state?.reason == "return_timeout" ? Color.red : .secondary)
                    .fixedSize(horizontal:false,vertical:true)
                VStack(spacing:7) {
                    Button { app.stop() } label: {
                        HStack(spacing:10) {
                            Label(app.awaitingStop ? "急停待确认" : "急停并保持",systemImage:"stop.fill")
                                .font(.headline)
                            if app.spaceStopActive && !app.awaitingStop && app.monitoring {
                                Text("连按两次空格").font(.callout)
                                    .padding(.horizontal,7).padding(.vertical,2)
                                    .background(.white.opacity(0.18),in:RoundedRectangle(cornerRadius:5))
                            }
                        }
                        .frame(maxWidth:.infinity,minHeight:42)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(EmergencyStopStyle())
                    .disabled(!app.monitoring || app.awaitingStop)
                    .accessibilityLabel(app.awaitingStop ? "急停待确认" : "急停并保持")
                    Text("软件持位仅限双臂，无法替代硬件急停。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct OnboardRecordPanel: View {
    @EnvironmentObject var app: Console
    private var recorder: OnboardRecorder? { app.snapshot?.recorder }
    private var recording: Bool { recorder?.recording == true }
    private var canToggle: Bool {
        app.recordingLink != nil && app.snapshot?.validRuntime != nil && recorder != nil &&
        !app.awaitingStop && !app.updatingRecorder && recorder?.flushing != true &&
        (recording || recorder?.converting != true)
    }

    var body: some View {
        Panel {
            VStack(alignment:.leading, spacing:9) {
                HStack {
                    Header("机载录制","externaldrive")
                    Spacer()
                    Button { Task { await app.toggleOnboardRecording() } } label: {
                        Label(recording ? "停止录制" : "数据录制",
                              systemImage: recording ? "stop.fill" : "record.circle")
                            .frame(minWidth:88,minHeight:22)
                    }
                    .buttonStyle(.borderedProminent).tint(recording ? Color.red : Color.accentColor)
                    .disabled(!canToggle)
                    .help("与 Vision Pro 共用机载录制，保存到 PC2")
                }
                Text("29 轴关节 · 双手电机与触觉 · 三路原始视频")
                    .font(.callout).foregroundStyle(.secondary)
                if let r = recorder {
                    HStack {
                        StatusDot(r.emergencyFlushing ? "急停保存中" :
                            "急停缓存 \(Int(min(30, max(0, r.bufferSeconds.rounded()))))/30 秒",
                            r.emergencyFlushing ? .orange : .secondary)
                        Spacer()
                        if recording {
                            Text("录制中 · \(r.samples) 帧").foregroundStyle(.red)
                        } else if r.flushing { Text("正在保存…") }
                        else if r.converting == true { Text("正在转换…") }
                    }.font(.callout).monospacedDigit()
                    if let counts = r.bufferCameraFrames, r.bufferSeconds > 2 {
                        let missing = [("front","头部"),("left","左腕"),("right","右腕")]
                            .compactMap { (counts[$0.0] ?? 0) == 0 ? $0.1 : nil }
                        if !missing.isEmpty { Text(missing.joined(separator:"、") + "暂无画面").foregroundStyle(.orange) }
                    }
                    if !r.error.isEmpty || !r.emergencyError.isEmpty || r.bufferDropped > 0 ||
                        r.dropped > 0 || (r.captureErrors ?? 0) > 0 {
                        Text("录制有缺失或写入失败，请核查机载存储和数据源。")
                            .foregroundStyle(.orange).font(.callout)
                            .help([r.error,r.emergencyError].joined(separator:" "))
                    }
                } else {
                    Text(app.online ? "当前服务未提供机载录制。" : "连接后可查看急停缓存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("查看机载录制", systemImage: "arrow.down.to.line.circle") {
                    app.browsingRobotRecordings = true
                    app.page = .library
                }
                .buttonStyle(.link)
                .help("查看机器人上的录制，选择需要下载到本机的记录")
                if let notice = app.recorderNotice { Text(notice).font(.callout).foregroundStyle(.orange) }
            }
        }
    }
}

struct TelemetryPanel: View {
    @EnvironmentObject var app: Console
    private var state: Snapshot? { app.snapshot }
    var body: some View {
        VStack(alignment:.leading, spacing:9) {
            Divider().padding(.bottom,3)
            HStack {
                Text("设备状态").font(.headline)
                Spacer()
                if let age = state?.feedbackAgeMs, state?.ready == true {
                    Text("\(Int(min(age,99999))) ms").monospacedDigit()
                        .font(.caption).foregroundStyle(.secondary).help("距最近一次关节反馈")
                }
            }
            powerRow("G1",state?.battery)
            powerRow("Vision Pro",state?.headsetLevel.map(Double.init),charging:state?.headsetCharging == true)
            Divider()
            HStack { Text("Mac"); Spacer(); StatusDot(app.roleTitle,app.awaitingStop ? .red : app.online ? .green : .secondary) }
            HStack { Text("Vision Pro"); Spacer(); Self.visionStatus(state) }
            HStack { Text("VLA / API"); Spacer(); Self.apiStatus(state) }
            Text(Build.label).font(.caption2).foregroundStyle(.tertiary).padding(.top,3)
        }
        .font(.callout).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
        .padding(.horizontal,14).padding(.bottom,15)
    }
    private func powerRow(_ title:String, _ value:Double?, charging:Bool = false) -> some View {
        HStack(spacing:6) {
            Text(title).frame(width:62,alignment:.leading)
            if charging { Image(systemName:"bolt.fill").foregroundStyle(.green).accessibilityLabel("充电中") }
            GeometryReader { proxy in
                Capsule().fill(Color.secondary.opacity(0.15))
                Capsule().fill((value ?? 0) <= 20 ? Color.orange : Color.green)
                    .frame(width:proxy.size.width * min(100,max(0,value ?? 0))/100)
            }.frame(height:5)
            Text(value.map{String(format:"%.0f%%",$0)} ?? "未知").monospacedDigit().frame(width:38,alignment:.trailing)
        }.accessibilityElement(children:.combine)
    }
    // The PC2 tracking pulse can remain fresh during a hold. It does not imply motion.
    static func visionStatus(_ state: Snapshot?) -> StatusDot {
        guard let s=state else { return StatusDot("未知",.secondary) }
        if s.trackingHold == true { return StatusDot("跟随暂停",.orange) }
        guard s.visionOnline else { return StatusDot("无追踪",.secondary) }
        if s.visionFollowing && s.trackingRecovery == true { return StatusDot("恢复跟随中",.orange) }
        return StatusDot(s.visionFollowing ? "跟随中" : "追踪在线",.green)
    }
    static func apiStatus(_ state: Snapshot?) -> StatusDot {
        guard let s=state else { return StatusDot("未知",.secondary) }
        if s.locked || s.fatal == true || s.visionFollowing || s.isReturning {
            return StatusDot("未启用",.secondary)
        }
        if s.apiOnline { return StatusDot("接收中",.green) }
        if s.apiAvailable == true { return StatusDot("可接入",.accentColor) }
        let legacy = s.apiAvailable == nil && s.mode == .api
        return StatusDot(legacy ? "等待目标" : "未启用",.secondary)
    }
}
