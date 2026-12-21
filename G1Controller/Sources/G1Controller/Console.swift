import SwiftUI
import AppKit
import Darwin

enum Page: String, CaseIterable, Identifiable {
    case dashboard = "概览", joints = "关节角度", cameras = "广角相机", library = "录制资料库", links = "连接设置", log = "事件记录", traffic = "数据传输", hands = "灵巧手"
    case calibration = "相机标定" // Keep the previous ⌘1…8 navigation shortcuts.
    var id: Self { self }
    var icon: String {
        switch self {
        case .dashboard: "square.grid.2x2"
        case .joints: "slider.horizontal.3"
        case .cameras: "video"
        case .calibration: "camera.aperture"
        case .library: "film.stack"
        case .links: "point.3.connected.trianglepath.dotted"
        case .log: "clock.arrow.circlepath"
        case .traffic: "arrow.up.arrow.down"
        case .hands: "hand.raised.fingers.spread"
        }
    }
}
struct Event: Identifiable {
    let id = UUID(), time = Date()
    let text: String
    var warning = false
}

enum N17Side: String, CaseIterable, Identifiable {
    case left, right
    var id: Self { self }
    var title: String { self == .left ? "左手抓放" : "右手抓放" }
}

enum VlaTarget: String, CaseIterable, Identifiable {
    case robot, local
    var id: Self { self }
    var title: String { self == .robot ? "PC2 · LibTorch CUDA" : "本机 Mac" }
}

extension PosePreset {
    var title: String { self == .model ? "模型起始姿态" : "双臂垂放至身体两侧" }

    var completion: String {
        switch self {
        case .model: "已到达模型起始姿态，双手已复位。"
        case .sides: "双臂已垂放在身体两侧。电机仍在持位，断电前请确认独立支撑。"
        }
    }
}

extension Snapshot {
    var incompleteModelReset: Bool { modelResetPending == true || reason == "hand_reset_timeout" }

    var completedPose: String? {
        guard reason == "api_move_done", moving != true, !locked, ready, holdConfirmed else { return nil }
        if movePreset == "model" && incompleteModelReset { return nil }
        return movePreset.flatMap(PosePreset.init(rawValue:))?.completion ?? "双臂已到达摆位目标。"
    }
}

struct VlaLogLine: Identifiable {
    let id = UUID()
    let time: Date
    let interval: TimeInterval?
    let source: String
    let text: String
}

