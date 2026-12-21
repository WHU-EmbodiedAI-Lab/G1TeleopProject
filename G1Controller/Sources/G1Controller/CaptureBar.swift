import SwiftUI

struct CaptureBar: View {
    @EnvironmentObject var app:Console
    @EnvironmentObject var archive:RecordingLibrary
    @EnvironmentObject var cameras:CameraHub
    var body: some View {
        VStack(spacing:0) {
            if let notice=archive.notice {
                HStack {
                    Image(systemName:"info.circle").foregroundStyle(Color.accentColor)
                    Text(notice).lineLimit(2).help(notice)
                    Spacer()
                    if app.page != .library || app.browsingRobotRecordings {
                        Button("打开资料库") {
                            app.browsingRobotRecordings = false
                            app.page = .library
                        }.buttonStyle(.link)
                    }
                    Button { archive.notice=nil } label: { Image(systemName:"xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭提示")
                }.font(.callout).padding(.horizontal,16).padding(.vertical,7)
                    .background(Color.accentColor.opacity(0.08))
            }
            TimelineView(.periodic(from:.now,by:0.1)) { _ in
                HStack(spacing:10) {
                    if archive.recording {
                        StatusDot(LibraryTime.string(archive.elapsed),.red).monospacedDigit()
                    } else if archive.importing {
                        ProgressView().controlSize(.small)
                        Text("正在导入…")
                    } else {
                        Label(app.simulated ? "模拟录制" : "本机录制",systemImage:"externaldrive")
                            .foregroundStyle(app.simulated ? Color.orange : Color.primary)
                    }
                    Divider().frame(height:14)
                    let point=app.livePoint(at: ProcessInfo.processInfo.systemUptime)
                    let frontLive = cameras.frontLive
                    if archive.recordingSensorsOnly {
                        Text("仅传感器").foregroundStyle(.secondary)
                    } else {
                        StatusDot(frontLive ? "前向在线" : "前向未连接", frontLive ? .green : .secondary)
                    }
                    StatusDot("关节 \(point?.joints?.count ?? 0)/29",point?.joints != nil ? .green : .secondary)
                    let motors=(point?.handLeft?.count ?? 0) + (point?.handRight?.count ?? 0)
                    StatusDot("手指 \(motors)/12",motors==12 ? .green : .secondary)
                        .help("左右手各 6 路电机位置，与触觉分开保存。")
                    let touches=[point?.touchLeft,point?.touchRight].compactMap { $0 }.flatMap { $0.compactMap { $0 } }.count
                    let timeouts=point?.touchTimeoutCount ?? 0
                    let references=point?.touchReferenceCount ?? 0
                    let faults=(point?.touchFaultCount ?? 0) - timeouts
                    let empty=point?.hasTouchStatus == true ? "触觉仅状态" : "触觉无数据"
                    let touchText = faults > 0 ? "触觉 \(faults) 指异常" :
                        (timeouts > 0 ? "触觉 \(touches) 有效 · \(timeouts) 持续触发" : (touches==0 ? empty : "触觉 \(touches)/10"))
                    StatusDot(touchText, faults+timeouts>0 ? .orange : (touches==10 ? .green : .secondary))
                        .help("有效 \(touches)/10，持续触发 \(timeouts) 指（其中 \(references) 指有参考值），其他异常 \(faults) 指。参考值单独录制。")
                    Spacer(minLength:0)
                    if archive.recording {
                        Button {
                            Task { await archive.finish() }
                        } label: {
                            Label(archive.saving ? "保存中…" : "结束录制",systemImage:"stop.circle.fill")
                        }.disabled(archive.saving)
                    } else if !app.monitoring {
                        Button("连接设备") { app.page = .links }
                    } else if app.page == .hands {
                        Button("仅录传感器") { archive.start(app,cameras,includeVideo:false) }
                            .disabled(app.restartInProgress || app.snapshot?.ready != true || point?.joints == nil)
                            .help("保存关节、双手和可用触觉，不保存相机画面。")
                        if app.simulated || frontLive {
                            Button("同步录制") { archive.start(app,cameras) }
                                .buttonStyle(.borderedProminent)
                                .disabled(app.restartInProgress || app.snapshot?.ready != true || point?.joints == nil)
                                .help("同时保存前向广角画面、关节、双手和可用触觉。")
                        } else {
                            Button("连接相机") { app.page = .cameras }
                        }
                    } else if !app.simulated && !frontLive && app.page != .cameras {
                        Button("连接相机") { app.page = .cameras }
                    } else {
                        Button { archive.start(app,cameras) } label: {
                            Label("开始录制",systemImage:"record.circle")
                        }.buttonStyle(.borderedProminent)
                            .disabled(app.restartInProgress || app.snapshot?.ready != true || point?.joints == nil || (!app.simulated && !frontLive))
                    }
                }.font(.callout).lineLimit(1).controlSize(.regular)
                    .padding(.horizontal,16).frame(height:44)
            }
            Divider()
        }
        .task { await app.monitorHands() }
    }
}
