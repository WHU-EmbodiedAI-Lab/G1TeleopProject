import SwiftUI
import AppKit
import Darwin

enum Page: String, CaseIterable, Identifiable {
    case dashboard = "概览", joints = "关节角度", cameras = "广角相机", library = "录制资料库", links = "连接设置", log = "事件记录", traffic = "数据传输", hands = "灵巧手"
    case calibration = "相机标定" // Keep the previous ⌘1…8 navigation shortcuts.
    case vlaTasks = "VLA 任务"
    case manual = "手动控制"
    case chat = "DeepSeek 对话"
    var id: Self { self }
    var hostsManualControl: Bool { self == .dashboard || self == .manual }
    var icon: String {
        switch self {
        case .dashboard: "square.grid.2x2"
        case .vlaTasks: "list.bullet.rectangle"
        case .manual: "switch.2"
        case .chat: "bubble.left.and.bubble.right"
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

enum N17Side: String, CaseIterable, Identifiable, Codable {
    case left, right
    var id: Self { self }
    var title: String { self == .left ? "左手抓放" : "右手抓放" }
}

enum VlaTarget: String, CaseIterable, Identifiable, Codable {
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
    // A pending API reset belongs to the ordinary API writer. Manual
    // upper-body control has its own live feedback and pose warnings.
    var incompleteModelReset: Bool {
        mode != .manual && (modelResetPending == true || reason == "hand_reset_timeout")
    }

    var lowLevelPoseNotice: String? {
        guard mode != .manual, !locked, fatal != true, moving != true, reason != "api_move",
              reason == "api_pose_warning" || (modelPoseWarning == true && movePreset != "sides") else { return nil }
        return "摆位时部分关节未到位。可继续使用 VLA，发指令后仍会检查首步偏差。"
    }

    var completedPose: String? {
        guard reason == "api_move_done", lowLevelPoseNotice == nil, moving != true, !locked, ready,
              holdConfirmed else { return nil }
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

enum VlaPhase {
    case idle, checking, loading, ready, sending, executing, stopping
}

private struct VlaLaunch: Equatable {
    let task: VlaTask
    let epoch: Int
    let runtime: Int
    let manualSession: Bool
}

// A repeated stop increments the epoch even if its reason stays the same.
// An open confirmation applies to exactly one emergency on one PC2 process.
struct StopToResume: Equatable {
    let runtime, epoch: Int
    let reason: String

    init?(_ state: Snapshot) {
        guard state.macResumeBlocker == nil, let runtime = state.validRuntime else { return nil }
        self.runtime = runtime
        self.epoch = state.epoch
        self.reason = state.reason
    }
}

// A fresh status may rotate the restart ticket without invalidating an open
// prompt. Its identity, connection, runtime and control epoch cannot change.
struct RestartConfirmation: Equatable {
    let id = UUID()
    let generation, runtime, epoch: Int
    let expires: Double
}

@MainActor final class Console: ObservableObject {
    @Published var page: Page? = .dashboard
    @Published var browsingRobotRecordings = false
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var events = [Event]()
    @Published var exitControl: ManualExit?
    struct ManualExit {
        let runtime: Int
        let epoch: UInt64
        let external: Bool
    }
    @Published private(set) var live = false
    @Published private(set) var preview = false
    @Published private(set) var awaitingStop = false
    @Published private(set) var resumeConfirmation: StopToResume?
    @Published private(set) var resumeIssue: String?
    @Published private var resumeTask: Task<Void, Never>?
    var resuming: Bool { resumeTask != nil }
    @Published private(set) var issue: String?
    @Published var hotKeyActive = false
    @Published var spaceStopActive = false
    @Published private(set) var taskCatalog: VlaTaskCatalog
    @Published private(set) var vlaPhase: VlaPhase = .idle
    @Published private(set) var vlaPrompt: String?
    private var preparedProfile: String?
    // A custom directory need not contain the checkpoint name. Retain the
    // detected preset across a stop so that the operator can still pose.
    private var detected12000: (task: VlaTask, runtime: Int)?
    var uses12000Pose: Bool {
        guard let task = taskCatalog.selected else { return false }
        if task.modelPath.contains("checkpoint-12000") { return true }
        guard let detected12000 else { return false }
        return detected12000.task == task && detected12000.runtime == snapshot?.validRuntime
    }
    private var launch: VlaLaunch?
    private var vlaCheck: Task<Void, Never>?

    init(taskCatalog: VlaTaskCatalog? = nil) {
        self.taskCatalog = taskCatalog ?? .load()
    }

    func updateTaskCatalog(_ catalog: VlaTaskCatalog) {
        guard !vlaBusy, catalog != taskCatalog else { return }
        taskCatalog = catalog
        catalog.save()
        vlaTiming = nil
        vlaIssue = nil
    }

    func selectTask(_ id: UUID?) {
        guard let id, taskCatalog.tasks.contains(where: { $0.id == id }) else { return }
        var catalog = taskCatalog
        catalog.selectedID = id
        updateTaskCatalog(catalog)
    }

    var vlaTarget: VlaTarget? { taskCatalog.selected?.target }
    var vlaBusy: Bool { vlaPhase != .idle || localVla.running }
    var manualVlaBusy: Bool { launch?.manualSession == true && vlaBusy }
    var compareManualStartPose: Bool {
        switch vlaPhase {
        case .idle, .checking, .loading, .ready: true
        case .sending, .executing, .stopping: false
        }
    }
    var canSendN17: Bool {
        guard vlaPhase == .ready, let launch, taskCatalog.selected == launch.task,
              snapshot?.epoch == launch.epoch, snapshot?.validRuntime == launch.runtime else { return false }
        return launchIssue == nil
    }

    @Published private(set) var frontCalibration: FrontCalibration?
    @Published private(set) var calibrationBusy = false
    @Published private(set) var calibrationIssue: String?
    @Published private(set) var calibrationUpdateIssue: String?
    @Published private(set) var armActivationPending = false
    @Published private(set) var pc2Memory: (avail: Int64, total: Int64)?
    @Published private(set) var macMemory: (used: Int64, total: Int64)?
    @Published private(set) var vlaIssue: String?
    @Published private(set) var vlaTiming: String?
    @Published private(set) var poseConfirmation: PosePreset?
    @Published private(set) var poseIssue: String?
    @Published private var poseTask: Task<Void, Never>?
    var poseMoving: Bool { poseTask != nil || snapshot?.moving == true || snapshot?.reason == "api_move" }
    var canRequestPose: Bool { snapshot?.mode != .manual && !vlaBusy && vlaStartIssue == nil }
    @Published var logExpanded = false
    @Published private(set) var vlaLogLines = [VlaLogLine]()
    private var spaceStop = SpaceStop()
    let localVla = MacVla()
    private var memoryTimer: Task<Void, Never>?
    private var apiLink: (any BridgeSession)?
    lazy var manual = ManualController(console: self)
    var manualTransport: RobotLink? {
        guard !expectsSimulation, live, snapshot?.simulation == false else { return nil }
        return apiLink as? RobotLink
    }
    var manualBlocked: Bool {
        restartInProgress || awaitingStop || resuming || vlaBusy || poseMoving || poseConfirmation != nil
    }
    var manualMotionBlocked: Bool {
        restartInProgress || awaitingStop || resuming || (vlaBusy && !manualVlaBusy) || poseMoving || poseConfirmation != nil
    }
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
    @Published private(set) var restartConfirmation: RestartConfirmation?
    @Published private(set) var restartNotice: String?
    @Published private var restartAttempt: (target: RestartConfirmation, sent: Double)?
    var restartInProgress: Bool { restartAttempt != nil || snapshot?.restartPending == true }
    var canRequestServiceRestart: Bool {
        live && !simulated && !expectsSimulation && online && !restartInProgress && restartConfirmation == nil
    }
    @Published var showDisconnect = false
    @Published var port = UserDefaults.standard.string(forKey:"robotForwardPort") ?? "18765"
    @Published var host = UserDefaults.standard.string(forKey:"robotHost") ?? "192.168.123.164"
    @Published private(set) var connecting = false
    private var tunnel:RobotTunnel?
    var chatHost: String? { recordingLink != nil && online ? tunnel?.connectedHost : nil }
    private var connectionTask:Task<Void,Never>?
    private var session: (any BridgeSession)?
    var recordingLink: RobotLink? { live && !simulated ? session as? RobotLink : nil }
    @Published private(set) var updatingRecorder = false
    @Published private(set) var recorderNotice: String?
    @Published private(set) var livePending = false
    @Published private(set) var liveNotice: String?
    private var liveBefore = ""
    private var liveRequestedAt = -Double.infinity
    private var liveNoticeTimer: Task<Void, Never>?
    var canToggleRecording: Bool {
        guard recordingLink != nil, snapshot?.validRuntime != nil, let r = snapshot?.recorder,
              !updatingRecorder, !awaitingStop, !resuming, !restartInProgress, !r.flushing else { return false }
        return r.recording || r.converting != true
    }
    var canSaveLive: Bool {
        guard recordingLink != nil, snapshot?.validRuntime != nil, let r = snapshot?.recorder,
              !awaitingStop, !resuming, !restartInProgress, !updatingRecorder, !livePending,
              !r.emergencyFlushing, r.liveFlushing == false, r.bufferSeconds > 0 else { return false }
        return (0..<0.9).contains(ProcessInfo.processInfo.systemUptime - snapshotAt)
    }
    private func finishLive(_ message: String, warning: Bool) {
        livePending = false
        liveNotice = message
        record(message, warning: warning)
        liveNoticeTimer?.cancel()
        liveNoticeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.liveNotice = nil }
        }
    }
    private func observeLive(_ state: Snapshot, started: Double) {
        guard livePending, started >= liveRequestedAt, let r = state.recorder, r.liveFlushing == false else { return }
        if let error = r.liveError, !error.isEmpty {
            finishLive("30sLive 保存失败，请检查缓存和 PC2 存储空间。", warning: true)
        } else if let id = r.lastLiveId, !id.isEmpty, id != liveBefore {
            finishLive("30sLive 已保存到「录制资料库 → 机器人」。", warning: false)
        }
    }
    func saveRecentRecording() async {
        guard canSaveLive, let link = recordingLink, let runtime = snapshot?.validRuntime else { return }
        let g = generation
        // Wait for a completed clip ID, not just an accepted request. A slow
        // archive write must never block the manual stop or the emergency stop.
        livePending = true
        liveNotice = nil
        liveBefore = snapshot?.recorder?.lastLiveId ?? ""
        liveRequestedAt = .infinity
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let result = try await link.saveLive(runtime: runtime)
            guard generation == g, livePending else { return }
            guard snapshot?.validRuntime == runtime, result.recorder?.liveFlushing != nil else {
                finishLive("连接状态已变更，请在机器人资料库核对 30sLive 保存结果。", warning: true)
                return
            }
            liveRequestedAt = started
            observeLive(result, started: started)
            if let latest = snapshot { observeLive(latest, started: snapshotAt) }
        } catch {
            guard generation == g, livePending else { return }
            finishLive("未确认 30sLive 保存，请先查看机器人资料库。", warning: true)
        }
    }
    func trashRobotRecording(_ id: UUID, runtime: Int) async throws {
        try Task.checkCancellation()
        guard recordingLink != nil, let tunnel, !updatingRecorder, !awaitingStop, !restartInProgress,
              let snapshot, snapshot.validRuntime == runtime, let recorder = snapshot.recorder,
              (0..<0.9).contains(ProcessInfo.processInfo.systemUptime - snapshotAt),
              !recorder.recording, !recorder.flushing, !recorder.emergencyFlushing,
              !livePending, recorder.liveFlushing != true,
              recorder.converting != true else { throw LinkError.refused("recording_busy") }
        let g = generation
        updatingRecorder = true
        defer { if generation == g { updatingRecorder = false } }
        try await tunnel.trashRecording(id, runtime: runtime)
        guard generation == g, self.tunnel === tunnel, self.snapshot?.validRuntime == runtime else {
            throw CancellationError()
        }
        record("机载录制已移到 PC2 回收目录 · " + id.uuidString)
    }

    func toggleOnboardRecording() async {
        guard canToggleRecording, let link = recordingLink, let current = snapshot,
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
    var requiresExitConfirmation: Bool {
        live && (awaitingStop || snapshot?.headFollow == true ||
                 (snapshot?.mode == .manual && !manual.externalOwner))
    }
    var exitWarning: String {
        if awaitingStop { return "急停尚未确认。断开将停止重试，请使用现场独立保护。" }
        if snapshot?.headFollow == true {
            return "头显跟随移动仍在启用。断开后无法从 Mac 急停，请先暂停跟随并核对机器人已停止。"
        }
        if snapshot?.manualMode == "sport" {
            return "原厂步态仍在接管。请先停止移动并核对机载状态。"
        }
        return "断开将停止续约，可能导致手臂下落。请先在控制面板确认退出接管。"
    }
    func requestManualExit() {
        guard let s = manual.status, s.inSession, !s.locked, !s.switching,
              !manual.busy, !vlaBusy, !awaitingStop else { return }
        manual.stopJog()
        exitControl = ManualExit(runtime: s.runtimeId, epoch: s.epoch, external: manual.externalOwner)
    }
    func confirmManualExit() {
        defer { exitControl = nil }
        guard let request = exitControl, let s = manual.status,
              s.runtimeId == request.runtime, s.epoch == request.epoch,
              snapshot?.validRuntime == s.runtimeId, snapshot?.epoch == Int(exactly: s.epoch),
              s.inSession, !s.locked, !s.switching, !manual.busy, !manual.jogging,
              !vlaBusy, !awaitingStop, manual.externalOwner == request.external else { return }
        if request.external {
            manual.stop()
        } else if manual.owns(s) {
            manual.exitMode(epoch: s.epoch)
        }
        record("已确认退出接管，正在交还控制权。")
    }
    func leaveControlPage() {
        exitControl = nil
        // A hidden view cannot finish dispatching or keep sending new motion.
        // A loaded model without action authority can stay warm.
        if manualVlaBusy && (vlaPhase == .sending || vlaPhase == .executing) {
            stopN17()
            record("离开控制面板，已请求停止 VLA，保留手动接管。")
        }
    }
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
        if s.locked || s.mode == .manual { return s.authorityHint }
        if s.independentVision { return "Vision Pro 可独立遥操，断开 Mac 不影响跟随。" }
        return "可查看机载状态并管理软件急停。"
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
        guard p != 18796 else { issue = "18796 已保留给本机手动 API，请更换 SSH 转发端口。"; return }
        connecting=true
        issue=nil
        let bridge=RobotTunnel()
        tunnel=bridge
        bridge.onN17Process = { [weak self, weak bridge] line in
            guard let self, let bridge, self.tunnel === bridge else { return }
            self.acceptN17Process(line)
        }
        bridge.onN17Log = { [weak self, weak bridge] line in
            guard let self, let bridge, self.tunnel === bridge else { return }
            self.appendVlaLog(line, source: .robot)
        }
        bridge.onN17Key = { [weak self, weak bridge] token in
            guard let self, let bridge, self.tunnel === bridge else { return }
            self.acceptN17Key(token)
        }
        bridge.onMemory={ [weak self] in self?.pc2Memory = ($0, $1) }
        bridge.onExit={ [weak self, weak bridge] in
            guard let self, let bridge, self.tunnel === bridge else { return }
            let pending=self.awaitingStop
            self.endSession()
            self.issue=pending ? "SSH 已断开，急停未确认。请使用现场独立保护。" :
                "SSH 已断开，无法确认机载状态。"
            self.record(self.issue!,warning:true)
        }
        localVla.onLog = { [weak self] in self?.appendVlaLog($0, source: .local) }
        localVla.onExit = { [weak self] in
            guard let self, self.launch?.task.target == .local else { return }
            self.vlaExited()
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
        if !expectDemo, client is RobotLink {
            manual.start()
            _ = commandTunnel?.command("N17-KEY")
        }
        record("正在连接机载控制桥。")
        polling = Task { [weak self] in
            while let self, !Task.isCancelled, g == self.generation {
                if !self.awaitingStop && !self.resuming {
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
                guard g == self.generation else { return }
                self.checkRestartTimeouts()
                if self.online,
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
        cancelServiceRestart()
        cancelResume()
        exitControl = nil
        // One failed overview request does not revoke the independent manual
        // connection. The existing freshness timer still invalidates a real outage.
        if snapshot?.mode == .manual, !awaitingStop, manual.connected,
           ProcessInfo.processInfo.systemUptime - lastResponse < 0.9 {
            manual.stopJog()
            if manualVlaBusy { stopN17() }
            return
        }
        manual.invalidate()
        if livePending { finishLive("连接中断，请在机器人资料库核对 30sLive 保存结果。", warning: true) }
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
        if runtimeChanged && livePending {
            finishLive("PC2 服务已变更，请在机器人资料库核对 30sLive 保存结果。", warning: true)
        }
        observeLive(s, started: started)
        if runtimeChanged || s.locked || lastState?.epoch != s.epoch || s.mode != .manual {
            exitControl = nil
        }
        if let pending = resumeConfirmation, StopToResume(s) != pending {
            resumeConfirmation = nil
        }
        if runtimeChanged || lastState?.epoch != s.epoch || !s.locked { resumeIssue = nil }
        if vlaPhase != .idle && vlaPhase != .stopping &&
            (runtimeChanged || s.locked || s.fatal == true || !s.ready || s.active != true ||
                       s.incompleteModelReset ||
                       s.restartPending == true || s.visionFollowing || s.isReturning || s.moving == true ||
                       (manualVlaBusy && (s.mode != .manual || s.epoch != launch?.epoch)) ||
                       (vlaPhase != .executing && (s.epoch != launch?.epoch || s.apiOnline))) {
            stopN17()
            record("机载状态已改变，已取消 VLA 执行请求。", warning: true)
        }
        if !s.simulation, session is RobotLink {
            manual.online(runtime: s.validRuntime, locked: s.locked, snapshot: s)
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
                 "vision_stop_emergency", "mac_stop", "mac_resume",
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
        if let notice = s.lowLevelPoseNotice, lastState?.lowLevelPoseNotice != notice,
           s.reason == "api_pose_warning" || s.reason == "api_move_done" {
            poseIssue = nil
            record(notice, warning: true)
        } else if let completion = s.completedPose, lastState?.completedPose != completion {
            poseIssue = nil
            vlaIssue = nil
            record(completion)
        } else if lastState?.reason == "api_move" && s.reason != "api_move" &&
                    s.reason != "api_move_done" && s.reason != "api_pose_warning" {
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
        if restartAttempt == nil, restartNotice != nil, runtimeChanged || s.epoch != lastState?.epoch {
            restartNotice = nil
        }
        snapshotAt = started
        snapshot = s
        lastState = s
        observeServiceRestart(s, started: started)
    }
    func disconnect() {
        if requiresExitConfirmation {
            showDisconnect = true
            return
        }
        endSession()
    }
    func endSession() {
        restartConfirmation = nil
        restartAttempt = nil
        restartNotice = nil
        cancelResume()
        exitControl = nil
        manual.end()
        if monitoring {
            record(preview ? "已退出演示。" : requiresExitConfirmation ? "已断开，无法再确认机载反馈。" : "已断开连接。",
                   warning:requiresExitConfirmation)
        }
        generation += 1
        clearVlaLaunch()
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
        livePending = false
        liveNoticeTimer?.cancel()
        liveNotice = nil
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
        vlaIssue = nil
        vlaTiming = nil
        detected12000 = nil
        pc2Memory = nil
        macMemory = nil
        cancelPoseRequest()
        poseIssue = nil
        armActivationPending = false
    }
    func stop() {
        cancelServiceRestart()
        cancelResume()
        exitControl = nil
        manual.revoke()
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
            s.headFollow = false
            s.manualMode = "off"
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
                    let resumed = ["vision_resume", "mac_resume"].contains(current.reason) && current.epoch != original?.epoch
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

    var resumeBlocker: String? {
        guard live, !simulated, !expectsSimulation, session != nil, let snapshot else {
            return "请先连接真机。"
        }
        if awaitingStop { return "正在等待急停确认。" }
        if restartConfirmation != nil { return "请先完成或取消 PC2 服务重启确认。" }
        if restartInProgress { return "正在核对 PC2 服务重启状态。" }
        if resuming { return "正在核对机载状态并请求恢复待命。" }
        if vlaBusy || armActivationPending || poseMoving { return "请等待控制任务停止。" }
        if updatingRecorder { return "请等待机载录制状态更新。" }
        guard (0..<0.9).contains(ProcessInfo.processInfo.systemUptime - snapshotAt) else {
            return "等待最新机载状态。"
        }
        return snapshot.macResumeBlocker
    }

    func requestResume() {
        guard resumeBlocker == nil, let snapshot else { return }
        resumeIssue = nil
        resumeConfirmation = StopToResume(snapshot)
    }

    func cancelResume() {
        resumeConfirmation = nil
        resumeIssue = nil
        resumeTask?.cancel()
        resumeTask = nil
    }

    func confirmResume(_ stop: StopToResume) {
        guard stop == resumeConfirmation, resumeBlocker == nil, let session,
              let snapshot, StopToResume(snapshot) == stop else { return }
        resumeConfirmation = nil
        // Invalidate any status read that began before this operation. The
        // priority stop session remains independent and can cancel this task.
        stopRevision += 1
        let revision = stopRevision, g = generation
        resumeTask = Task {
            defer { if g == generation, revision == stopRevision { resumeTask = nil } }
            guard !Task.isCancelled, g == generation, revision == stopRevision else { return }
            do {
                let start = ProcessInfo.processInfo.systemUptime
                let check = try await session.send(.sample)
                guard !Task.isCancelled, g == generation, revision == stopRevision else { return }
                let sent = ProcessInfo.processInfo.systemUptime
                guard sent - start < 0.45, StopToResume(check) == stop,
                      !awaitingStop, !vlaBusy, !armActivationPending, !poseMoving, !updatingRecorder else {
                    throw LinkError.refused("state_changed")
                }
                accept(check, started: start)
                // Send once. A timeout cannot tell us whether a resume was
                // accepted. Never retry it or follow it with a mode command.
                let result = try await session.send(.resume(runtime: stop.runtime, epoch: stop.epoch, sample: check.sample))
                guard !Task.isCancelled, g == generation, revision == stopRevision else { return }
                guard !result.simulation, result.validRuntime == stop.runtime,
                      result.epoch != stop.epoch, result.mode == .vision, result.reason == "mac_resume",
                      !result.locked, !result.visionFollowing, !result.apiOnline, result.moving != true else {
                    throw LinkError.invalid
                }
                manual.revoke()
                accept(result, started: sent)
                manual.refresh()
            } catch {
                guard !Task.isCancelled, g == generation, revision == stopRevision else { return }
                let message: String
                switch error {
                case LinkError.refused("state_changed"), LinkError.refused("stale_epoch"),
                     LinkError.refused("stale_runtime"), LinkError.refused("stale_sample"):
                    message = "机载状态已变化，请核对本次急停后重新确认。"
                case LinkError.refused("resume_unavailable"):
                    message = "PC2 暂不允许解除急停，请核对关节反馈、持位和录制状态。"
                default:
                    message = "未确认解除急停，未自动重试。请核对机载状态。"
                }
                resumeIssue = message
                record(message, warning: true)
            }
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
        if restartInProgress { return "PC2 服务正在重启。" }
        if awaitingStop { return "正在等待急停确认。" }
        guard live, !simulated, tunnel != nil, session != nil, let snapshot else {
            return "请先连接机器人并等待实时状态。"
        }
        if armActivationPending { return "正在启用双臂控制器。" }
        if poseMoving { return "双臂正在摆位，请等待结束。" }
        return snapshot.vlaStartIssue(age: ProcessInfo.processInfo.systemUptime - snapshotAt)
    }

    var calibrationLocked: Bool { calibrationBusy || vlaBusy }
    var launchIssue: String? {
        if restartInProgress { return "PC2 服务正在重启。" }
        if exitControl != nil { return "请先取消或确认退出接管。" }
        guard let selected = taskCatalog.selected else { return "请先在「VLA 任务」中添加并选择任务。" }
        if let issue = selected.issue { return issue }
        if poseConfirmation != nil { return "请先确认或取消摆位。" }
        if let snapshot, !poseMoving, !snapshot.locked, snapshot.incompleteModelReset {
            return "模型摆位未完成，请核查双手并重新摆回模型起始姿态。"
        }
        if vlaTarget == .local {
            if calibrationBusy { return "正在检查前向相机标定。" }
            if let calibrationIssue { return calibrationIssue }
            if frontCalibration == nil { return "请先在相机标定中检查头部广角。" }
        }
        if page == .manual || snapshot?.mode == .manual {
            guard (page ?? .dashboard).hostsManualControl, live, !simulated, !awaitingStop, !armActivationPending,
                  manualTransport != nil, tunnel != nil, let snapshot, let runtime = snapshot.validRuntime else {
                return "请在「概览」或「手动控制」中接管上肢。"
            }
            return snapshot.manualVlaStartIssue(age: ProcessInfo.processInfo.systemUptime - snapshotAt)
                ?? manual.manualVlaIssue(runtime: runtime, epoch: snapshot.epoch)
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
        guard !vlaBusy, launchIssue == nil, let task = taskCatalog.selected,
              let snapshot, let runtime = snapshot.validRuntime else { return }
        let request = VlaLaunch(task: task, epoch: snapshot.epoch, runtime: runtime, manualSession: snapshot.mode == .manual)
        launch = request
        poseIssue = nil
        vlaIssue = nil
        vlaTiming = nil
        checkVla(request, dispatch: false)
    }

    func sendN17() {
        guard canSendN17, let launch else { return }
        checkVla(launch, dispatch: true)
    }

    // Take a new snapshot for each user action. The second check authorizes
    // exactly one write to the already loaded child, never another launch.
    private func checkVla(_ request: VlaLaunch, dispatch: Bool) {
        guard let tunnel, let session else { clearVlaLaunch(); return }
        let g = generation, revision = stopRevision, task = request.task
        vlaPhase = dispatch ? .sending : .checking
        vlaCheck = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.vlaCheck = nil } }
            var instruction = ""
            if !dispatch && !task.trimmedInstruction.isEmpty {
                do {
                    instruction = try await Task.detached(priority: .userInitiated) {
                        try VlaInstruction.encode(task.trimmedInstruction)
                    }.value
                } catch {
                    if !Task.isCancelled { self.failVla(error.localizedDescription) }
                    return
                }
                guard !Task.isCancelled, self.launch == request else { return }
                guard !instruction.isEmpty else {
                    self.failVla("模型指令未成功编码，已取消启动。")
                    return
                }
            }
            if !dispatch && task.target == .local && !FileManager.default.isReadableFile(atPath: MacVla.tokenFile.path) {
                guard tunnel.command("N17-KEY") else {
                    self.failVla("本机 VLA 无法请求 API 凭据。")
                    return
                }
                for _ in 0..<30 {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    if FileManager.default.isReadableFile(atPath: MacVla.tokenFile.path) { break }
                }
            }
            guard !Task.isCancelled, g == self.generation, self.tunnel === tunnel else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let check: Snapshot
            do {
                check = try await session.send(.sample)
            } catch {
                if !Task.isCancelled { self.failVla("无法复核机载状态，未发送动作。") }
                return
            }
            guard !Task.isCancelled, g == self.generation, revision == self.stopRevision,
                  self.tunnel === tunnel, self.launch == request else { return }
            guard self.taskCatalog.selected == task, self.snapshot?.validRuntime == request.runtime,
                  self.snapshot?.epoch == request.epoch, check.validRuntime == request.runtime,
                  check.epoch == request.epoch else {
                self.failVla("任务或机载控制状态已变更，请重新启动。")
                return
            }
            if check.incompleteModelReset {
                self.failVla("模型摆位未完成，请检查双手并重新摆位。")
                return
            }
            let age = ProcessInfo.processInfo.systemUptime - started
            let currentIssue = request.manualSession ? check.manualVlaStartIssue(age: age) : check.vlaStartIssue(age: age)
            if let issue = self.launchIssue ?? currentIssue {
                self.failVla(issue)
                return
            }
            let args = "\(task.side.rawValue) \(request.epoch) \(request.runtime)"
            if dispatch {
                if request.manualSession {
                    do {
                        try await self.manual.authorizeVla(runtime: request.runtime, epoch: request.epoch,
                                                           profile: self.preparedProfile)
                    } catch {
                        guard !Task.isCancelled, self.launch == request else { return }
                        let detail: String
                        if case LinkError.refused(let message) = error { detail = message }
                        else { detail = "未确认机载上肢授权，请核对姿态和手动会话。" }
                        self.failVla(detail)
                        return
                    }
                    guard !Task.isCancelled, self.launch == request, self.vlaPhase == .sending else { return }
                    guard g == self.generation, revision == self.stopRevision, self.tunnel === tunnel,
                          (self.page ?? .dashboard).hostsManualControl, self.snapshot?.validRuntime == request.runtime,
                          self.snapshot?.epoch == request.epoch, !self.awaitingStop,
                          self.snapshot?.manualVlaStartIssue(age: ProcessInfo.processInfo.systemUptime - self.snapshotAt) == nil
                    else {
                        self.failVla("上肢授权期间机载状态变化，未发送动作。")
                        return
                    }
                }
                let sent = task.target == .local
                    ? self.localVla.send(side: task.side.rawValue, epoch: request.epoch, runtime: request.runtime)
                    : tunnel.command("N17-SEND \(args)")
                guard sent else { self.failVla("指令发送失败，请重新启动模型。"); return }
                self.vlaPhase = .executing
                self.record("VLA · 已向\(task.target.title)发送「\(task.name)」指令。")
            } else if task.target == .robot {
                let path = Data(task.modelPath.utf8).base64EncodedString()
                let suffix = instruction.isEmpty ? "" : " " + instruction
                guard tunnel.command("N17-PREPARE \(args) \(path)" + suffix) else {
                    self.failVla("无法启动机载 VLA，请检查 SSH 连接。")
                    return
                }
                self.vlaPhase = .loading
                self.record("机载 VLA · 正在加载「\(task.name)」。")
            } else {
                guard let port = (session as? RobotLink)?.port, let calibration = self.frontCalibration else {
                    self.failVla("请检查本机连接及相机标定。")
                    return
                }
                self.localVla.start(side: task.side.rawValue, modelPath: task.modelPath, instruction: instruction, port: port,
                                    epoch: request.epoch, runtime: request.runtime, calibration: calibration) { issue in
                    if let issue { self.failVla(issue); return }
                    self.vlaPhase = .loading
                    self.record("本机 VLA · 正在加载「\(task.name)」，标定 \(calibration.report.id)。")
                }
            }
        }
    }

    func reportFingerFault(_ warning: String) {
        // The status poll may follow a rejected prediction by one cycle.
        // Show the specific finger warning in place of a stale grant error.
        vlaIssue = nil
        record(warning, warning: true)
    }

    func manualVlaLost(_ issue: String) {
        guard manualVlaBusy, vlaPhase != .stopping else { return }
        failVla(issue)
    }

    private func failVla(_ message: String) {
        vlaIssue = message
        record(message, warning: true)
        stopN17()
    }

    private func clearVlaLaunch() {
        if launch?.manualSession == true { manual.releaseVla() }
        vlaCheck?.cancel()
        vlaCheck = nil
        launch = nil
        vlaPrompt = nil
        preparedProfile = nil
        vlaPhase = .idle
    }

    private func vlaExited() {
        if (vlaPhase == .loading || vlaPhase == .ready || vlaPhase == .sending) && vlaIssue == nil {
            vlaIssue = "模型进程已退出，未发送动作。请检查模型路径和执行器版本。"
        }
        clearVlaLaunch()
        record("VLA 已停止。")
    }

    // One-time controller activation, normally triggered by the first headset
    // follow. The Mac console may request it instead; the arms stay held.
    var canActivateLowLevelArms: Bool {
        guard let s = snapshot, s.canActivateArms == true, s.runtimeReady == false, s.ready,
              !s.locked, s.mode != .manual, !s.visionFollowing, !s.isReturning,
              s.activationPending != true, s.restartPending != true, s.fatal != true,
              !armActivationPending, !manualBlocked, !manual.busy,
              (0..<0.9).contains(ProcessInfo.processInfo.systemUptime - snapshotAt) else { return false }
        if let hardware = manual.status {
            guard hardware.runtimeId == s.validRuntime, hardware.epoch == UInt64(exactly: s.epoch),
                  hardware.hardwareKnown, hardware.lowLevel, !hardware.switching else { return false }
        }
        return true
    }
    func activateArms() {
        guard let session, live, !simulated, !armActivationPending, !vlaBusy, !awaitingStop,
              canActivateLowLevelArms,
              snapshot?.locked == false, snapshot?.activationPending != true else { return }
        let g = generation, revision = stopRevision
        armActivationPending = true
        record("请求启用双臂控制器。")
        Task { [weak self] in
            guard let self, g == self.generation else { return }
            defer { if g == self.generation { self.armActivationPending = false } }
            guard revision == self.stopRevision, !self.restartInProgress else { return }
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
        guard let launch, vlaPhase != .stopping else { return }
        if launch.manualSession { manual.releaseVla() }
        if vlaPhase == .checking {
            clearVlaLaunch()
            record("已取消 VLA 启动。")
            return
        }
        vlaCheck?.cancel()
        vlaCheck = nil
        vlaPhase = .stopping
        if launch.task.target == .local {
            localVla.stop()
        } else if tunnel?.command("N17-STOP") != true {
            record("未确认机载 VLA 已停止，请核查机载连接。", warning: true)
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
                guard !self.vlaBusy, !self.awaitingStop,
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
                      state.reason == "api_move" || state.reason == "api_move_done" ||
                        state.reason == "api_pose_warning" else {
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
        guard let launch, launch.task.target == .robot else { return }
        switch text {
        case "left", "right":
            // Spawn acknowledgement alone never enables the send button.
            if text != launch.task.side.rawValue { failVla("机载执行器启动了错误的任务。") }
        case "stopped": vlaExited()
        default:
            vlaIssue = "机载 VLA 启动失败，请核对机载部署。"
            record("机载 VLA 启动失败。", warning: true)
            vlaExited()
        }
    }

    private func appendVlaLog(_ text: String, source: VlaTarget) {
        guard let launch, launch.task.target == source else { return }
        if vlaPhase == .loading,
           let ready = VlaReady.parse(text, side: launch.task.side.rawValue, epoch: launch.epoch, runtime: launch.runtime) {
            let expected = launch.task.trimmedInstruction
            guard expected.isEmpty ? ready.instructionActive != true :
                    (ready.instructionActive == true && ready.prompt?.utf8.elementsEqual(expected.utf8) == true) else {
                failVla("执行器未确认所选指令，已取消启动。请检查两端的版本和语言资源。")
                return
            }
            guard (ready.controlProfile == nil || ready.controlProfile == "checkpoint-12000"),
                  !launch.task.modelPath.contains("checkpoint-12000") || ready.controlProfile == "checkpoint-12000"
            else {
                failVla("执行器未确认三相机模型，请核对模型路径和 PC2 执行器版本。")
                return
            }
            preparedProfile = ready.controlProfile
            detected12000 = ready.controlProfile == "checkpoint-12000" ? (launch.task, launch.runtime) : nil
            vlaPrompt = ready.prompt
            vlaPhase = .ready
            record("VLA · 「\(launch.task.name)」已就绪，等待发指令。")
        }
        if let timing = VlaResponse.timing(text) {
            vlaTiming = timing
        }
        if !(launch.manualSession && manual.status?.hasFingerFault == true),
           let failure = VlaResponse.failure(text, state: snapshot) {
            let message = (source == .robot ? "机载" : "本机") + " VLA · " + failure
            vlaIssue = message
            record(message, warning: true)
            if launch.manualSession { stopN17() }
        }
        let now = Date()
        let line = VlaLogLine(time: now, interval: lastVlaTime.map { now.timeIntervalSince($0) },
                              source: source.rawValue, text: text)
        lastVlaTime = now
        vlaLogLines.insert(line, at: 0)
        if vlaLogLines.count > 800 { vlaLogLines.removeLast() }
        do {
            try FileManager.default.createDirectory(at: Self.logsDirectory, withIntermediateDirectories: true)
            let file = Self.logsDirectory.appending(path: "vla-" + Self.dayFormat.string(from: now) + ".log")
            let row = Self.stampFormat.string(from: now)
                + (line.interval.map { String(format: " +%.2fs", $0) } ?? "")
                + " [" + source.rawValue + "] " + text + "\n"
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

extension Console {
    // Restart uses PC2's monotonic ticket, independent of joint feedback or
    // ownership. Never substitute the Mac clock or a cached motor sample.
    private func restartTargetMatches(_ target: RestartConfirmation, at now: Double) -> Bool {
        guard target.generation == generation, now < target.expires,
              live, !simulated, !expectsSimulation, (0..<0.9).contains(now - snapshotAt),
              let s = snapshot, s.validRuntime == target.runtime, s.epoch == target.epoch,
              (s.serviceRestartMs ?? 0) > 0, !restartInProgress else { return false }
        return true
    }

    func requestServiceRestart() {
        guard canRequestServiceRestart, let s = snapshot else { return }
        guard s.serviceRestartMs != nil else {
            restartNotice = "未收到重启票据，请更新 PC2 服务或检查服务托管配置。"
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let runtime = s.validRuntime, (1..<(1 << 53)).contains(s.epoch),
              (s.serviceRestartMs ?? 0) > 0, (0..<0.9).contains(now - snapshotAt) else {
            restartNotice = "等待 PC2 的最新状态，请稍后重新确认。"
            return
        }
        resumeConfirmation = nil
        exitControl = nil
        poseConfirmation = nil
        restartNotice = nil
        restartConfirmation = RestartConfirmation(generation: generation, runtime: runtime,
                                                   epoch: s.epoch, expires: now + 30)
    }

    func cancelServiceRestart() { restartConfirmation = nil }
    func dismissRestartNotice() {
        if restartAttempt == nil { restartNotice = nil }
    }

    func confirmServiceRestart(_ target: RestartConfirmation) async {
        guard restartConfirmation == target else { return }
        restartConfirmation = nil
        let now = ProcessInfo.processInfo.systemUptime
        guard restartTargetMatches(target, at: now), let session, let ticket = snapshot?.serviceRestartMs else {
            restartNotice = "重启确认已失效，请核对当前连接后重新确认。"
            return
        }
        cancelResume()
        cancelPoseRequest()
        restartAttempt = (target, now)
        restartNotice = "正在请求重启 PC2 服务…"
        record("操作员已确认现场支撑和清场，正在请求重启 PC2 服务。", warning: true)
        // Keep status polling and the priority stop path independent. A reply
        // can arrive after a new runtime is online. Never apply it as a status.
        do {
            let ack = try await session.send(.serviceRestart(runtime: target.runtime, epoch: target.epoch, ticket: ticket))
            guard restartAttempt?.target == target else { return }
            guard !ack.simulation, ack.validRuntime == target.runtime, ack.restartPending == true else {
                throw LinkError.invalid
            }
            restartNotice = "PC2 已受理重启，正在等待新服务并核对锁定状态…"
        } catch {
            guard restartAttempt?.target == target else { return }
            switch error {
            case LinkError.denied, LinkError.refused(_):
                if snapshot?.restartPending == true {
                    restartNotice = "PC2 已在重启，正在等待新服务并核对锁定状态…"
                } else {
                    finishServiceRestart("重启未受理。\(error.localizedDescription) 请核对最新状态。", warning: true)
                }
            default:
                restartNotice = "未收到有效的重启回执，继续核对 PC2 状态，不会自动重试。"
            }
        }
    }

    private func observeServiceRestart(_ state: Snapshot, started: Double) {
        if let target = restartConfirmation, !restartTargetMatches(target, at: lastResponse) {
            restartConfirmation = nil
            restartNotice = "机载状态变化或确认超时，已取消重启请求。"
        }
        guard let attempt = restartAttempt, started >= attempt.sent, lastResponse - started < 0.9,
              let runtime = state.validRuntime, runtime != attempt.target.runtime else { return }
        guard state.locked, state.mode == .stopped, state.restartPending == false,
              state.active == false, state.activationPending == false,
              state.moving == false, state.baseMoving == false, state.returning == false,
              !state.visionFollowing, !state.apiOnline else {
            finishServiceRestart("检测到新服务，未确认锁定及停止状态。请保持现场保护并核查。", warning: true)
            return
        }
        let message = state.reason == "maintenance_lock" ? "PC2 服务已重启，维护锁仍然生效。" :
            state.fatal == true ? "PC2 服务已重启，故障锁仍然生效。" : "PC2 服务已重启并锁定，控制器未激活。"
        finishServiceRestart(message + "原动作不会自动恢复。", warning: state.fatal == true)
    }

    private func checkRestartTimeouts() {
        let now = ProcessInfo.processInfo.systemUptime
        if let target = restartConfirmation, now >= target.expires {
            restartConfirmation = nil
            restartNotice = "重启确认已超时，请重新确认。"
        }
        if let attempt = restartAttempt, now - attempt.sent >= 60 {
            finishServiceRestart("未能确认 PC2 重启结果。请核查现场和连接，未自动重试。", warning: true)
        }
    }

    private func finishServiceRestart(_ message: String, warning: Bool) {
        restartAttempt = nil
        restartNotice = message
        record(message, warning: warning)
    }
}
