import SwiftUI
import Carbon.HIToolbox

@MainActor final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var console: Console?
    weak var library: RecordingLibrary?
    var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var spaceMonitor: Any?
    func attach(_ app: Console) {
        console = app
        if spaceMonitor == nil {
            spaceMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                let consume = MainActor.assumeIsolated {
                    guard let console = self?.console, NSApp.isActive else { return false }
                    let editor = (event.window ?? NSApp.keyWindow)?.firstResponder as? NSText
                    return console.handleStopKey(event, editing: editor?.isEditable == true) == nil
                }
                return consume ? nil : event
            }
            if spaceMonitor != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(cancelSpaceStop),
                    name: NSWindow.didResignKeyNotification, object: nil)
            }
        }
        app.spaceStopActive = spaceMonitor != nil
        guard hotkey == nil else { return }
        var event = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        if handler == nil {
            guard InstallEventHandler(GetApplicationEventTarget(),{ _, event, ptr in
                guard let event, let ptr else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                    nil,MemoryLayout<EventHotKeyID>.size,nil,&id) == noErr,
                    id.signature == 0x47314354 && id.id == 1 else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<ApplicationDelegate>.fromOpaque(ptr).takeUnretainedValue()
                Task { @MainActor in delegate.console?.stop() }
                return noErr
            },1,&event,Unmanaged.passUnretained(self).toOpaque(),&handler) == noErr else { return }
        }
        let keyID = EventHotKeyID(signature:0x47314354,id:1)
        app.hotKeyActive = RegisterEventHotKey(UInt32(kVK_ANSI_Period),UInt32(controlKey|optionKey|cmdKey),
                                               keyID,GetApplicationEventTarget(),0,&hotkey) == noErr
    }
    @objc private func cancelSpaceStop(_ notification: Notification) { console?.cancelSpaceStop() }
    func applicationWillResignActive(_ notification: Notification) { cancelSpaceStop(notification) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let library, library.recording {
            Task {
                if !library.saving { await library.finish() }
                while library.saving { try? await Task.sleep(for:.milliseconds(50)) }
                let next = self.applicationShouldTerminate(sender)
                if next != .terminateLater { sender.reply(toApplicationShouldTerminate: next == .terminateNow) }
            }
            return .terminateLater
        }
        guard let c=console, c.requiresExitConfirmation else { console?.endSession(); return .terminateNow }
        let alert = NSAlert()
        alert.messageText = c.awaitingStop ? "急停尚未确认，仍要退出吗？" : "机器人仍在接管中，仍要退出吗？"
        alert.informativeText = c.exitWarning
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"断开并退出")
        // Keep the main actor available for a pending stop response.
        // The console window may already be closed when quitting from the menu.
        let existing = sender.mainWindow ?? sender.windows.first(where: \.canBecomeMain)
        let window = existing ?? NSWindow(contentRect:NSRect(x:0,y:0,width:420,height:1),
                                          styleMask:[.titled],backing:.buffered,defer:false)
        if existing == nil { window.title = "G1 Controller"; window.center() }
        window.makeKeyAndOrderFront(nil)
        sender.activate(ignoringOtherApps:true)
        alert.beginSheetModal(for:window) { response in
            if existing == nil { window.orderOut(nil) }
            let quit = response == .alertSecondButtonReturn
            if quit { c.endSession() }
            sender.reply(toApplicationShouldTerminate:quit)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let spaceMonitor { NSEvent.removeMonitor(spaceMonitor) }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
    }
}

