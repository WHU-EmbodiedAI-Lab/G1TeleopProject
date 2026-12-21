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
        alert.messageText = "急停尚未确认，仍要退出吗？"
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
                Divider()
                ForEach(Array(Page.allCases.enumerated()),id:\.offset) { idx,p in
                    Button(p.rawValue) { app.page = p }.keyboardShortcut(KeyEquivalent(Character("\(idx+1)")))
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

struct ContentView: View {
    @StateObject private var recordingSync = RobotRecordingSync()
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
                    ForEach([Page.dashboard,.joints,.hands]) { p in Label(p.rawValue,systemImage:p.icon).tag(p) }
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
                    banner(message + " · " + app.armActivity,color:.red)
                } else if let state = app.snapshot, state.isReturning {
                    Label(state.armActivity,systemImage:"arrow.uturn.backward.circle")
                        .fontWeight(.medium).frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,18).padding(.vertical,9).background(Color.orange.opacity(0.12))
                }
                if let issue=app.issue {
                    banner(issue,color:.orange)
                }
                if app.page == .cameras || (app.page == .library && !app.browsingRobotRecordings)
                    || app.page == .hands || archive.recording { CaptureBar() }
                if (app.page == .dashboard || app.page == .library) && !recordingContext.browsing && recordingSync.activeID != nil {
                    RobotRecordingSyncStatus(sync: recordingSync)
                }
                switch app.page ?? .dashboard {
                case .dashboard: Dashboard()
                case .joints: JointList(joints: app.snapshot?.joints)
                case .hands: HandPanel()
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
                ToolbarItem(placement:.primaryAction) {
                    Button { app.stop() } label: {
                        Label("急停",systemImage:"stop.fill").labelStyle(.titleAndIcon)
                            .foregroundStyle(Color.red).fontWeight(.semibold)
                    }.disabled(!app.monitoring).help(app.spaceStopActive
                        ? "双臂软件急停 · 前台 0.5 秒内连按两次空格，或按 ⌘ ." : "双臂软件急停 · ⌘ .")
                }
            }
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
        .onDisappear { recordingSync.disconnect() }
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
        .alert("急停尚未确认，仍要断开？",isPresented:$app.showDisconnect) {
            Button("取消",role:.cancel) {}
            Button("断开连接",role:.destructive) { app.endSession() }
        } message: { Text(app.exitWarning) }
    }
    private func banner(_ text:String,color:Color) -> some View {
        Label(text,systemImage:"exclamationmark.triangle.fill").frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,18).padding(.vertical,9).background(color.opacity(0.11))
    }
}