@MainActor final class Console: ObservableObject {
    @Published var page: Page? = .dashboard
    @Published var browsingRobotRecordings = false
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var events = [Event]()
    @Published private(set) var live = false
    @Published private(set) var preview = false
    @Published private(set) var awaitingStop = false
    @Published private(set) var issue: String?
    @Published var hotKeyActive = false
    @Published var spaceStopActive = false
    @Published var n17RequestedSide: N17Side = .right {
        didSet { if n17RequestedSide != oldValue { vlaTiming = nil } }
    }
    @Published var vlaTarget: VlaTarget = {
        if let name = UserDefaults.standard.string(forKey: "vlaTarget"), let saved = VlaTarget(rawValue: name) {
            return saved
        }
        let right = MacVla.modelRoot.path + "right/stage_c.pt"
        return FileManager.default.isExecutableFile(atPath: MacVla.bin.path) &&
            FileManager.default.isReadableFile(atPath: right) ? .local : .robot
    }() {
        didSet {
            if vlaTarget != oldValue {
                UserDefaults.standard.set(vlaTarget.rawValue, forKey: "vlaTarget")
                vlaIssue = nil
                vlaTiming = nil
            }
        }
    }
    @Published private(set) var frontCalibration: FrontCalibration?
    @Published private(set) var calibrationBusy = false
    @Published private(set) var calibrationIssue: String?
    @Published private(set) var calibrationUpdateIssue: String?
    @Published private(set) var n17Side: N17Side?
    @Published private(set) var n17Running = false
    @Published private(set) var n17Lines = [String]()
    @Published private(set) var armActivationPending = false
    @Published private(set) var pc2Memory: (avail: Int64, total: Int64)?
    @Published private(set) var macMemory: (used: Int64, total: Int64)?
    @Published private(set) var localVlaRunning = false
    @Published private(set) var localVlaSide: N17Side?
    @Published private(set) var localVlaLines = [String]()
    @Published private(set) var vlaIssue: String?
    @Published private(set) var vlaTiming: String?
    @Published private var vlaStartTask: Task<Void, Never>?
    var vlaStarting: Bool { vlaStartTask != nil }
    var vlaBusy: Bool { vlaStarting || n17Running || localVlaRunning }
    @Published private(set) var poseConfirmation: PosePreset?
    @Published private(set) var poseIssue: String?
    @Published private var poseTask: Task<Void, Never>?
    var poseMoving: Bool { poseTask != nil || snapshot?.moving == true || snapshot?.reason == "api_move" }
    var canRequestPose: Bool { !vlaBusy && !localVla.running && vlaStartIssue == nil }
    @Published var logExpanded = false
    @Published private(set) var vlaLogLines = [VlaLogLine]()
    private var spaceStop = SpaceStop()
    let localVla = MacVla()
    private var memoryTimer: Task<Void, Never>?
    private var apiLink: (any BridgeSession)?
    private var lastVlaTime: Date?
    static let logsDirectory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                         in: .userDomainMask)[0]
        .appending(path: "G1Controller/Logs", directoryHint: .isDirectory)
    private static let dayFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        return formatter
    }()
    private static let stampFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    func cancelSpaceStop() { spaceStop = SpaceStop() }
    func handleStopKey(_ event: NSEvent, editing: Bool) -> NSEvent? {
        guard monitoring else { return event }
        switch spaceStop.handle(event, editing: editing) {
        case .pass: return event
        case .consume: return nil
        case .stop:
            stop()
            return nil
        }
    }
    // A service restart on PC2 can interrupt recording. This console only observes it.
    var restartInProgress: Bool { snapshot?.restartPending == true }
    @Published var showDisconnect = false
    @Published var port = UserDefaults.standard.string(forKey:"robotForwardPort") ?? "18765"
    @Published var host = UserDefaults.standard.string(forKey:"robotHost") ?? "192.168.123.164"
    @Published private(set) var connecting = false
    private var tunnel:RobotTunnel?
    private var connectionTask:Task<Void,Never>?
    private var session: (any BridgeSession)?
    var recordingLink: RobotLink? { live && !simulated ? session as? RobotLink : nil }
    @Published private(set) var updatingRecorder = false
    @Published private(set) var recorderNotice: String?
    func toggleOnboardRecording() async {
        guard !updatingRecorder, !awaitingStop, let link = recordingLink, let current = snapshot,
              let runtime = current.validRuntime, let recorder = current.recorder,
              !recorder.flushing else { return }
        let start = !recorder.recording
        let g = generation
        let revision = stopRevision
        updatingRecorder = true
        recorderNotice = nil
        defer { if generation == g { updatingRecorder = false } }
        do {
            let started = ProcessInfo.processInfo.systemUptime
            let result = try await link.setRecording(start, runtime: runtime)
            guard generation == g, revision == stopRevision, snapshot?.runtimeId == runtime else { return }
            guard result.recorder?.recording == start else { throw LinkError.invalid }
            accept(result, started: started)
            record(start ? "PC2 已开始机载录制。" : "PC2 已停止录制，保存后可在「录制资料库 → 机器人」选择下载。")
        } catch {
            guard generation == g else { return }
            let notice = "机载录制请求未确认，请核对当前状态。"
            recorderNotice = notice
            record(notice, warning: true)
        }
    }
    private var polling: Task<Void,Never>?
    private var delivery: Task<Void,Never>?
    private var generation = 0
    private var activity: NSObjectProtocol?
    // Status reads crossing either edge of a stop must not overwrite its receipt.
    private var stopRevision = 0
    private var expectsSimulation = false
    private var lastState: Snapshot?
    private var lastResponse = -Double.infinity
    private var freshnessTimer: Task<Void,Never>?
    var online: Bool { snapshot != nil }
    var monitoring: Bool { live || preview }
    var simulated: Bool { preview || snapshot?.simulation == true }
    var requiresExitConfirmation: Bool { live && awaitingStop }
    var exitWarning: String { "急停尚未确认。断开将停止重试，请使用现场独立保护。" }
    var roleTitle: String {
        if connecting { return "正在连接" }
        guard monitoring else { return "未连接" }
        if awaitingStop { return "急停待确认" }
        if online { return "已连接" }
        return issue == nil ? "正在连接" : "连接中断"
    }
    var roleHint: String {
        if awaitingStop { return "正在等待机载端确认急停。" }
        if !monitoring { return "连接后查看实时状态并可请求急停。" }
        guard let s = snapshot else { return "等待机载状态。" }
        if s.locked { return s.authorityHint }
        if s.independentVision { return "Vision Pro 可独立遥操，断开 Mac 不影响跟随。" }
        return "本机仅监测机器人状态和发送急停。"
    }
    var canConnect: Bool {
        guard let p = UInt16(port), p > 0 else { return false }
        return !monitoring && !connecting && RobotTunnel.validHost(host)
    }
    var linkTitle: String {
        if awaitingStop { return roleTitle }
        if preview { return "离线演示" }
        if snapshot?.ready == false { return "已连接 · 反馈过期" }
        return roleTitle
    }
    var armActivity: String { awaitingStop ? "急停待确认" : snapshot?.armActivity ?? "未取得反馈" }
    func record(_ message: String, warning: Bool = false) {
        events.insert(Event(text:message,warning:warning),at:0)
        if events.count > 200 { events.removeLast() }
    }
    // Only the test target supplies offline snapshots, never a connection.
    func showFixture(_ state: Snapshot) {
        guard state.simulation, !monitoring, !connecting else { return }
        preview = true
        issue = nil
        cancelSpaceStop()
        snapshot = state
        page = .dashboard
    }

    // High-rate recording samples never replace a stop receipt or dashboard state.
    private var lastHandRead: (sent: Double, state: Snapshot)?
    private var snapshotAt = -Double.infinity

    func livePoint(at now: Double) -> TapePoint? {
        guard let snapshot else { return nil }
        if preview { return snapshot.point(at: 0) }
        if let read = lastHandRead, read.state.simulation == snapshot.simulation,
           read.state.epoch == snapshot.epoch, read.state.runtimeId == snapshot.runtimeId, read.sent >= snapshotAt {
            return read.state.point(at: 0, elapsedMs: max(0, now - read.sent) * 1000)
        }
        return snapshot.point(at: 0, elapsedMs: max(0, now - snapshotAt) * 1000)
    }

    func monitorHands() async {
        while !Task.isCancelled {
            // Recording already polls faster than this view. Reuse those samples.
            if live, online, !awaitingStop,
               ProcessInfo.processInfo.systemUptime - max(snapshotAt, lastHandRead?.sent ?? -.infinity) >= 0.050 {
                _ = try? await readForRecording()
            }
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        }
    }

    func readForRecording() async throws -> Snapshot {
        if preview, let snapshot { return snapshot }
        guard let session, live else { throw LinkError.invalid }
        let g = generation, revision = stopRevision
        let sent = ProcessInfo.processInfo.systemUptime
        let state = try await session.send(.sample)
        guard g==generation, !Task.isCancelled else { throw CancellationError() }
        if revision == stopRevision, !awaitingStop, sent > (lastHandRead?.sent ?? -.infinity) {
            lastHandRead = (sent, state)
        }
        return state
    }
    func connect() {
        guard canConnect, let p=UInt16(port) else { return }
        connecting=true
        issue=nil
        let bridge=RobotTunnel()
        tunnel=bridge
        bridge.onN17Process={ [weak self] in self?.acceptN17Process($0) }
        bridge.onN17Log={ [weak self] in self?.acceptN17Log($0) }
        bridge.onN17Key={ [weak self] in self?.acceptN17Key($0) }
        bridge.onMemory={ [weak self] in self?.pc2Memory = ($0, $1) }
        bridge.onExit={ [weak self, weak bridge] in
            guard let self, let bridge, self.tunnel === bridge else { return }
            let pending=self.awaitingStop
            self.endSession()
            self.issue=pending ? "SSH 已断开，急停未确认。请使用现场独立保护。" :
                "SSH 已断开，无法确认机载状态。"
            self.record(self.issue!,warning:true)
        }
        localVla.onLog = { [weak self] in self?.acceptLocalVlaLog($0) }
        localVla.onExit = { [weak self] in
            guard let self else { return }
            if self.localVlaRunning {
                self.localVlaRunning = false
                self.localVlaSide = nil
                self.record("本机 VLA 已停止。")
            }
        }
        let target=host
        connectionTask=Task {
            do {
                let forwarded=try RobotTunnel.availablePort(preferred:p)
                if forwarded != p { record("本机端口 \(p) 已占用，本次改用 \(forwarded)。") }
                let key=try await bridge.open(host:target,port:forwarded)
                guard !Task.isCancelled, tunnel === bridge else { return }
                UserDefaults.standard.set(target,forKey:"robotHost")
                connecting=false
                UserDefaults.standard.set(port,forKey:"robotForwardPort")
                beginSession(RobotLink(port:forwarded,token:key,meter:.shared), commandTunnel: bridge)
            } catch {
                guard !Task.isCancelled, tunnel === bridge else { return }
                connecting=false
                tunnel=nil
                bridge.close()
                issue=error.localizedDescription
                record(error.localizedDescription,warning:true)
            }
        }
    }
    func beginSession(_ client: any BridgeSession, expectDemo: Bool = false, commandTunnel: RobotTunnel? = nil,
                      poseAPI: (any BridgeSession)? = nil) {
        guard !monitoring else { return }
        tunnel = commandTunnel
        session = client
        apiLink = poseAPI
        live = true
        issue = nil
        generation += 1
        let g = generation
        cancelSpaceStop()
        expectsSimulation = expectDemo
        activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                         reason:"G1 实时监测与急停")
        startMemoryTimer()
        refreshApiLink()
        record("正在连接机载控制桥。")
        polling = Task { [weak self] in
            while let self, !Task.isCancelled, g == self.generation {
                if !self.awaitingStop {
                    let revision = self.stopRevision
                    let started = ProcessInfo.processInfo.systemUptime
                    do {
                        let state = try await client.send(.status)
                        guard !Task.isCancelled, g == self.generation else { return }
                        if revision == self.stopRevision {
                            guard state.simulation == expectDemo else {
                                self.failConnection(RobotTunnel.Failure.mismatch.localizedDescription)
                                return
                            }
                            self.accept(state, started:started)
                        }
                    } catch {
                        guard !Task.isCancelled, g == self.generation else { return }
                        if revision == self.stopRevision {
                            if self.lastState == nil {
                                self.failConnection((error as? LinkError)?.errorDescription ??
                                    RobotTunnel.Failure.bridgeUnavailable.localizedDescription)
                                return
                            }
                            self.offline(error)
                        }
                    }
                }
                try? await Task.sleep(for:.milliseconds(210))
            }
        }
        freshnessTimer = Task { [weak self] in
            while let self, !Task.isCancelled, g == self.generation {
                do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
                if g == self.generation, self.online,
                   ProcessInfo.processInfo.systemUptime - self.lastResponse > 0.9 {
                    self.offline(LinkError.refused("通信超时"))
                }
            }
        }
    }
    private func failConnection(_ message: String) {
        endSession()
        issue = message
        record(message,warning:true)
    }
    private func offline(_ error: Error) {
        cancelPoseRequest()
        if vlaBusy { stopN17() }
        let message = (error as? LinkError)?.errorDescription ?? "未收到控制桥反馈，请检查服务是否已启动。"
        if snapshot != nil || issue != message { record(message,warning:true) }
        lastHandRead = nil
        snapshot = nil
        issue = message
    }
    private func accept(_ s: Snapshot, started: Double) {
        guard started >= snapshotAt else { return }
        lastResponse = ProcessInfo.processInfo.systemUptime
        let runtimeChanged = lastState?.validRuntime != s.validRuntime
        if vlaBusy && (runtimeChanged || s.locked || s.fatal == true || !s.ready || s.active != true ||
                       s.incompleteModelReset ||
                       s.restartPending == true || s.visionFollowing || s.isReturning || s.moving == true ||
                       (vlaStarting && (s.epoch != lastState?.epoch || s.vlaStartIssue(age: lastResponse - started) != nil))) {
            stopN17()
            record("机载状态已改变，已取消 VLA 执行请求。", warning: true)
        }
        if snapshot == nil {
            if !s.simulation { record("机载控制桥已连接。") }
            issue = nil
        }
        if let previous = lastState?.validRuntime, let current = s.validRuntime, previous != current {
            lastHandRead = nil
            record("检测到机载服务已重启。")
        }
        if lastState?.mode != s.mode {
            record("机载状态 · \(s.mode.title)（\(s.reason)）", warning:s.locked)
        }
        if lastState?.reason != s.reason || lastState?.isReturning != s.isReturning {
            switch s.reason {
            case "vision_return", "vision_home", "vision_stop", "vision_resume", "return_timeout", "tracking_lost",
                 "vision_return_rejected", "vision_return_unsettled", "vision_return_cancelled",
                 "vision_stop_emergency", "mac_stop",
                 "vision_timeout", "ik_timeout", "stale_ik", "api_timeout", "arm_feedback_expired", "mac_timeout",
                 "maintenance_lock":
                record("\(s.authorityHint)（\(s.reason)）", warning:s.locked || s.reason == "return_timeout")
            default:
                if lastState?.mode == s.mode && lastState?.epoch != s.epoch {
                    record("\(s.armActivity)（\(s.reason)）", warning:s.locked)
                }
            }
        }
        if poseConfirmation != nil && (runtimeChanged || s.epoch != lastState?.epoch ||
                                       s.vlaStartIssue(age: lastResponse - started) != nil) {
            poseConfirmation = nil
            reportPoseIssue("机载状态变化，已取消摆位确认。")
        }
        if s.reason == "api_move" || runtimeChanged { poseIssue = nil }
        if let completion = s.completedPose, lastState?.completedPose != completion {
            poseIssue = nil
            vlaIssue = nil
            record(completion)
        } else if lastState?.reason == "api_move" && s.reason != "api_move" && s.reason != "api_move_done" {
            reportPoseIssue("摆位中断 · " + Self.poseFailure(s.reason))
        }
        if lastState?.holdConfirmed != s.holdConfirmed && s.holdConfirmed { record("双臂持位反馈符合阈值。") }
        if lastState?.visionOnline != s.visionOnline { record(s.visionOnline ? "有新的头显追踪数据。" : "未检测到头显追踪。") }
        if lastState?.apiOnline != s.apiOnline && (s.apiOnline || lastState != nil) {
            record(s.apiOnline ? "正在接收 API 目标。" : "API 目标已停止。")
        }
        if s.mode == .vision && s.visionFollowing &&
            ((s.trackingHold == true && lastState?.trackingHold != true) ||
             (s.trackingRecovery == true && lastState?.trackingRecovery != true)) {
            record(s.authorityHint)
        }
        if let battery=s.battery, battery <= 20, (lastState?.battery ?? 100)>20 { record("G1 电量不高于 20%。",warning:true) }
        if let power=s.headsetLevel, power <= 20, (lastState?.headsetLevel ?? 100)>20 {
            record("Vision Pro 电量不高于 20%。",warning:true)
        }
        snapshotAt = started
        snapshot = s
        lastState = s
    }
    func disconnect() {
        if requiresExitConfirmation {
            showDisconnect = true
            return
        }
        endSession()
    }
    func endSession() {
        if monitoring {
            record(preview ? "已退出演示。" : requiresExitConfirmation ? "已断开，无法再确认机载反馈。" : "已断开连接。",
                   warning:requiresExitConfirmation)
        }
        generation += 1
        vlaStartTask?.cancel()
        vlaStartTask = nil
        snapshotAt = -.infinity
        cancelSpaceStop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        showDisconnect = false
        polling?.cancel()
        freshnessTimer?.cancel()
        delivery?.cancel()
        memoryTimer?.cancel()
        memoryTimer = nil
        apiLink?.close()
        apiLink = nil
        session?.close()
        session = nil
        updatingRecorder = false
        recorderNotice = nil
        live = false
        preview = false
        awaitingStop = false
        lastHandRead = nil
        snapshot = nil
        lastState = nil
        issue = nil
        connectionTask?.cancel()
        connectionTask=nil
        tunnel?.close()
        tunnel=nil
        connecting=false
        localVla.stop()
        localVlaRunning = false
        localVlaSide = nil
        localVlaLines = []
        vlaIssue = nil
        vlaTiming = nil
        pc2Memory = nil
        macMemory = nil
        cancelPoseRequest()
        poseIssue = nil
        n17Running = false
        n17Side = nil
        n17Lines = []
        armActivationPending = false
    }
    func stop() {
        showDisconnect = false
        if preview, var s = snapshot {
            s.epoch += 1
            s.mode = .stopped
            s.locked = true
            s.reason = "mac_stop"
            s.apiOnline = false
            s.apiAvailable = false
            s.canResume = false
            s.visionFollowing = false
            s.returning = false
            snapshot = s
            record("演示 · 已急停", warning:true)
            return
        }
        guard let session, !awaitingStop else { return }
        stopRevision += 1
        lastHandRead = nil
        awaitingStop = true
        cancelPoseRequest()
        if vlaBusy { stopN17() }
        issue = nil
        let g = generation, original = lastState
        record("请求急停，等待机载确认。",warning:true)
        delivery = Task(priority:.high) {
            while g == generation && !Task.isCancelled {
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let result = try await session.send(.stop)
                    guard g == generation, !Task.isCancelled else { return }
                    guard result.locked, result.mode == .stopped, result.simulation == expectsSimulation else {
                        throw LinkError.invalid
                    }
                    finishStop(result, started:started)
                    return
                } catch {
                    guard g == generation, !Task.isCancelled else { return }
                    offline(error)
                }
                do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
                // A lost reply does not mean that the stop was lost. Read back
                // before retrying, so we do not re-stop a recovered session.
                guard g == generation, !Task.isCancelled else { return }
                let started = ProcessInfo.processInfo.systemUptime
                if let current = try? await session.send(.status) {
                    guard g == generation, !Task.isCancelled else { return }
                    guard current.simulation == expectsSimulation else {
                        failConnection("服务类型已改变，急停未确认。请现场核查。")
                        return
                    }
                    let replaced = original?.validRuntime != nil && current.validRuntime != original?.validRuntime
                    let resumed = current.reason == "vision_resume" && current.epoch != original?.epoch
                    if current.locked || replaced || resumed {
                        finishStop(current, started:started)
                        return
                    }
                }
            }
        }
    }

    private func finishStop(_ state: Snapshot, started: Double) {
        stopRevision += 1
        awaitingStop = false
        showDisconnect = false
        issue = nil
        accept(state, started:started)
        if state.locked {
            record("机载端已确认拒绝新动作。", warning:true)
        } else {
            issue = "机载服务已更换或恢复，原急停未确认，未向新会话重发。请现场核查。"
            record(issue!, warning:true)
        }
    }

    // MARK: N1.7 execute loop

    private func refreshMacMemory() {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let page = Int64(vm_kernel_page_size)
        macMemory = ((Int64(stats.active_count) + Int64(stats.wire_count)) * page / 1_048_576,
                     Int64(ProcessInfo.processInfo.physicalMemory) / 1_048_576)
    }

    private func startMemoryTimer() {
        memoryTimer?.cancel()
        memoryTimer = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.refreshMacMemory()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    var vlaStartIssue: String? {
        if awaitingStop { return "正在等待急停确认。" }
        guard live, !simulated, tunnel != nil, session != nil, let snapshot else {
            return "请先连接机器人并等待实时状态。"
        }
        if armActivationPending { return "正在启用双臂控制器。" }
        if poseMoving { return "双臂正在摆位，请等待结束。" }
        return snapshot.vlaStartIssue(age: ProcessInfo.processInfo.systemUptime - snapshotAt)
    }

    var calibrationLocked: Bool { calibrationBusy || vlaBusy || localVla.running }
    var launchIssue: String? {
        if poseConfirmation != nil { return "请先确认或取消摆位。" }
        if let snapshot, !poseMoving, !snapshot.locked, snapshot.incompleteModelReset {
            return "模型摆位未完成，请核查双手并重新摆回模型起始姿态。"
        }
        if vlaTarget == .local {
            if calibrationBusy { return "正在检查前向相机标定。" }
            if let calibrationIssue { return calibrationIssue }
            if frontCalibration == nil { return "请先在相机标定中检查头部广角。" }
        }
        return vlaStartIssue
    }

    func configureCalibration(_ request: FrontCalibrationStore.Request = .refresh) async {
        guard !calibrationLocked else { return }
        let store = FrontCalibrationStore.local
        calibrationBusy = true
        defer { calibrationBusy = false }
        calibrationUpdateIssue = nil
        do {
            let checked = try await Task.detached { try store.perform(request) }.value
            frontCalibration = checked
            calibrationIssue = nil
            if case .refresh = request { return }
            record("本机 VLA · 前向相机已使用\(checked.title)标定（\(checked.report.id)）。")
        } catch {
            if case .refresh = request {
                frontCalibration = nil
                calibrationIssue = error.localizedDescription
            } else {
                calibrationUpdateIssue = "更改未保存。"+error.localizedDescription
            }
            record("本机 VLA · " + error.localizedDescription, warning: true)
        }
    }

    func startN17() {
        guard !vlaBusy, !localVla.running else { return }
        if let issue = launchIssue {
            record("未启动 VLA · " + issue, warning: true)
            return
        }
        guard let tunnel, let session, let original = snapshot else { return }
        let g = generation, revision = stopRevision, target = vlaTarget, side = n17RequestedSide
        poseIssue = nil
        vlaIssue = nil
        vlaTiming = nil
        vlaStartTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.vlaStartTask = nil } }
            if target == .local && !FileManager.default.isReadableFile(atPath: MacVla.tokenFile.path) {
                guard tunnel.command("N17-KEY") else {
                    self.record("本机 VLA · 无法请求 API 凭据。", warning: true)
                    return
                }
                // Give the private token exchange time to complete. Neither the
                // callback nor a resumed connection is allowed to start a loop.
                for _ in 0..<30 {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    if FileManager.default.isReadableFile(atPath: MacVla.tokenFile.path) { break }
                }
            }
            guard !Task.isCancelled, g == self.generation, self.tunnel === tunnel else { return }
            // A cached successful hold is not an authorization to start now.
            let started = ProcessInfo.processInfo.systemUptime
            let check: Snapshot
            do {
                check = try await session.send(.sample)
            } catch {
                if !Task.isCancelled { self.record("未启动 VLA · 无法复核机载状态。", warning: true) }
                return
            }
            guard !Task.isCancelled, g == self.generation, revision == self.stopRevision,
                  self.tunnel === tunnel, self.vlaTarget == target, self.n17RequestedSide == side,
                  self.snapshot?.validRuntime == original.validRuntime, check.validRuntime == original.validRuntime,
                  self.snapshot?.epoch == original.epoch, check.epoch == original.epoch,
                  !self.n17Running, !self.localVlaRunning, !self.localVla.running else { return }
            if check.incompleteModelReset {
                self.reportPoseIssue("模型摆位未完成，已取消 VLA 启动。请检查双手并重新摆位。")
                return
            }
            if let issue = self.launchIssue ?? check.vlaStartIssue(age: ProcessInfo.processInfo.systemUptime - started) {
                self.record("未启动 VLA · " + issue, warning: true)
                return
            }
            guard let runtime = check.validRuntime else { return }
            if target == .local {
                guard let port = (session as? RobotLink)?.port else { return }
                self.launchLocalVla(port: port, epoch: check.epoch, runtime: runtime)
            } else if tunnel.command("N17-START \(side.rawValue) \(check.epoch) \(runtime)") {
                // Reserve the slot until the SSH child acknowledges start or exit.
                self.n17Running = true
                self.record("N1.7 · 请求启动机器人「\(side.title)」执行循环。")
            } else {
                self.record("未启动 VLA · SSH 通道不可用。", warning: true)
            }
        }
    }

    // One-time controller activation, normally triggered by the first headset
    // follow. The Mac console may request it instead; the arms stay held.
    func activateArms() {
        guard let session, live, !simulated, !armActivationPending, !vlaBusy, !awaitingStop,
              snapshot?.runtimeReady == false, snapshot?.locked == false, snapshot?.activationPending != true else { return }
        let g = generation, revision = stopRevision
        armActivationPending = true
        record("请求启用双臂控制器。")
        Task { [weak self] in
            guard let self, g == self.generation else { return }
            defer { if g == self.generation { self.armActivationPending = false } }
            guard revision == self.stopRevision else { return }
            do {
                let started = ProcessInfo.processInfo.systemUptime
                let state = try await session.send(.activate)
                guard g == self.generation, revision == self.stopRevision else { return }
                self.accept(state, started: started)
                self.record(state.runtimeReady == true ? "双臂控制器已启用，等待持位确认。" :
                    "双臂启用请求已受理，正在等待控制器初始化。")
            } catch {
                self.record((error as? LinkError)?.errorDescription ?? "双臂启用请求失败。", warning: true)
            }
        }
    }

    func stopN17() {
        if let vlaStartTask {
            vlaStartTask.cancel()
            self.vlaStartTask = nil
            record("已取消 VLA 启动。")
        }
        if localVlaRunning {
            localVla.stop()
            record("本机 VLA · 已请求停止执行循环。")
        }
        if n17Running {
            if tunnel?.command("N17-STOP") == true {
                record("N1.7 · 已请求停止执行循环。")
            } else {
                record("未确认机载 VLA 已停止，请核查机载连接。", warning: true)
            }
        }
    }

    private func launchLocalVla(port: UInt16, epoch: Int, runtime: Int) {
        guard let frontCalibration else { return }
        localVla.start(side: n17RequestedSide.rawValue, port: port, epoch: epoch, runtime: runtime,
                       calibration: frontCalibration) { [weak self] issue in
            guard let self else { return }
            if let issue {
                self.vlaIssue = issue
                self.record("本机 VLA · " + issue, warning: true)
            } else {
                self.localVlaRunning = true
                self.localVlaSide = self.n17RequestedSide
                self.record("本机 VLA · 请求启动「\(self.n17RequestedSide.title)」执行循环，标定 \(frontCalibration.report.id)。")
            }
        }
    }

    private func acceptN17Key(_ token: String) {
        // The remote script delivers the API credential over the same SSH
        // channel as the Mac credential. Store it privately for the local VLA.
        do {
            try FileManager.default.createDirectory(at: MacVla.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data((token + "\n").utf8).write(to: MacVla.tokenFile, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: MacVla.tokenFile.path)
        } catch {
            record("本机 VLA · 无法保存 API 凭据。", warning: true)
        }
        refreshApiLink()
    }

    private func acceptLocalVlaLog(_ text: String) {
        appendVlaLog(text, source: "local")
        localVlaLines.insert(text, at: 0)
        if localVlaLines.count > 30 { localVlaLines.removeLast() }
    }

    // MARK: Operator-confirmed pose presets

    private func refreshApiLink() {
        guard let session, let port = (session as? RobotLink)?.port,
              let raw = try? String(contentsOfFile: MacVla.tokenFile.path, encoding: .utf8) else { return }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.count >= 32 else { return }
        apiLink?.close()
        apiLink = RobotLink(port: port, token: token)
    }

    func requestPose(_ preset: PosePreset) {
        guard canRequestPose, poseConfirmation == nil else { return }
        poseIssue = nil
        poseConfirmation = preset
    }

    func cancelPoseConfirmation() { poseConfirmation = nil }

    private func cancelPoseRequest() {
        poseConfirmation = nil
        poseTask?.cancel()
        poseTask = nil
    }

    private func reportPoseIssue(_ message: String) {
        poseIssue = message
        record(message, warning: true)
    }

    private static func poseFailure(_ code: String) -> String {
        switch code {
        case "api_unavailable": "请核对持位和控制权。"
        case "mac_stop", "vision_stop_emergency", "locked": "机载端已停止接收动作。"
        case "stale_sample", "stale_epoch", "replay": "状态或控制权已变化，请复核当前姿态。"
        case "invalid_fields", "invalid_preset": "请核对机载服务是否支持此摆位。"
        case "hand_feedback_expired": "灵巧手反馈已过期，请检查双手状态。"
        case "hand_reset_timeout": "双手复位超时，请现场检查手指是否受阻或反馈异常。"
        case "api_timeout": "未确认到位，请现场检查双臂和手指。"
        default: "请现场核对状态（\(code)）。"
        }
    }

    func confirmPose(_ preset: PosePreset) {
        guard poseConfirmation == preset else { return }
        poseConfirmation = nil
        guard canRequestPose, let session, let tunnel, let original = snapshot,
              let runtime = original.validRuntime else {
            reportPoseIssue("未发送摆位请求，请复核控制权和持位。")
            return
        }
        let g = generation, revision = stopRevision
        poseTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled && g == self.generation { self.poseTask = nil } }
            guard !Task.isCancelled, g == self.generation, revision == self.stopRevision else { return }
            if self.apiLink == nil && tunnel.command("N17-KEY") {
                for _ in 0..<30 where self.apiLink == nil {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
            }
            guard !Task.isCancelled, g == self.generation, revision == self.stopRevision else { return }
            guard let apiLink = self.apiLink else {
                self.reportPoseIssue("未取得摆位凭据，请检查机载部署与连接。")
                return
            }
            do {
                // Bind the operator's choice to the same instance and epoch.
                // Never substitute the sample captured before the confirmation.
                let checkedAt = ProcessInfo.processInfo.systemUptime
                let fresh = try await session.send(.sample)
                guard !Task.isCancelled, g == self.generation, revision == self.stopRevision else { return }
                let started = ProcessInfo.processInfo.systemUptime
                guard !self.vlaBusy, !self.localVla.running, !self.awaitingStop,
                      self.snapshot?.validRuntime == runtime, fresh.validRuntime == runtime,
                      self.snapshot?.epoch == original.epoch, fresh.epoch == original.epoch,
                      self.snapshot?.vlaStartIssue(age: started - self.snapshotAt) == nil,
                      fresh.vlaStartIssue(age: started - checkedAt) == nil else {
                    self.reportPoseIssue("机载状态变化，未发送摆位请求。")
                    return
                }
                self.record("请求摆位 · \(preset.title)。")
                let state = try await apiLink.send(.apiMove(epoch: fresh.epoch, sample: fresh.sample,
                                                            target: .preset(preset)))
                guard !Task.isCancelled, g == self.generation, revision == self.stopRevision else { return }
                guard !state.simulation, state.validRuntime == runtime,
                      state.movePreset == preset.rawValue,
                      state.reason == "api_move" || state.reason == "api_move_done" else {
                    self.reportPoseIssue("未收到对应的摆位确认，请现场核查。")
                    return
                }
                self.accept(state, started: started)
            } catch {
                guard !Task.isCancelled, g == self.generation, revision == self.stopRevision else { return }
                if case LinkError.refused(let code) = error {
                    self.reportPoseIssue("摆位被拒绝 · " + Self.poseFailure(code))
                } else if case LinkError.denied = error {
                    self.reportPoseIssue("机载拒绝摆位凭据，请检查连接。")
                } else {
                    self.reportPoseIssue("摆位未确认，请现场核查。请求不会自动重发。")
                }
            }
        }
    }

    private func acceptN17Process(_ text: String) {
        switch text {
        case "left", "right":
            n17Side = N17Side(rawValue: text)
            n17Running = true
            record("N1.7 · 「\(n17Side?.title ?? text)」执行循环已启动。")
        case "launch-failed":
            n17Running = false
            n17Side = nil
            vlaIssue = "机载 VLA 启动失败，请核对机载部署。"
            record("N1.7 · 执行器启动失败，请核对机载部署。", warning: true)
        default:
            if n17Running || n17Side != nil { record("N1.7 · 执行循环已停止。") }
            n17Running = false
            n17Side = nil
        }
    }

    private func acceptN17Log(_ text: String) {
        appendVlaLog(text, source: "robot")
        n17Lines.insert(text, at: 0)
        if n17Lines.count > 30 { n17Lines.removeLast() }
    }

    private func appendVlaLog(_ text: String, source: String) {
        if source == vlaTarget.rawValue, let timing = VlaResponse.timing(text) {
            vlaTiming = timing
        }
        if let failure = VlaResponse.failure(text, state: snapshot) {
            let message = (source == "robot" ? "机载" : "本机") + " VLA · " + failure
            vlaIssue = message
            record(message, warning: true)
        }
        let now = Date()
        let line = VlaLogLine(time: now, interval: lastVlaTime.map { now.timeIntervalSince($0) },
                              source: source, text: text)
        lastVlaTime = now
        vlaLogLines.insert(line, at: 0)
        if vlaLogLines.count > 800 { vlaLogLines.removeLast() }
        do {
            try FileManager.default.createDirectory(at: Self.logsDirectory, withIntermediateDirectories: true)
            let file = Self.logsDirectory.appending(path: "vla-" + Self.dayFormat.string(from: now) + ".log")
            let row = Self.stampFormat.string(from: now)
                + (line.interval.map { String(format: " +%.2fs", $0) } ?? "")
                + " [" + source + "] " + text + "\n"
            if let handle = try? FileHandle(forWritingTo: file) {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(row.utf8))
                try handle.close()
            } else {
                try Data(row.utf8).write(to: file)
            }
        } catch {}
    }

    func deleteVlaLogs(olderThanDays days: Int?) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: Self.logsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            record("没有可删除的 VLA 日志。")
            return
        }
        let cutoff = days.map { Date().addingTimeInterval(-Double($0) * 86_400) }
        var removed = 0
        for file in files where file.pathExtension == "log" {
            if let cutoff, let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate, modified > cutoff { continue }
            if (try? manager.removeItem(at: file)) != nil { removed += 1 }
        }
        record(days == nil ? "已删除全部 VLA 日志（\(removed) 个文件）。"
               : "已删除 \(days!) 天前的 VLA 日志（\(removed) 个文件）。")
    }
}