@main struct G1Application: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) var delegate
    @StateObject private var app = Console()
    @StateObject private var archive = RecordingLibrary()
    @StateObject private var cameras = CameraHub()
    var body: some Scene {
        Window("G1 Controller",id:"console") {
            ContentView().environmentObject(app).environmentObject(archive).environmentObject(cameras)
                .frame(minWidth:985,minHeight:670)
                .onAppear {
                    delegate.attach(app)
                    delegate.library=archive
                    if !cameras.running { cameras.host=app.host }
                }
        }.defaultSize(width:1160,height:780)
        .commands {
            SidebarCommands()
            CommandMenu("机器人") {
                Button("急停并保持") { app.stop() }.keyboardShortcut(".",modifiers:.command)
                    .disabled(!app.monitoring)
                Button("重启 PC2 服务…") { app.requestServiceRestart() }
                    .disabled(!app.canRequestServiceRestart)
                Divider()
                Button(Page.manual.rawValue) { app.page = .manual }.keyboardShortcut("j", modifiers: .command)
                Button(Page.chat.rawValue) { app.page = .chat }.keyboardShortcut("d", modifiers: [.command, .shift])
                ForEach(Array(Page.allCases.prefix(10).enumerated()),id:\.offset) { idx,p in
                    Button(p.rawValue) { app.page = p }
                        .keyboardShortcut(KeyEquivalent(Character("\((idx + 1) % 10)")))
                }
            }
        }
        MenuBarExtra {
            MenuContent().environmentObject(app).environmentObject(archive)
        } label: {
            Image(systemName:app.awaitingStop || app.snapshot?.locked == true ? "stop.circle.fill" : "figure.stand")
                .accessibilityLabel("G1 Controller")
        }
    }
}
struct MenuContent: View {
    @EnvironmentObject var app: Console
    @EnvironmentObject var archive: RecordingLibrary
    @Environment(\.openWindow) var open
    var body: some View {
        Text("G1 · " + app.linkTitle)
        if let s = app.snapshot {
            Text("双臂状态 · " + app.armActivity)
            if let value=s.battery { Text(String(format:"G1 电量 %.0f%%",value)) }
            if let v=s.headsetLevel { Text("Vision Pro 电量 \(v)%" + (s.headsetCharging ? " · 充电中" : "")) }
            else { Text("Vision Pro 电量未知") }
        }
        Button("急停并保持",systemImage:"stop.fill") { app.stop() }.disabled(!app.monitoring)
        Button("重启 PC2 服务…", systemImage: "arrow.clockwise.circle") {
            open(id: "console")
            NSApp.activate(ignoringOtherApps: true)
            app.requestServiceRestart()
        }.disabled(!app.canRequestServiceRestart)
        Divider()
        if archive.recording {
            Button("结束录制并保存") { Task { await archive.finish() } }.disabled(archive.saving)
        }
        Button("显示控制台") {
            open(id:"console")
            NSApp.activate(ignoringOtherApps:true)
        }
        Button("退出 G1 Controller") { NSApp.terminate(nil) }
    }
}
private struct RecordingContext: Equatable {
    let linkID: UUID?
    let runtime: Int?
    let browsing: Bool
}

private struct FingerFaultBanner: View {
    @EnvironmentObject private var app: Console
    @ObservedObject var manual: ManualController

    var body: some View {
        if let state = app.snapshot, state.mode == .manual, !state.locked, !app.awaitingStop,
           manual.connected, let s = manual.status, s.runtimeId == state.validRuntime,
           Int(exactly: s.epoch) == state.epoch, let warning = s.fingerWarning {
            Label {
                Text(warning).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 9)
            .background(Color.orange.opacity(0.14))
        }
    }
}

private struct ManualSessionBanner: View {
    @EnvironmentObject var app: Console
    @ObservedObject var manual: ManualController
    private var text: String {
        guard let s = manual.status, s.runtimeId == app.snapshot?.validRuntime,
              Int(exactly: s.epoch) == app.snapshot?.epoch else { return "等待手动控制状态" }
        if let note = s.releaseNote { return note }
        if s.switching { return "控制权交接中" }
        if s.visionFollowing == true { return "上肢正在跟随 Vision Pro" }
        if s.deepSeekBusy { return s.deepSeekNotice }
        if manual.externalOwner { return "外部会话正在控制机器人" }
        guard manual.owns(s), s.ready else { return "正在核对手动接管状态" }
        if s.modelPositioning == true { return "手动接管中 · 正在摆位" }
        if s.moving { return "手动接管中 · 机器人正在移动" }
        if s.vlaEnabled == true || manual.releasingVla { return "手动接管中 · 正在确认 VLA 停止" }
        if s.mode == "sport" { return "全身运动控制 · 原厂步态" }
        if s.mode == "full" { return "全身控制已接管 · 无步态平衡" }
        return s.waistHold == true ? "移动 + 上肢仍在接管 · 腰部持位" : "手动控制仍在接管"
    }
    var body: some View {
        HStack(spacing: 10) {
            Label(text, systemImage: "hand.raised.fill")
            Spacer()
            Button("查看手动控制") { app.page = .manual }.buttonStyle(.link)
        }
        .font(.callout).padding(.horizontal, 18).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.09))
    }
}

// An inline confirmation leaves the emergency stop and its shortcuts usable.
private struct ServiceRestartBanner: View {
    @EnvironmentObject var app: Console

    var body: some View {
        if let confirmation = app.restartConfirmation {
            HStack(spacing: 12) {
                Label("重启 PC2 服务将停止运动和机载录制，中断持位与图传，机器人可能跌倒或落臂。请确认整机和双臂已有独立支撑，周围人员已撤离。",
                      systemImage: "exclamationmark.triangle.fill")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("取消") { app.cancelServiceRestart() }
                Button("已支撑并清场，重启", role: .destructive) {
                    Task { await app.confirmServiceRestart(confirmation) }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 10).background(.orange.opacity(0.15))
        } else if let notice = app.restartNotice {
            HStack {
                Label(notice, systemImage: "arrow.clockwise.circle")
                Spacer()
                if app.restartInProgress {
                    ProgressView().controlSize(.small)
                } else {
                    Button { app.dismissRestartNotice() } label: {
                        Label("关闭重启提示", systemImage: "xmark.circle").labelStyle(.iconOnly)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 8).background(.orange.opacity(0.1))
        }
    }
}

struct ContentView: View {
    @StateObject private var recordingSync = RobotRecordingSync()
    @StateObject private var conversation = ChatModel()
    private var recordingContext: RecordingContext {
        RecordingContext(linkID: app.snapshot?.recorder == nil ? nil : app.recordingLink?.connectionID,
                         runtime: app.snapshot?.validRuntime,
                         browsing: app.page == .library && app.browsingRobotRecordings)
    }
    @EnvironmentObject var cameras: CameraHub
    @EnvironmentObject var archive: RecordingLibrary
    @EnvironmentObject var app: Console
    var body: some View {
        NavigationSplitView {
            List(selection:$app.page) {
                Section("机器人") {
                    ForEach([Page.dashboard,.manual,.chat,.joints,.hands,.vlaTasks]) { p in Label(p.rawValue,systemImage:p.icon).tag(p) }
                }
                Section("采集") {
                    ForEach([Page.cameras,.calibration,.library]) { p in Label(p.rawValue,systemImage:p.icon).tag(p) }
                }
                Section("管理") {
                    ForEach([Page.traffic,.links,.log]) { p in Label(p.rawValue,systemImage:p.icon).tag(p) }
                }
            }.listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min:188,ideal:214,max:256)
                .safeAreaInset(edge:.bottom, spacing:0) {
                    TelemetryPanel()
                }
        } detail: {
            VStack(spacing:0) {
                if app.awaitingStop || (app.live && app.snapshot == nil && app.issue != nil) {
                    banner(app.awaitingStop ? "急停未确认，正在重试。请使用现场独立保护。" : "通信中断，无法确认控制状态。",color:.red)
                } else if let state = app.snapshot, state.locked {
                    let message = state.stopAcknowledgement ??
                        (state.reason == "maintenance_lock" ? "机载维护中" : "机载已停止接收动作")
                    if let stop = app.resumeConfirmation {
                        resumePrompt(stop)
                    } else {
                        let note = app.resumeIssue ?? (state.stopAcknowledgement != nil ? app.resumeBlocker : nil)
                        banner(message + " · " + (note ?? app.armActivity),color:.red)
                    }
                } else if let state = app.snapshot, state.isReturning {
                    Label(state.armActivity,systemImage:"arrow.uturn.backward.circle")
                        .fontWeight(.medium).frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,18).padding(.vertical,9).background(Color.orange.opacity(0.12))
                }
                if app.snapshot?.headFollow == true && !app.awaitingStop {
                    HStack {
                        Label("Vision Pro 正在控制移动与转向", systemImage: "visionpro")
                        Spacer()
                        Button("急停  ⌘ .") { app.stop() }.buttonStyle(.borderedProminent).tint(.red)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 8).background(.orange.opacity(0.14))
                }
                ServiceRestartBanner()
                FingerFaultBanner(manual: app.manual)
                if let issue=app.issue {
                    banner(issue,color:.orange)
                }
                if let note = app.liveNotice {
                    Text(note).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18).padding(.vertical, 7).background(Color.accentColor.opacity(0.09))
                }
                if let request = app.exitControl {
                    HStack(spacing: 12) {
                        Label(request.external ? "退出会终止外部控制，手臂可能下落。请确认已有支撑并已清场。" :
                            app.manual.status?.smoothExitSupported == true && app.manual.status?.lowLevel == false
                            ? "双臂将缓慢回到接管前的姿态，再逐步交还原厂控制。请确认双手空载、已有支撑且回程路径畅通。"
                            : "退出会交还控制权，手臂可能下落。请确认已有支撑并已清场。",
                            systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("取消") { app.exitControl = nil }
                        Button("确认退出接管", role: .destructive) { app.confirmManualExit() }
                    }.padding(.horizontal, 18).padding(.vertical, 10).background(Color.orange.opacity(0.1))
                } else if (!(app.page ?? .dashboard).hostsManualControl ||
                           ((app.page ?? .dashboard) == .dashboard && app.manual.status?.releaseNote != nil)),
                          app.snapshot?.mode == .manual, !app.awaitingStop {
                    ManualSessionBanner(manual: app.manual)
                }
                if app.page == .cameras || (app.page == .library && !app.browsingRobotRecordings)
                    || app.page == .hands || archive.recording { CaptureBar() }
                if (app.page == .dashboard || app.page == .library) && !recordingContext.browsing && recordingSync.activeID != nil {
                    RobotRecordingSyncStatus(sync: recordingSync)
                }
                switch app.page ?? .dashboard {
                case .dashboard: Dashboard()
                case .manual: ManualControlPanel(manual: app.manual)
                case .chat: ChatPanel(chat: conversation, host: app.chatHost)
                case .joints: JointList(joints: app.snapshot?.joints)
                case .hands: HandPanel()
                case .vlaTasks: VlaTasksPanel()
                case .cameras: CameraPanel()
                case .calibration: CameraCalibrationPanel()
                case .library: RecordingBrowser(sync: recordingSync)
                case .links: Connections()
                case .log: EventLog()
                case .traffic: TrafficPanel(demo: app.preview, simulation: app.simulated)
                }
            }
            .background(Color(nsColor:.windowBackgroundColor))
            .safeAreaInset(edge: .bottom) {
                if app.monitoring { BottomLogBar() }
            }
            .navigationTitle(app.page?.rawValue ?? "概览")
            .toolbar {
                ToolbarItem(placement:.primaryAction) {
                    Button { app.page = .links } label: {
                        StatusDot(app.linkTitle,app.awaitingStop ? .red : app.simulated ? .orange : app.online ? .green : .secondary)
                    }.help("管理连接")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { app.requestServiceRestart() } label: {
                        Label("重启 PC2 服务…", systemImage: "arrow.clockwise.circle").labelStyle(.iconOnly)
                    }
                    .disabled(!app.canRequestServiceRestart)
                    .help("重启 PC2 服务，运动、机载录制、持位与图传将中断")
                }
                if app.snapshot?.locked == true && !app.simulated {
                    ToolbarItem(placement:.primaryAction) {
                        Button { app.requestResume() } label: {
                            Label(app.resuming ? "解除中…" : "解除急停", systemImage: "lock.open")
                                .labelStyle(.titleAndIcon)
                        }
                        .disabled(app.resumeBlocker != nil || app.resumeConfirmation != nil)
                        .help(app.resumeBlocker ?? "解除本次软件急停并恢复待命，之前的动作不会继续。")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    let recording = app.snapshot?.recorder?.recording == true
                    Button { Task { await app.toggleOnboardRecording() } } label: {
                        Label(recording ? "停止录制" : "录制数据",
                              systemImage: recording ? "stop.circle.fill" : "record.circle")
                            .labelStyle(.titleAndIcon).foregroundStyle(recording ? Color.red : .primary)
                    }
                    .help("与概览和 Vision Pro 共用机载录制")
                    .disabled(!app.canToggleRecording)
                }
                ToolbarItem(placement: .primaryAction) {
                    let saving = app.livePending || app.snapshot?.recorder?.liveFlushing == true
                    let seconds = Int(min(30, max(0, app.snapshot?.recorder?.bufferSeconds ?? 0)).rounded())
                    Button { Task { await app.saveRecentRecording() } } label: {
                        Label(saving ? "保存中…" : "30sLive保存", systemImage: "gobackward.30")
                            .labelStyle(.titleAndIcon)
                    }
                    .help("将过去最多 30 秒保存到机器人资料库。当前缓存约 \(seconds) 秒，不中断普通录制。")
                    .disabled(!app.canSaveLive)
                }
                ToolbarItem(placement:.primaryAction) {
                    Button { app.stop() } label: {
                        Label("急停",systemImage:"stop.fill").labelStyle(.titleAndIcon)
                            .foregroundStyle(Color.red).fontWeight(.semibold)
                    }.disabled(!app.monitoring).help(app.spaceStopActive
                        ? "软件急停 · 前台 0.5 秒内连按两次空格，或按 ⌘ ." : "软件急停 · ⌘ .")
                }
            }
        }
        .onChange(of: app.page ?? .dashboard, initial: true) { previous, current in
            app.exitControl = nil
            if !current.hostsManualControl { app.leaveControlPage() }
            app.manual.showPage(current, from: previous)
        }
        .onChange(of: recordingContext, initial: true) { previous, current in
            guard let link = app.recordingLink, current.linkID == link.connectionID else {
                recordingSync.disconnect()
                return
            }
            if previous.linkID != current.linkID || previous.runtime != current.runtime || !recordingSync.connected {
                recordingSync.connect { action, body in
                    try await link.recordingData(action, body: body)
                }
            }
            if current.browsing { recordingSync.refresh(archive: archive) }
        }
        .onDisappear {
            app.leaveControlPage()
            app.manual.disappear()
            recordingSync.disconnect()
            if app.resumeConfirmation != nil { app.cancelResume() }
            app.cancelServiceRestart()
        }
        .onChange(of:app.host) { _, host in
            if !cameras.running { cameras.host=host }
        }
        .onChange(of:app.monitoring) { _, active in
            if !active {
                Task {
                    if archive.recording { await archive.finish("连接已断开，录制已停止。") }
                    if cameras.simulated { cameras.stop() }
                }
            }
        }
        .onChange(of:app.simulated) { _, simulation in
            guard cameras.running, cameras.simulated != simulation else { return }
            Task {
                if archive.recording { await archive.finish("数据源改变，录制已停止。") }
                if cameras.simulated != app.simulated { cameras.stop() }
            }
        }
        .alert(app.awaitingStop ? "急停尚未确认，仍要断开？" : "机器人仍在接管中，仍要断开？",isPresented:$app.showDisconnect) {
            Button("取消",role:.cancel) {}
            Button("断开连接",role:.destructive) { app.endSession() }
        } message: { Text(app.exitWarning) }
    }
    private func banner(_ text:String,color:Color) -> some View {
        Label(text,systemImage:"exclamationmark.triangle.fill").frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,18).padding(.vertical,9).background(color.opacity(0.11))
    }

    // Keep the priority stop and its shortcuts available during confirmation.
    private func resumePrompt(_ stop: StopToResume) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("确认现场安全，解除本次软件急停？").fontWeight(.semibold)
                Text("仅恢复待命，不会继续移动、跟随或执行 VLA。硬件急停需在现场解除。")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("取消") { app.cancelResume() }
            Button("确认解除急停") { app.confirmResume(stop) }
                .disabled(app.resumeBlocker != nil)
        }
        .padding(.horizontal, 18).padding(.vertical, 9).background(Color.orange.opacity(0.11))
    }
}
