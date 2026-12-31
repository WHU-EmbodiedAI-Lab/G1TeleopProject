//
//  RobotLauncher.swift
//  G1Teleop
//
//  机器人端启动器（PC2 上的 g1_server，端口 8099）的客户端。
//
//  机载服务决定头显是否可以独立跟随。旧版本仍要求 Mac 在线。

import Foundation

/// 机器人端一次状态快照
struct RobotSnapshot: Decodable {
    var proc: String = "stopped"
    var ready: Bool = false
    var following: Bool = false
    var paused: Bool = false
    var recording: Bool = false
    var rawDir: String = ""
    var datasetDir: String = ""
    var rawEpisodes: Int = 0
    var lerobotEpisodes: Int = 0
    var error: String?
    var convertOK: Bool?
    let teleopPort: Bool
    let monitorOnly: Bool
    let version: String?
    let hb: SupervisorHeartbeat?
    let hbAge: Double?
    let hasServiceRestart: Bool
    let serviceRestart: ServiceRestartHeartbeat?
    // Decode display-only values separately. Bad BMS telemetry must never
    // invalidate the supervisor heartbeat or turn into a synthetic zero.
    let g1Battery: Int?
    var maintenanceLock: Bool { hb?.MAINTENANCE_LOCK == true }
    private enum ExtraKeys: String, CodingKey {
        case G1_BATTERY, SERVICE_RESTART_MS, G1_SUPERVISED, STOP, CONTROL_EPOCH
    }
    enum CodingKeys: String, CodingKey {
        case proc, ready, following, paused, recording, error
        case rawDir = "raw_dir"
        case datasetDir = "dataset_dir"
        case rawEpisodes = "raw_episodes"
        case lerobotEpisodes = "lerobot_episodes"
        case lastConvert = "last_convert"
        case teleopPort = "teleop_port"
        case version, hb
        case hbAge = "hb_age"
    }

    private struct ConvertBlock: Decodable { let ok: Bool? }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hb = try? c.decode(SupervisorHeartbeat.self, forKey: .hb)
        hbAge = try? c.decode(Double.self, forKey: .hbAge)
        let extras = try? c.nestedContainer(keyedBy: ExtraKeys.self, forKey: .hb)
        hasServiceRestart = extras?.contains(.SERVICE_RESTART_MS) == true
        serviceRestart = hasServiceRestart ? try? c.decode(ServiceRestartHeartbeat.self, forKey: .hb) : nil
        if let percent = try? extras?.decode(Double.self, forKey: .G1_BATTERY),
           percent.isFinite, (0...100).contains(percent) {
            g1Battery = Int(percent.rounded())
        } else {
            g1Battery = nil
        }
        proc = try c.decode(String.self, forKey: .proc)
        guard ["starting", "running", "stopped", "error"].contains(proc) else {
            throw DecodingError.dataCorruptedError(forKey: .proc, in: c, debugDescription: "未知的遥操服务状态")
        }
        ready = try c.decode(Bool.self, forKey: .ready)
        following = try c.decode(Bool.self, forKey: .following)
        paused = try c.decode(Bool.self, forKey: .paused)
        recording = try c.decode(Bool.self, forKey: .recording)
        // The monitor route omits teleop_port and strips the control fields.
        // Keep discovery strict for unrelated malformed responses.
        monitorOnly = !c.contains(.teleopPort) && extras?.contains(.G1_SUPERVISED) == true &&
            extras?.contains(.STOP) == true && extras?.contains(.CONTROL_EPOCH) == false
        teleopPort = monitorOnly ? false : try c.decode(Bool.self, forKey: .teleopPort)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        rawDir = (try? c.decode(String.self, forKey: .rawDir)) ?? ""
        datasetDir = (try? c.decode(String.self, forKey: .datasetDir)) ?? ""
        rawEpisodes = (try? c.decode(Int.self, forKey: .rawEpisodes)) ?? 0
        lerobotEpisodes = (try? c.decode(Int.self, forKey: .lerobotEpisodes)) ?? 0
        let rawError: String? = (try? c.decodeIfPresent(String.self, forKey: .error)) ?? nil
        error = (rawError?.isEmpty == false) ? rawError : nil
        let block: ConvertBlock? = (try? c.decodeIfPresent(ConvertBlock.self, forKey: .lastConvert)) ?? nil
        convertOK = block?.ok
    }
}

/// A status readout can explain a denial, never grant control. Its deadline
/// remains valid during a lock, unlike the shorter-lived follow permission.
struct RobotPanelStatus {
    let expires: Double
    let pollExpires: Double
    let battery: Int?
    let unavailable: String?
    let independentVision: Bool
    private let tracking: String?
    private let operatorStopped: Bool
    private let takeover: Bool

    init(_ s: RobotSnapshot, startedAt: Double, now: Double) {
        // Service actions use the HTTP poll's age, never the motion sample's age.
        pollExpires = startedAt <= now ? startedAt + 0.7 : -.infinity
        guard s.proc == "running", s.teleopPort,
              let h = s.hb, h.G1_SUPERVISED, let age = s.hbAge,
              age.isFinite, age >= 0, startedAt <= now, startedAt + 0.7 - age > now,
              (1...VisionGate.maxID).contains(h.CONTROL_EPOCH),
              (1...VisionGate.maxID).contains(h.CONTROL_SAMPLE),
              ["stopped", "hold", "vision", "api", "manual"].contains(h.CONTROL_PHASE)
        else {
            expires = -.infinity
            independentVision = false
            operatorStopped = false
            takeover = false
            battery = nil
            tracking = nil
            if s.monitorOnly {
                unavailable = "PC2 仅返回监看状态，请核对头显 IP 和机载配对地址"
            } else if s.proc != "running" || !s.teleopPort {
                unavailable = "PC2 遥操服务未就绪"
            } else if s.hb?.G1_SUPERVISED != true {
                unavailable = "缺少机载状态，请核对头显 IP 和机载配置"
            } else {
                unavailable = "PC2 状态已过期或不完整"
            }
            return
        }
        expires = startedAt + 0.7 - age
        battery = s.g1Battery
        operatorStopped = h.MAC_ESTOP == true && h.LOCKED && h.CONTROL_PHASE == "stopped" &&
            !h.START && !s.following && h.RETURNING != true && h.FATAL != true && !s.maintenanceLock && !h.STOP
        takeover = h.apiTakeover && !h.stopped && h.RESTART_PENDING != true
        independentVision = h.independentVision && !h.stopped && h.RESTART_PENDING != true
        if !h.visionSource || !h.permitsVision || h.stopped || h.RESTART_PENDING == true {
            tracking = nil
        } else if h.RETURN_STATE == "interrupted" && !h.START && h.RETURNING != true && !h.TRACKING_FRESH {
            tracking = h.interruptedReturnNotice
        } else if h.TRACKING_HOLD == true {
            tracking = s.following ? "双手追踪短暂中断，保持上一帧目标" : "跟随已暂停，请手动重新准备双手"
        } else if h.TRACKING_RECOVERY == true {
            tracking = "正在平稳恢复双手追踪"
        } else {
            tracking = nil
        }
        if operatorStopped {
            unavailable = h.stopNotice
        } else if h.RESTART_PENDING == true {
            unavailable = "PC2 正在重启遥操服务"
        } else if let reason = h.stopNotice ?? h.connectionIssue {
            unavailable = reason
        } else if h.START != s.following {
            unavailable = "跟随状态正在同步"
        } else if !s.following && h.INITIALIZING {
            unavailable = "PC2 正在初始化"
        } else if !s.following && h.RETURN_STATE == "interrupted" && !h.HOLD_CONFIRMED {
            unavailable = h.interruptedReturnNotice
        } else if !s.following && (!s.ready || !h.READY) {
            unavailable = "PC2 尚未准备好，请核对机载反馈"
        } else if s.following && !h.TRACKING_FRESH {
            unavailable = "PC2 未收到有效双手追踪"
        } else {
            unavailable = nil
        }
    }

    func batteryPercent(at now: Double) -> Int? { now < expires ? battery : nil }
    func emergencyStopped(at now: Double) -> Bool { now < expires && operatorStopped }
    func canTakeOverAPI(at now: Double) -> Bool { now < expires && takeover }
    func trackingNotice(at now: Double) -> String? { now < expires ? tracking : nil }
    func reason(at now: Double) -> String? {
        if expires.isFinite && now >= expires { return "PC2 状态已过期" }
        return unavailable
    }
}

/// Bind a rendered action to the same PC2 process and control generation.
/// Use the latest sample from that generation when the button is tapped.
struct RuntimeIdentity: Equatable {
    let endpointRevision: Int
    let runtimeID: Int
    let epoch: Int
}

/// Saving a pose is independent of recording a dataset. A previous saved pose,
/// even in the same runtime, must never acknowledge a new request.
struct HomeCapture: Equatable {
    let identity: RuntimeIdentity
    let previousRevision: Int
    let sample: Int
    let expires: Double

    init?(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) {
        guard now < panel.expires, let h = s.hb, h.CAN_SET_HOME == true,
              h.CONTROL_PHASE == "vision", h.permitsVision, !h.stopped,
              h.HOME_SAVING == false, h.RESTART_PENDING != true, !h.INITIALIZING,
              h.START, s.following, s.ready, h.READY, h.TRACKING_FRESH,
              !s.recording, h.RECORD_RUNNING == false, h.RETURNING == false,
              let runtime = h.RUNTIME_ID, (1...VisionGate.maxID).contains(runtime),
              let prior = h.HOME_REVISION, (0...VisionGate.maxID).contains(prior) else { return nil }
        identity = RuntimeIdentity(endpointRevision: revision, runtimeID: runtime, epoch: h.CONTROL_EPOCH)
        previousRevision = prior
        sample = h.CONTROL_SAMPLE
        expires = panel.expires
    }

    func path(pressed: RuntimeIdentity, now: Double) -> String? {
        guard pressed == identity, now < expires - 0.25 else { return nil }
        return "/cmd?c=CMD_SET_HOME.\(identity.epoch).\(sample)"
    }

    enum Outcome { case pending, saved, failed, unknown }
    func outcome(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double,
                 acceptedRevision: Int) -> Outcome {
        guard revision == identity.endpointRevision, acceptedRevision > previousRevision,
              acceptedRevision <= VisionGate.maxID else { return .unknown }
        guard now < panel.expires, let h = s.hb else { return .pending }
        guard h.RUNTIME_ID == identity.runtimeID else { return .unknown }
        if h.HOME_SAVING == true { return .pending }
        if h.HOME_SAVE_ERROR == true { return .failed }
        guard let current = h.HOME_REVISION else { return .unknown }
        if current < acceptedRevision { return .pending }
        return current == acceptedRevision && h.HOME_CUSTOM == true &&
            h.HOME_AVAILABLE == true && h.HOME_SAVING == false ? .saved : .unknown
    }
}

/// An explicit request to end an operator emergency stop. It never arms the hands.
struct StandbyResume: Equatable {
    let identity: RuntimeIdentity
    private let sample: Int
    private let expires: Double

    init?(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) {
        guard panel.emergencyStopped(at: now), let h = s.hb, let runtime = h.RUNTIME_ID,
              (1...VisionGate.maxID).contains(runtime), h.G1_SUPERVISED,
              h.MAC_STOP_ONLY == true, h.VISION_INDEPENDENT == true, h.MAC_ESTOP == true,
              h.CAN_RESUME == true, h.LOCKED, h.CONTROL_PHASE == "stopped", !h.STOP,
              h.READY, s.ready, h.FATAL != true,
              h.MAINTENANCE_LOCK == false, h.RESTART_PENDING == false,
              !s.recording, h.RECORD_RUNNING == false, !h.START, !s.following,
              !h.INITIALIZING, h.RETURNING == false else { return nil }
        identity = RuntimeIdentity(endpointRevision: revision, runtimeID: runtime, epoch: h.CONTROL_EPOCH)
        sample = h.CONTROL_SAMPLE
        expires = panel.expires
    }

    func path(pressed: RuntimeIdentity, now: Double) -> String? {
        guard identity == pressed, now < expires - 0.25 else { return nil }
        return "/cmd?c=CMD_RESUME.\(identity.epoch).\(sample)"
    }

    /// An HTTP acknowledgement alone does not establish standby.
    func completed(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) -> Bool {
        guard revision == identity.endpointRevision, now < panel.expires, panel.reason(at: now) == nil,
              let h = s.hb, h.RUNTIME_ID == identity.runtimeID, h.MAC_STOP_ONLY == true,
              h.MAC_ESTOP == false, !h.stopped, h.independentVision,
              h.CONTROL_EPOCH == identity.epoch % VisionGate.maxID + 1,
              h.RESTART_PENDING == false, !h.START, !s.following, !h.INITIALIZING,
              h.RETURNING == false, !s.recording, h.RECORD_RUNNING == false else { return false }
        return true
    }
}

/// Decode independently of SupervisorHeartbeat. Without a valid CONTROL_SAMPLE
/// all motion remains unavailable, but PC2 can still issue a restart ticket.
struct ServiceRestartHeartbeat: Decodable {
    let G1_SUPERVISED, RESTART_PENDING: Bool
    let RUNTIME_ID, CONTROL_EPOCH, SERVICE_RESTART_MS: Int
    let CONTROL_PHASE: String?
    let LOCKED, MAC_ESTOP, MAINTENANCE_LOCK, FATAL: Bool?
    let START, STOP, INITIALIZING, RETURNING, RECORD_RUNNING, RUNTIME_READY: Bool?
    let MOVING, HEAD_FOLLOW, MODE_SWITCHING: Bool?

    var valid: Bool {
        G1_SUPERVISED && !RESTART_PENDING && (1...VisionGate.maxID).contains(SERVICE_RESTART_MS) &&
        (1...VisionGate.maxID).contains(RUNTIME_ID) && (1...VisionGate.maxID).contains(CONTROL_EPOCH)
    }

    var lockedAfterRestart: Bool {
        valid && LOCKED == true && CONTROL_PHASE == "stopped" &&
        (MAC_ESTOP == true || MAINTENANCE_LOCK == true || FATAL == true) &&
        STOP == false && START == false && INITIALIZING == false && RETURNING == false &&
        RECORD_RUNNING == false && RUNTIME_READY == false &&
        MOVING != true && HEAD_FOLLOW != true && MODE_SWITCHING != true
    }
}

struct RuntimeRestart: Equatable {
    struct Identity: Equatable {
        let runtime: RuntimeIdentity
        let service: Bool
    }

    let identity: Identity
    private let token: Int
    private let expires: Double

    init?(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) {
        if s.hasServiceRestart {
            // A missing motor sample, stale DDS feedback or inactive teleop port
            // must not block service maintenance. Never downgrade a bad ticket.
            guard now < panel.pollExpires, let h = s.serviceRestart, h.valid else { return nil }
            let runtime = RuntimeIdentity(endpointRevision: revision, runtimeID: h.RUNTIME_ID, epoch: h.CONTROL_EPOCH)
            identity = Identity(runtime: runtime, service: true)
            token = h.SERVICE_RESTART_MS
            expires = panel.pollExpires
            return
        }
        guard panel.reason(at: now) == nil, now < panel.expires,
              let h = s.hb, let runtime = h.RUNTIME_ID, (1...VisionGate.maxID).contains(runtime),
              h.CAN_RESTART == true, h.RESTART_PENDING == false, h.permitsVision,
              h.CONTROL_PHASE == "vision", !h.LOCKED, !h.STOP, !s.maintenanceLock,
              !s.recording, h.RECORD_RUNNING == false, !h.START, !s.following,
              !h.INITIALIZING, !h.HOLD_CONFIRMED, h.RUNTIME_READY != true,
              h.RETURNING == false, !h.TRACKING_FRESH, h.TRACKING_HOLD != true,
              h.TRACKING_RECOVERY != true else { return nil }
        let legacy = RuntimeIdentity(endpointRevision: revision, runtimeID: runtime, epoch: h.CONTROL_EPOCH)
        identity = Identity(runtime: legacy, service: false)
        token = h.CONTROL_SAMPLE
        expires = panel.expires
    }

    func valid(at now: Double) -> Bool { now < expires }

    func path(confirmed: Identity, now: Double) -> String? {
        guard confirmed == identity, valid(at: now) else { return nil }
        let runtime = identity.runtime
        if identity.service {
            return "/cmd?c=CMD_SERVICE_RESTART.\(runtime.runtimeID).\(runtime.epoch).\(token)"
        }
        return "/cmd?c=CMD_RESTART.\(runtime.epoch).\(token)"
    }

    /// Only a fresh poll of a different, locked and inactive process can
    /// confirm success. A command response only reports acceptance.
    struct Attempt: Equatable {
        let identity: Identity
        let startedAt: Double

        func expired(at now: Double) -> Bool { now >= startedAt + 60 }

        func completed(_ s: RobotSnapshot, panel: RobotPanelStatus,
                       revision: Int, pollStarted: Double, now: Double) -> Bool {
            guard identity.runtime.endpointRevision == revision, startedAt <= pollStarted,
                  !expired(at: now), !s.following, !s.recording else { return false }
            if identity.service {
                guard now < panel.pollExpires, let h = s.serviceRestart else { return false }
                return h.RUNTIME_ID != identity.runtime.runtimeID && h.lockedAfterRestart
            }
            guard now < panel.expires, let h = s.hb,
                  let runtime = h.RUNTIME_ID, (1...VisionGate.maxID).contains(runtime),
                  runtime != identity.runtime.runtimeID, s.maintenanceLock, h.LOCKED,
                  h.CONTROL_PHASE == "stopped", h.RESTART_PENDING == false,
                  !h.STOP, !h.START, !h.INITIALIZING, h.RETURNING == false,
                  h.RECORD_RUNNING != true, h.RUNTIME_READY != true else { return false }
            return true
        }
    }
}

struct RobotReply: Decodable {
    let ok: Bool?
    let msg: String?
    let homeRevision: Int?
    let reason: String?
    var movementRejection: String? {
        guard ok == false else { return nil }
        if let detail = msg?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty && detail != "unavailable" {
            return detail
        }
        if let reason, !reason.isEmpty { return "PC2 拒绝请求（\(reason)）" }
        return "PC2 未接受请求，请核对当前控制权和追踪状态。"
    }
    enum CodingKeys: String, CodingKey {
        case ok, msg, reason
        case homeRevision = "home_revision"
    }
}

/// 极简 HTTP 客户端（不引第三方库）
private final class LocalServiceDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct RobotClient: Sendable {
    enum AccessError: Error { case forbidden }
    static let session = URLSession(configuration: .ephemeral, delegate: LocalServiceDelegate(), delegateQueue: nil)

    // The stop request cannot wait behind a slow status, motion or recording request.
    private static let stopSession = URLSession(configuration: .ephemeral, delegate: LocalServiceDelegate(), delegateQueue: nil)
    static let emergencyPath = "/cmd?c=CMD_ESTOP"

    var host: String
    var port: Int

    private func url(_ path: String) -> URL? {
        URL(string: "http://\(host):\(port)\(path)")
    }

    func makeRequest(_ path: String, method: String, timeout: TimeInterval, body: Data? = nil,
                     power: VisionPower? = nil) throws -> URLRequest {
        guard let url = url(path) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let power, path == "/state", method == "GET", url.path == "/state",
           url.host == host, url.port == port, url.user == nil, url.password == nil,
           url.query == nil, url.fragment == nil {
            req.setValue(power.wire, forHTTPHeaderField: "X-G1-Vision-Power")
        }
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        req.setValue("close", forHTTPHeaderField: "Connection")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func request(_ path: String, method: String, timeout: TimeInterval, body: Data? = nil,
                         power: VisionPower? = nil) async throws -> Data {
        #if os(visionOS)
        let begin = ContinuousClock.now
        let operation = TeleopDiagnostics.operation(path)
        let poll = operation == "/state" || operation == "/health"
        if !poll { TeleopDiagnostics.record("request", "\(method) \(operation)") }
        #endif
        do {
            let req = try makeRequest(path, method: method, timeout: timeout, body: body, power: power)
            let (data, resp) = try await Self.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode
            #if os(visionOS)
            if !poll || status != 200 || data.count >= 256 * 1024 {
                let reply = data.count < 256 * 1024 ? try? JSONDecoder().decode(RobotReply.self, from: data) : nil
                let ok = reply?.ok.map { String($0) } ?? "-"
                TeleopDiagnostics.record("response", "\(operation) HTTP=\(status ?? -1) bytes=\(data.count) elapsed=\(begin.duration(to: .now)) ok=\(ok) reason=\(TeleopDiagnostics.code(reply?.reason ?? reply?.msg))")
            }
            #endif
            if status == 403 { throw AccessError.forbidden }
            guard status == 200, data.count < 256 * 1024 else { throw URLError(.badServerResponse) }
            return data
        } catch {
            #if os(visionOS)
            TeleopDiagnostics.record("network", "\(operation) error=\((error as NSError).code) elapsed=\(begin.duration(to: .now))")
            #endif
            throw error
        }
    }

    func emergencyStop() async -> RobotReply? {
        guard let req = try? makeRequest(Self.emergencyPath, method: "POST", timeout: 0.7),
              let (data, response) = try? await Self.stopSession.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 256 * 1024 else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }

    func setMotion(_ ticket: VisionMotion, confirmed: VisionMotion.Confirmation) async -> RobotReply? {
        guard !Task.isCancelled,
              let path = ticket.path(confirmed, now: ProcessInfo.processInfo.systemUptime) else { return nil }
        return await motionReply(path, method: "POST", timeout: 0.7)
    }

    func stopHeadFollow() async -> RobotReply? {
        guard let data = try? await request("/cmd?c=CMD_HEAD_OFF", method: "POST", timeout: 0.5) else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }

    func captureHome(_ ticket: HomeCapture, pressed: RuntimeIdentity) async -> RobotReply? {
        guard !Task.isCancelled,
              let path = ticket.path(pressed: pressed, now: ProcessInfo.processInfo.systemUptime),
              let data = try? await request(path, method: "POST", timeout: 1.2) else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }

    func health() async -> Bool {
        guard let data = try? await request("/health", method: "GET", timeout: 2) else { return false }
        struct Health: Decodable { let ok: Bool }
        return (try? JSONDecoder().decode(Health.self, from: data))?.ok == true
    }

    func state(power: VisionPower? = nil) async -> RobotSnapshot? {
        try? await readState(power: power)
    }

    func readState(power: VisionPower?) async throws -> RobotSnapshot {
        let data = try await request("/state", method: "GET", timeout: 0.4, power: power)
        do { return try JSONDecoder().decode(RobotSnapshot.self, from: data) }
        catch {
            #if os(visionOS)
            TeleopDiagnostics.record("decode", "state failed bytes=\(data.count) error=\((error as NSError).code)")
            #endif
            throw error
        }
    }

    func post(_ path: String, timeout: TimeInterval = 5) async -> RobotReply? {
        guard path == "/record/start" || path == "/record/stop" else { return nil }
        guard let data = try? await request(path, method: "POST", timeout: timeout) else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }

    func command(_ command: FollowCommand) async -> RobotReply? {
        guard !Task.isCancelled else { return nil }
        return await motionReply(command.path, method: command.method, timeout: 0.4)
    }

    static let deniedMessage = "PC2 拒绝访问（HTTP 403），请核对头显 IP 和机载配对地址"

    private func motionReply(_ path: String, method: String, timeout: TimeInterval) async -> RobotReply? {
        do {
            let data = try await request(path, method: method, timeout: timeout)
            return try JSONDecoder().decode(RobotReply.self, from: data)
        } catch AccessError.forbidden {
            return RobotReply(ok: false, msg: Self.deniedMessage, homeRevision: nil, reason: "http_403")
        } catch { return nil }
    }

    func resume(_ ticket: StandbyResume, pressed: RuntimeIdentity) async -> RobotReply? {
        guard !Task.isCancelled,
              let path = ticket.path(pressed: pressed, now: ProcessInfo.processInfo.systemUptime),
              let data = try? await request(path, method: "POST", timeout: 2) else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }

    func restart(_ ticket: RuntimeRestart, confirmed: RuntimeRestart.Identity) async -> RobotReply? {
        guard !Task.isCancelled,
              let path = ticket.path(confirmed: confirmed, now: ProcessInfo.processInfo.systemUptime),
              let data = try? await request(path, method: "POST", timeout: 2) else { return nil }
        return try? JSONDecoder().decode(RobotReply.self, from: data)
    }
}

// Appended to RobotLauncher.swift in the independent review build.
// Foundation only. The state machine can be exercised on macOS without ARKit.
import Foundation

struct SupervisorHeartbeat: Decodable {
    let G1_SUPERVISED, LOCKED, HOLD_CONFIRMED, START, READY, STOP: Bool
    let MAC_ONLINE, MAC_STOP_ONLY, MAC_ESTOP, MAINTENANCE_LOCK, FATAL: Bool?
    let TRACKING_FRESH, INITIALIZING: Bool
    let CONTROL_PHASE: String
    let CONTROL_EPOCH, CONTROL_SAMPLE: Int
    // An older bridge can still pause in place, never initiate a return.
    let RETURNING, CAN_PAUSE_HOME, HOME_AVAILABLE: Bool?
    let CAN_PAUSE_MODEL, CAN_PAUSE_SIDES: Bool?
    let RETURN_STATE: String?
    let RETURN_HEAD_SUPPORTED: Bool?
    let CAN_ESTOP: Bool?
    let ESTOP_SOURCE: String?
    let CAN_SET_HOME, HOME_CUSTOM, HOME_SAVING, HOME_SAVE_ERROR: Bool?
    let HOME_REVISION: Int?
    let CAN_RESTART, RESTART_PENDING, RECORD_RUNNING, RUNTIME_READY: Bool?
    let RUNTIME_ID: Int?
    let TRACKING_HOLD, TRACKING_RECOVERY: Bool?
    let VISION_INDEPENDENT, CAN_RESUME, AUTO_API: Bool?
    let MANUAL_MODE, PENDING_MODE: String?
    let CONTROL_REASON, GAIT_REASON, MODE_ISSUE, MODE_PROGRESS: String?
    let CAN_VISION, HEAD_FOLLOW, MODE_SWITCHING, VISION_OWNS_MODE: Bool?
    let VISION_CAN_TAKEOVER, MOVING: Bool?
    let MODE_CONTROL_V2, MANUAL_READY: Bool?
    let TRACKING_BUSY_REJECTIONS, TRACKING_REPLACEMENTS, TRACKING_REPLACEMENT_STOPS: Int?
    let FINGER_FAULT_MASK: Int?
    let VISION_ARMS_ONLY: Bool?
    let VISION_START_ISSUE, VISION_START_CODE: String?
    let VISION_TARGET_FRESH: Bool?

    var fingerIssue: String? {
        guard let mask = FINGER_FAULT_MASK, mask != 0 else { return nil }
        guard (1...4095).contains(mask) else { return "手指故障状态异常" }
        let labels = ["拇指弯曲", "拇指辅助旋转", "食指", "中指", "无名指", "小指"]
        let joints = (0..<12).filter { mask & (1 << $0) != 0 }.map { index in
            (index < 6 ? "左" : "右") + labels[index % 6] + "（#\(29 + index)）"
        }
        return joints.joined(separator: "、") + (armsOnly ? "已隔离" : "报告异常")
    }

    var armsOnly: Bool {
        VISION_ARMS_ONLY == true && VISION_OWNS_MODE == true && HEAD_FOLLOW == false && MOVING == false &&
        (1...4095).contains(FINGER_FAULT_MASK ?? 0) && ["upper", "mobile"].contains(MANUAL_MODE ?? "")
    }

    // A manual session must belong to this headset before preparing hands.
    // Older PC2 builds could advertise CAN_VISION under a Mac lease.
    var manualVision: Bool {
        CONTROL_PHASE == "manual" && VISION_OWNS_MODE == true && CAN_VISION == true &&
        MODE_SWITCHING == false && PENDING_MODE == nil &&
        (MODE_CONTROL_V2 != true || MANUAL_READY == true) &&
        VISION_INDEPENDENT == true && ["upper", "mobile", "full"].contains(MANUAL_MODE ?? "") &&
        (((FINGER_FAULT_MASK ?? 0) == 0 && VISION_ARMS_ONLY != true) || armsOnly)
    }
    var visionSource: Bool { CONTROL_PHASE == "vision" || manualVision }

    // Only legacy deployments may use a Mac lease. In the stop-only profile,
    // even a stale MAC_ONLINE=true cannot stand in for independent operation.
    var independentVision: Bool { CONTROL_PHASE == "vision" && VISION_INDEPENDENT == true }
    // API keeps control through preparation. Only a fresh CMD_START can
    // switch the active source, and its acknowledgement must report vision.
    var apiTakeover: Bool {
        CONTROL_PHASE == "api" && MAC_STOP_ONLY == true && VISION_INDEPENDENT == true &&
        AUTO_API == true && !START && RETURNING != true
    }
    var permitsVision: Bool {
        guard MODE_SWITCHING != true else { return false }
        if CONTROL_PHASE == "manual" { return manualVision }
        guard (MANUAL_MODE == nil || MANUAL_MODE == "off"), (FINGER_FAULT_MASK ?? 0) == 0,
              VISION_ARMS_ONLY != true else { return false }
        return independentVision || apiTakeover || (MAC_STOP_ONLY != true && MAC_ONLINE == true && CONTROL_PHASE == "vision")
    }
    var stopped: Bool {
        STOP || LOCKED || CONTROL_PHASE == "stopped" || MAC_ESTOP == true || MAINTENANCE_LOCK == true || FATAL == true
    }
    var emergencyDescription: String { ESTOP_SOURCE == "vision" ? "头显已急停" : "Mac 已急停" }
    var interruptedReturnNotice: String {
        HOLD_CONFIRMED ? "追踪中断，回位已取消。请重新准备双手，再选择跟随或回位。" :
            "追踪中断，回位已取消。双臂持位未确认，请核对现场。"
    }
    var stopNotice: String? {
        if STOP { return "PC2 正在停机，请核实机器人状态" }
        if FATAL == true { return "PC2 报告故障，请现场核查" }
        if MAC_ESTOP == true {
            if RUNTIME_READY == false && CAN_RESUME == true {
                return emergencyDescription + "，双臂未启动"
            }
            return emergencyDescription + (HOLD_CONFIRMED ? "，双臂持位已确认" : "，双臂持位未确认")
        }
        if MAINTENANCE_LOCK == true { return "PC2 处于维护状态，请现场复核" }
        if stopped { return "G1 已停止，请现场核查机载状态" }
        return nil
    }
    var smoothing: Bool { MODE_PROGRESS == "handoff_smoothing" || GAIT_REASON == "handoff_smoothing" }
    var connectionIssue: String? {
        if MODE_SWITCHING == true {
            if smoothing { return "关节正在平滑对齐，请保持头姿追踪，等待停稳" }
            return "模式切换中，请等待 PC2 就绪"
        }
        if CONTROL_PHASE == "manual", !manualVision {
            if INITIALIZING || (MODE_CONTROL_V2 == true && MANUAL_READY != true) {
                return "当前模式尚未就绪，请等待 PC2 确认"
            }
            if MANUAL_MODE == "sport" { return "原厂步态不支持上肢跟随，请先在模式栏切换" }
            if let issue = VISION_START_ISSUE, !issue.isEmpty { return issue }
            if let fingerIssue { return fingerIssue + "，等待 PC2 确认仅双臂跟随条件" }
            if VISION_CAN_TAKEOVER == true { return "请在模式栏确认接管，再准备双手" }
            return VISION_OWNS_MODE == true ? "头显已接管，等待 PC2 确认上肢就绪" : "请等待当前控制端释放上肢并确认就绪"
        }
        if CONTROL_PHASE != "manual", let fingerIssue {
            return fingerIssue + "，请在停稳后选择「仅上肢」或「站立 + 上肢」并确认接管"
        }
        if CONTROL_PHASE == "api" && !apiTakeover { return "API 正在控制，头显跟随不可用" }
        if CONTROL_PHASE == "hold" { return "原位保持中，头显跟随不可用" }
        if !permitsVision { return "PC2 未启用头显独立遥操，请核对机载配置" }
        return nil
    }
}

// Explanations only. Call after the existing stream/heartbeat checks reject
// a frame. A PC2 observation alone cannot tell us what happened inside ARKit.
enum UplinkObservation {
    static func anchor(left: Bool, removed: Bool, tracked: Bool, skeleton: Bool,
                       timestamp: Double, previous: Double) -> String {
        let side = left ? "左手" : "右手"
        if removed { return side + "锚点已移除" }
        if !tracked { return side + "追踪丢失" }
        if !skeleton { return side + "缺少骨骼数据" }
        if !timestamp.isFinite || timestamp < previous { return side + "时间戳异常" }
        return side + "更新间隔超过 150 ms"
    }

    static func staleHands(left: Double, right: Double, now: Double) -> String? {
        let l = VisionGate.freshPair(left: left, right: left, now: now)
        let r = VisionGate.freshPair(left: right, right: right, now: now)
        guard !l || !r else { return nil }
        let side = l ? "右手" : (r ? "左手" : "双手")
        return side + "采样时间超出 150 ms 有效范围"
    }

    static func status(_ snapshot: RobotSnapshot, expired: Bool) -> String {
        guard snapshot.proc == "running", snapshot.teleopPort else { return "PC2 遥操服务不可用" }
        guard let hb = snapshot.hb, hb.G1_SUPERVISED else { return "PC2 控制状态无效" }
        if hb.MAC_ESTOP == true { return hb.emergencyDescription }
        if let reason = hb.stopNotice ?? hb.connectionIssue { return reason }
        if expired { return "PC2 状态已过期" }
        if !hb.TRACKING_FRESH { return "PC2 未收到有效追踪数据" }
        if !snapshot.following && hb.RETURNING != true { return "PC2 未在跟随或回位" }
        return "PC2 会话状态与本次请求不符"
    }
}

enum ReturnPose: String, CaseIterable {
    case home = "HOME", model = "MODEL", sides = "SIDES"

    var title: String {
        switch self {
        case .home: return "回位"
        case .model: return "胸前摆位"
        case .sides: return "垂臂两侧"
        }
    }
}

enum FollowCommand: Equatable {
    case start(epoch: Int, sample: Int)
    case startArms(epoch: Int, sample: Int)
    case pause
    case pauseHome(epoch: Int, sample: Int, pose: ReturnPose = .home)

    var wire: String {
        switch self {
        case .start(let epoch, let sample): return "CMD_START.\(epoch).\(sample)"
        case .startArms(let epoch, let sample): return "CMD_START_ARMS.\(epoch).\(sample)"
        case .pause: return "CMD_PAUSE"
        case .pauseHome(let epoch, let sample, let pose): return "CMD_PAUSE_\(pose.rawValue).\(epoch).\(sample)"
        }
    }

    var method: String {
        if case .pauseHome = self { return "POST" }
        return "GET"
    }
    var path: String { "/cmd?c=\(wire)" }
}

/// A faster send loop is not new hand tracking. Consume each pair once,
/// including across a transport reconnect or a renewed authorization.
struct HandPairClock {
    private var left: Double = -.infinity
    private var right: Double = -.infinity

    mutating func take(left: Double, right: Double, now: Double) -> Bool {
        guard VisionGate.freshPair(left: left, right: right, now: now),
              left > self.left, right > self.right else { return false }
        self.left = left
        self.right = right
        return true
    }
}

/// A 250 ms tracking heartbeat is too old to authorize a manual start.
struct StartUplink {
    let connection: Int
    let generation: Int
    let left: Double
    let right: Double
    let head: Double

    func valid(now: Double, connection: Int, generation: Int) -> Bool {
        self.connection == connection && self.generation == generation &&
        VisionGate.freshPair(left: left, right: right, now: now) && (0...0.150).contains(now - head)
    }
}

struct VisionGate {
    struct ReturnHead {
        let runtime: Int
        let epoch: Int
        let connection: Int
    }
    enum Stage { case idle, prepared, requesting, active, requestingReturn, returning }
    static let maxID = (1 << 53) - 1
    private(set) var stage = Stage.idle
    private(set) var phase = ""
    private(set) var initializing = false
    private(set) var supervisorFreshUntil = -Double.infinity
    private var epoch = 0
    private var sample = 0
    private var firstSample = 0
    private var manualRuntime: Int?
    private var eligibility = false
    private var serverFollowing = false
    private var serverReturning = false
    private(set) var supportsReturn = false
    private(set) var supportsPresets = false
    private var allowedPoses = Set<ReturnPose>()
    private(set) var requestedPose: ReturnPose?
    private var accepted = false
    // Until PC2 acknowledges, keep publishing the already authorized live
    // hands. Scoped head frames are harmless before the next epoch exists.
    var needsHandStream: Bool { returnHead == nil || (stage == .requestingReturn && !accepted) }
    func returnIdentity(endpoint: Int) -> RuntimeIdentity? {
        guard let runtime = headRuntime else { return nil }
        return RuntimeIdentity(endpointRevision: endpoint, runtimeID: runtime, epoch: epoch)
    }
    private var serverHeld = false
    private var returningFromHold = false
    private var headRuntime: Int?
    private(set) var returnHead: ReturnHead?
    var supportsReturnHead: Bool { headRuntime != nil }
    private(set) var homeCustom = false
    private(set) var homeAvailable: Bool?
    private(set) var returnState: String?
    private(set) var returnOutcome: String?
    private var trackingFresh = false
    private(set) var armsOnly = false
    private var supportsRecovery = false
    private var handGeneration = -1
    private var acknowledgeBefore = -Double.infinity

    var armed: Bool { stage != .idle }
    // Preparing hands streams observations only. Selecting a mode cancels
    // that preparation, never a pending start, an active follow or a return.
    var allowsModeSelection: Bool {
        (stage == .idle || stage == .prepared) && !serverFollowing && !serverReturning
    }

    static func freshPair(left: Double, right: Double, now: Double) -> Bool {
        (0...0.150).contains(now - left) && (0...0.150).contains(now - right)
    }

    func available(_ now: Double) -> Bool { eligibility && now < supervisorFreshUntil }
    func following(_ now: Double) -> Bool { available(now) && serverFollowing }
    func showsFollowToolbar(_ now: Double) -> Bool {
        stage == .active && following(now) && !initializing && !returning(now)
    }
    func returning(_ now: Double) -> Bool { serverReturning && now < supervisorFreshUntil }
    var returnRequested: Bool { stage == .requestingReturn || stage == .returning }
    func canReturn(_ now: Double, pose: ReturnPose = .home) -> Bool {
        let supervised = (stage == .active && following(now)) || (stage == .prepared && serverHeld && startable(now))
        return supervised && trackingFresh && !initializing && allowedPoses.contains(pose) && now < supervisorFreshUntil - 0.25
    }
    // A response never authorizes another command. Wait for the live
    // heartbeat to acknowledge the next epoch or confirm the original one.
    func unconfirmedReturnEpoch(at now: Double) -> Int? {
        guard stage == .requestingReturn, now >= acknowledgeBefore, following(now) else { return nil }
        return epoch
    }

    func startable(_ now: Double) -> Bool {
        stage == .prepared && trackingFresh && !serverFollowing && sample != firstSample &&
        available(now) && now < supervisorFreshUntil - 0.25
    }

    mutating func reset() {
        stage = .idle
        returnHead = nil
        returningFromHold = false
        requestedPose = nil
        accepted = false
        handGeneration = -1
        acknowledgeBefore = -Double.infinity
    }

    mutating func observe(_ hb: SupervisorHeartbeat?, age: Double?, running: Bool,
                          following: Bool, ready: Bool, recording: Bool = false,
                          startedAt: Double, now: Double) {
        guard let hb, let age, age.isFinite, age >= 0, startedAt <= now,
              hb.G1_SUPERVISED, hb.permitsVision, !hb.stopped, hb.RESTART_PENDING != true, running,
              (1...Self.maxID).contains(hb.CONTROL_SAMPLE),
              (1...Self.maxID).contains(hb.CONTROL_EPOCH),
              hb.START == following, startedAt + 0.7 - age > now else {
            self = VisionGate()
            return
        }
        if !available(now) { reset() }
        headRuntime = hb.CONTROL_PHASE == "vision" && hb.RETURN_HEAD_SUPPORTED == true &&
            (1...Self.maxID).contains(hb.RUNTIME_ID ?? 0)
            ? hb.RUNTIME_ID : nil
        if let returnHead, returnHead.runtime != headRuntime { reset() }
        let prior = phase
        let previousEpoch = epoch
        let incomingRuntime = hb.CONTROL_PHASE == "manual" ? hb.RUNTIME_ID : nil
        if manualRuntime != incomingRuntime && armed { reset() }
        manualRuntime = incomingRuntime
        let wasArmsOnly = armsOnly
        armsOnly = hb.manualVision && hb.armsOnly
        if wasArmsOnly != armsOnly && armed { reset() }
        phase = hb.CONTROL_PHASE
        epoch = hb.CONTROL_EPOCH
        sample = hb.CONTROL_SAMPLE
        supervisorFreshUntil = startedAt + 0.7 - age
        trackingFresh = hb.TRACKING_FRESH
        supportsRecovery = hb.TRACKING_HOLD != nil && hb.TRACKING_RECOVERY != nil
        // READY gates new requests only. During startup PC2 may still be
        // holding the previous pose and may not have initialized the arm.
        serverReturning = phase == "vision" && hb.RETURNING == true
        // Only an existing active session can bridge a brief stale target.
        // Never grant a start or return using a held or cached pair.
        let preserveStream = stage == .active && epoch == previousEpoch && !hb.INITIALIZING &&
            supportsRecovery && hb.TRACKING_HOLD == true
        serverFollowing = following && hb.visionSource && (trackingFresh || preserveStream) && !serverReturning
        serverHeld = phase == "vision" && !following && !serverReturning && hb.HOLD_CONFIRMED &&
            hb.CAN_SET_HOME != nil
        initializing = serverFollowing && hb.INITIALIZING
        // Return commands belong to the independent vision controller only.
        // A manual lease keeps the legs and waist under the original owner.
        supportsPresets = phase == "vision" && (hb.CAN_PAUSE_MODEL != nil || hb.CAN_PAUSE_SIDES != nil)
        supportsReturn = phase == "vision" && (hb.CAN_PAUSE_HOME != nil || supportsPresets)
        homeAvailable = hb.HOME_AVAILABLE
        homeCustom = hb.HOME_CUSTOM == true
        allowedPoses.removeAll()
        if !serverReturning && ready && hb.READY && !recording && hb.RECORD_RUNNING != true &&
            hb.HOME_SAVING != true && hb.TRACKING_HOLD != true && phase == "vision" {
            if homeAvailable != false && hb.CAN_PAUSE_HOME == true { allowedPoses.insert(.home) }
            if hb.CAN_PAUSE_SIDES == true { allowedPoses.insert(.sides) }
            if hb.CAN_PAUSE_MODEL == true { allowedPoses.insert(.model) }
        }
        returnState = phase == "vision" ? hb.RETURN_STATE : nil
        returnOutcome = nil
        if !following && !serverReturning {
            switch returnState {
            case "completed":
                returnOutcome = hb.HOLD_CONFIRMED ? "双臂回位完成，持位已确认。" : "双臂回位完成，等待持位确认。"
            case "unsettled": returnOutcome = "双臂未能停稳，回位已中止。请核实持位。"
            case "rejected": returnOutcome = "PC2 未接受回位，请核实双臂持位。"
            case "hand_unconfirmed": returnOutcome = "未确认双手已张开，请核实手指和双臂姿态。"
            case "hand_lost": returnOutcome = "手指反馈中断，胸前摆位已中止，请核实持位。"
            case "timeout": returnOutcome = "回位超时，请核实双臂持位。"
            case "cancelled": returnOutcome = "回位已取消，请核实双臂持位。"
            case "interrupted": returnOutcome = hb.interruptedReturnNotice
            default: break
            }
        }
        // PC2 reports the selected source. A return observed after
        // reconnect can be stopped, but it cannot arm the tracking stream.
        if serverReturning {
            eligibility = !following && !recording && !hb.INITIALIZING && trackingFresh
        } else {
            eligibility = following ? serverFollowing :
                (hb.READY && ready && !hb.INITIALIZING && (hb.visionSource || hb.apiTakeover) &&
                 (returnState != "interrupted" || hb.HOLD_CONFIRMED))
        }
        if !eligibility { reset(); return }
        switch stage {
        case .idle: break
        case .prepared:
            if following || serverReturning || phase != prior || epoch != previousEpoch { reset() }
        case .requesting:
            if now >= acknowledgeBefore || !trackingFresh || serverReturning {
                reset()
            } else if serverFollowing && (prior == "manual"
                ? hb.manualVision && epoch == previousEpoch
                : phase == "vision" && epoch == previousEpoch % Self.maxID + 1) {
                stage = .active
            } else if following || phase != prior || epoch != previousEpoch {
                reset()
            }
        case .active:
            if !serverFollowing || phase != prior || epoch != previousEpoch { reset() }
        case .requestingReturn:
            if phase != "vision" || now >= acknowledgeBefore || recording || !trackingFresh {
                reset()
            } else if serverReturning && epoch == previousEpoch % Self.maxID + 1 {
                stage = .returning
            } else if !(returningFromHold ? serverHeld : serverFollowing) || epoch != previousEpoch || initializing {
                reset()
            }
        case .returning:
            if !serverReturning || epoch != previousEpoch { reset() }
        }
    }

    mutating func prepare(now: Double, generation: Int) -> Bool {
        guard stage == .idle, available(now), !serverFollowing, !serverReturning else { return false }
        handGeneration = generation
        firstSample = sample
        stage = .prepared
        return true
    }

    static func continuousAnchor(removed: Bool, stamp: Double, previous: Double) -> Bool {
        !removed && previous >= 0 && (0...0.150).contains(stamp - previous)
    }

    // MotionSource limits this wait to 150 ms from the last real pair.
    // Waiting sends nothing and cannot extend the server's tracking deadline.
    func canWaitForHands(now: Double, generation: Int) -> Bool {
        guard generation == handGeneration, available(now), !initializing, supportsRecovery else { return false }
        switch stage {
        case .active: return following(now)
        case .requestingReturn:
            return now < acknowledgeBefore && trackingFresh && (returningFromHold ? serverHeld : following(now))
        case .returning: return returning(now) && trackingFresh
        default: return false
        }
    }

    mutating func permitFrames(now: Double, hands: Bool, generation: Int) -> Bool {
        guard armed, hands, generation == handGeneration, available(now),
              (stage != .requesting && stage != .requestingReturn) || now < acknowledgeBefore else {
            reset()
            return false
        }
        return true
    }

    mutating func requestOnce(now: Double, hands: Bool, generation: Int, confirmArmsOnly: Bool = false) -> FollowCommand? {
        guard confirmArmsOnly == armsOnly, startable(now), permitFrames(now: now, hands: hands, generation: generation)
            else { return nil }
        stage = .requesting
        acknowledgeBefore = now + 0.8
        return armsOnly ? .startArms(epoch: epoch, sample: sample) : .start(epoch: epoch, sample: sample)
    }

    func canSendStart(now: Double, ticketDeadline: Double) -> Bool {
        stage == .requesting && now < ticketDeadline && now < acknowledgeBefore &&
        available(now) && trackingFresh && !serverFollowing && !serverReturning
    }

    mutating func requestReturnOnce(now: Double, hands: Bool, generation: Int,
                                   pose: ReturnPose = .home) -> FollowCommand? {
        guard canReturn(now, pose: pose), permitFrames(now: now, hands: hands, generation: generation)
        else { return nil }
        returningFromHold = stage == .prepared
        requestedPose = pose
        accepted = false
        stage = .requestingReturn
        acknowledgeBefore = now + 0.8
        return .pauseHome(epoch: epoch, sample: sample, pose: pose)
    }

    func canSendReturn(_ now: Double) -> Bool {
        stage == .requestingReturn && (returningFromHold ? serverHeld && available(now) : following(now)) &&
        trackingFresh && !initializing && requestedPose.map { allowedPoses.contains($0) } == true &&
        now < supervisorFreshUntil - 0.25 && now < acknowledgeBefore
    }

    mutating func acknowledgeReturn() {
        if stage == .requestingReturn { accepted = true }
    }

    // Preserve only the still-live, unchanged session on an explicit refusal.
    // Never restore a stopped stream, a cancelled request or an accepted move.
    mutating func declineReturn(now: Double, hands: Bool, generation: Int) -> Bool {
        guard stage == .requestingReturn, !accepted, available(now), trackingFresh,
              !initializing, now < acknowledgeBefore, hands, generation == handGeneration,
              returningFromHold ? serverHeld : following(now) else { return false }
        stage = returningFromHold ? .prepared : .active
        returnHead = nil
        requestedPose = nil
        returningFromHold = false
        acknowledgeBefore = -.infinity
        return true
    }

    // This can only be armed by the local button after final hand checks.
    // Send on the existing socket while the POST is in flight. PC2 ignores
    // these samples until it accepts the request and enters the next epoch.
    mutating func beginReturnUpload(now: Double, connection: Int) -> Bool {
        guard canSendReturn(now), returnHead == nil else { return false }
        if let runtime = headRuntime {
            returnHead = ReturnHead(runtime: runtime, epoch: epoch % Self.maxID + 1, connection: connection)
        }
        return true
    }

    func permitsReturnHead(now: Double, connection: Int) -> Bool {
        guard let ticket = returnHead, ticket.connection == connection, ticket.runtime == headRuntime,
              available(now), trackingFresh, !initializing else { return false }
        switch stage {
        case .requestingReturn:
            return ticket.epoch == epoch % Self.maxID + 1 && now < acknowledgeBefore &&
                (returningFromHold ? serverHeld : following(now))
        case .returning: return ticket.epoch == epoch && returning(now)
        default: return false
        }
    }
}

// Appended to the launcher client. This metadata shares the existing state
// poll. It never authorizes control, selects a host or initiates a connection.
#if canImport(UIKit)
import UIKit
#endif

struct VisionPower: Sendable {
    enum Plug: String { case charging, full, unplugged, unknown }
    let wire: String

    init(level: Float, plug: Plug) {
        guard level.isFinite, (0...1).contains(level) else {
            wire = "unknown"
            return
        }
        wire = "\(Int((level * 100).rounded())),\(plug.rawValue)"
    }

    @MainActor static func read() -> VisionPower {
        #if canImport(UIKit)
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let plug: Plug
        switch device.batteryState {
        case .charging: plug = .charging
        case .full: plug = .full
        case .unplugged: plug = .unplugged
        default: plug = .unknown
        }
        return VisionPower(level: device.batteryLevel, plug: plug)
        #else
        return VisionPower(level: -1, plug: .unknown)
        #endif
    }
}

struct VisionPowerPeer {
    private let host: String
    private let port, revision: Int
    private let until: Double

    init?(_ client: RobotClient, revision: Int, status: RobotSnapshot,
          startedAt: Double, now: Double) {
        guard status.proc == "running", status.teleopPort,
              let hb = status.hb, hb.G1_SUPERVISED,
              (1...VisionGate.maxID).contains(hb.CONTROL_EPOCH),
              (1...VisionGate.maxID).contains(hb.CONTROL_SAMPLE),
              ["hold", "stopped", "vision", "api", "manual"].contains(hb.CONTROL_PHASE),
              let age = status.hbAge, age.isFinite, age >= 0, startedAt <= now,
              startedAt + 0.7 - age > now else { return nil }
        host = client.host
        port = client.port
        self.revision = revision
        until = startedAt + 0.7 - age
    }

    func matches(_ client: RobotClient, revision: Int, now: Double) -> Bool {
        self.revision == revision && host == client.host && port == client.port && now < until
    }
}

/// A pre-command poll cannot clear the new session, even if that poll fails.
/// The timer and explicit refreshes use the same serial on the main actor.
struct RobotStatusReads {
    private var serial = 0
    private(set) var endpoint: Int?

    mutating func invalidate() {
        serial &+= 1
        endpoint = nil
    }

    mutating func begin(_ revision: Int) -> Int {
        invalidate()
        endpoint = revision
        return serial
    }

    func current(_ ticket: Int) -> Bool { ticket == serial && endpoint != nil }

    mutating func finish(_ ticket: Int) {
        if current(ticket) { endpoint = nil }
    }
}

struct VisionMotion {
    enum Mode: String {
        case off, upper, mobile, full, sport

        var title: String {
            switch self {
            case .off: return "待命"
            case .upper: return "仅上肢"
            case .mobile: return "站立 + 上肢"
            case .full: return "全身控制"
            case .sport: return "原厂步态"
            }
        }
    }

    enum Action: String {
        case upper = "CMD_UPPER"
        case mobile = "CMD_MOBILE"
        case full = "CMD_FULL"
        case sport = "CMD_SPORT"
        case off = "CMD_OFF"
        case cancelMode = "CMD_CANCEL_MODE"
        case headOn = "CMD_HEAD_ON"

        var target: Mode? {
            switch self {
            case .upper: return .upper
            case .mobile: return .mobile
            case .full: return .full
            case .sport: return .sport
            case .off, .cancelMode: return .off
            case .headOn: return nil
            }
        }
    }

    struct Confirmation: Equatable {
        let action: Action
        let identity: RuntimeIdentity
        let mode: Mode
        let pending: Mode?
        let takesOwnership: Bool
        let renewsOwnership: Bool
    }

    let identity: RuntimeIdentity
    let mode: Mode
    let pending: Mode?
    let switching, ownsMode, headFollow, canTakeOver: Bool
    let extendedModes, ready, smoothing: Bool
    private let standby: Bool
    let selectionHint: String?
    let armsOnly: Bool
    let fingerNotice: String?
    let targetFresh: Bool?
    private let canSwitch, canCancel, canEnableHead, manual: Bool
    private let sample: Int
    private let expires: Double

    init?(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) {
        guard now < panel.expires, let h = s.hb, let runtime = h.RUNTIME_ID,
              (1...VisionGate.maxID).contains(runtime), h.CAN_ESTOP == true,
              h.VISION_INDEPENDENT == true, !h.stopped, h.RESTART_PENDING != true,
              let current = h.MANUAL_MODE.flatMap(Mode.init(rawValue:)),
              let changing = h.MODE_SWITCHING, let owned = h.VISION_OWNS_MODE,
              let enabled = h.HEAD_FOLLOW, h.CAN_VISION != nil else { return nil }
        if let raw = h.PENDING_MODE, Mode(rawValue: raw) == nil { return nil }
        mode = current
        extendedModes = h.MODE_CONTROL_V2 == true
        smoothing = h.smoothing
        standby = h.CONTROL_PHASE == "vision" && current == .off && !owned &&
            !s.following && !h.START && !enabled && h.RETURNING == false
        pending = h.PENDING_MODE.flatMap(Mode.init(rawValue:))
        manual = h.CONTROL_PHASE == "manual" && (current != .off || (changing && pending != nil))
        switching = changing
        ownsMode = owned
        headFollow = enabled
        armsOnly = h.manualVision && h.armsOnly
        fingerNotice = h.fingerIssue
        targetFresh = h.VISION_TARGET_FRESH
        identity = RuntimeIdentity(endpointRevision: revision, runtimeID: runtime, epoch: h.CONTROL_EPOCH)
        sample = h.CONTROL_SAMPLE
        expires = panel.expires
        let idle = !changing && !enabled && !h.INITIALIZING && h.RETURNING == false &&
            h.HOME_SAVING != true && h.MOVING != true && h.PENDING_MODE == nil
        ready = s.ready && h.READY && !changing && !h.INITIALIZING &&
            (!manual || !extendedModes || h.MANUAL_READY == true)
        let selectable = idle && ready && !s.recording && h.RECORD_RUNNING == false &&
            !s.following && !h.START
        // MAC_ONLINE is neither consent nor a prerequisite. A legacy PC2
        // may support a safe transfer between upper and mobile only.
        let transferable = manual && current != .off && (extendedModes || current == .upper || current == .mobile)
        canTakeOver = selectable && transferable && !owned && h.VISION_CAN_TAKEOVER == true
        canSwitch = selectable && (standby || (transferable && owned) || canTakeOver)
        // Pending entry can be cancelled even while READY is false. Never
        // reinterpret cancellation as exit if PC2 finishes in this epoch.
        canCancel = extendedModes && manual && owned && changing && current == .off &&
            pending != nil && pending != .off && !enabled && h.RETURNING == false &&
            !s.recording && h.RECORD_RUNNING == false && !s.following && !h.START
        if changing { selectionHint = nil }
        else if s.recording || h.RECORD_RUNNING == true { selectionHint = "请先结束录制" }
        else if h.RETURNING == true { selectionHint = "请等待回位结束" }
        else if h.MOVING == true { selectionHint = "请等待机器人停稳" }
        else if h.HOME_SAVING == true { selectionHint = "正在保存回位姿态" }
        else if !ready { selectionHint = "等待模式就绪" }
        else if manual && !transferable { selectionHint = "请更新 PC2 以启用四模式切换" }
        else if canTakeOver { selectionHint = "可接管" }
        else if !owned && current != .off { selectionHint = "等待接管条件" }
        else if !extendedModes { selectionHint = "旧版 PC2 仅支持两种模式" }
        else { selectionHint = nil }
        canEnableHead = idle && !armsOnly && h.manualVision && current == .mobile && h.TRACKING_FRESH &&
            h.TRACKING_HOLD != true && h.TRACKING_RECOVERY != true && s.following && h.START && s.ready && h.READY
    }

    func isFresh(at now: Double) -> Bool { now < expires }

    // The mode is off during entry. A release or an inconsistent heartbeat
    // must never count as a grant of the requested session.
    func confirms(_ target: Mode) -> Bool {
        if target == .off { return extendedModes && standby && !switching && pending == nil && ready }
        guard manual && ownsMode, extendedModes || target == .upper || target == .mobile else { return false }
        if switching && mode == .off { return pending == target }
        return (!switching || smoothing) && mode == target && pending == nil
    }

    // Use only the generation observed on this endpoint. In particular,
    // never guess the next epoch from an accepted switch request.
    func manualSession(revision: Int, now: Double) -> (runtime: Int, epoch: Int)? {
        guard manual, now < expires, identity.endpointRevision == revision else { return nil }
        return (identity.runtimeID, identity.epoch)
    }

    func confirmation(_ action: Action, now: Double, renewOwned: Bool = false) -> Confirmation? {
        guard now < expires - 0.25 else { return nil }
        let sameMode = action != .cancelMode && action.target == mode
        let renew = sameMode && ownsMode && renewOwned
        switch action {
        case .cancelMode: guard canCancel else { return nil }
        case .off: guard extendedModes && manual && ownsMode && canSwitch else { return nil }
        case .upper, .mobile, .full, .sport:
            guard extendedModes || action == .upper || action == .mobile,
                  canSwitch && (canTakeOver || !sameMode || renew) else { return nil }
        case .headOn: guard canEnableHead else { return nil }
        }
        return Confirmation(action: action, identity: identity, mode: mode, pending: pending, takesOwnership: canTakeOver,
                            renewsOwnership: renew)
    }

    func path(_ confirmed: Confirmation, now: Double) -> String? {
        guard confirmed == confirmation(confirmed.action, now: now, renewOwned: confirmed.renewsOwnership) else { return nil }
        return "/cmd?c=\(confirmed.action.rawValue).\(identity.epoch).\(sample)"
    }
}

/// A mode change advances the epoch once, even if an external owner had the
/// same mode. Entry may then run for 35 seconds. An abort advances it again.
/// Polls can explain the outcome, but cannot start or resume a lease.
struct VisionModeAttempt {
    let source: RuntimeIdentity
    let target: VisionMotion.Mode
    let cancelling: VisionMotion.Mode?
    let sentAt: Double
    private(set) var observedEntry = false
    var nextEpoch: Int { source.epoch % VisionGate.maxID + 1 }

    init?(_ selection: VisionMotion.Confirmation, now: Double) {
        guard let selected = selection.action.target else { return nil }
        source = selection.identity
        target = selected
        cancelling = selection.action == .cancelMode ? selection.pending : nil
        sentAt = now
    }

    func matches(_ state: VisionMotion) -> Bool {
        state.identity.endpointRevision == source.endpointRevision &&
        state.identity.runtimeID == source.runtimeID && state.identity.epoch == nextEpoch &&
        state.confirms(target)
    }

    enum Outcome: Equatable {
        case waiting, entering(String), completed, interrupted(String), unknown
    }

    func expired(at now: Double) -> Bool { now >= sentAt + (observedEntry ? 37 : 2) }

    mutating func observe(_ s: RobotSnapshot, panel: RobotPanelStatus, state: VisionMotion?,
                          revision: Int, pollStarted: Double, now: Double) -> Outcome {
        guard !expired(at: now), revision == source.endpointRevision else { return .unknown }
        guard pollStarted >= sentAt, now < panel.expires, let h = s.hb,
              let runtime = h.RUNTIME_ID, (1...VisionGate.maxID).contains(runtime) else { return .waiting }
        guard runtime == source.runtimeID else { return .unknown }
        let epoch = h.CONTROL_EPOCH
        // Neither a status preceding the command nor a previous failure in
        // that status is an acknowledgement of this request.
        if epoch == source.epoch {
            if let cancelling, let state, state.pending != cancelling {
                return .interrupted("切换已结束，未执行取消。请核对当前模式。")
            }
            return .waiting
        }
        guard epoch == nextEpoch || (cancelling == nil && epoch == nextEpoch % VisionGate.maxID + 1)
        else { return .unknown }
        if h.stopped || h.RESTART_PENDING == true {
            return .interrupted(h.MODE_ISSUE ?? h.stopNotice ?? "PC2 已停止控制或正在重启。")
        }
        if let issue = h.MODE_ISSUE?.trimmingCharacters(in: .whitespacesAndNewlines), !issue.isEmpty {
            return .interrupted(issue)
        }
        // A deliberate SDK release advances once when the lease is revoked
        // and once when the vendor has taken back the arms. A direct low
        // level exit advances once. An expiry is never an acknowledged exit.
        if target == .off {
            guard h.CONTROL_REASON == "manual_exit", h.VISION_OWNS_MODE == false,
                  let state, state.extendedModes else { return .unknown }
            if state.confirms(.off) { return .completed }
            guard state.switching || h.CONTROL_PHASE == "vision" && state.mode == .off else { return .unknown }
            observedEntry = true
            return .entering("正在交还控制权，请保持支撑并等待待命确认。")
        }
        if epoch != nextEpoch {
            if h.CONTROL_PHASE == "vision", h.MANUAL_MODE == "off", h.VISION_OWNS_MODE == false {
                return .interrupted("PC2 已退出切换，当前为待命。请核对机器人姿态和机载反馈。")
            }
            return .unknown
        }
        guard let state, state.isFresh(at: now) else { return .waiting }
        guard matches(state) else { return .unknown }
        if state.ready { return .completed }
        observedEntry = true
        if state.smoothing { return .entering("正在平滑对齐关节，请等待停稳。") }
        if !state.switching { return .entering("已接管「\(target.title)」，等待 PC2 确认模式就绪。") }
        switch h.MODE_PROGRESS ?? h.GAIT_REASON {
        case "hold_settling": return .entering("正在等待双臂持位稳定，请保持头显追踪。")
        case "handoff_wait_lease": return .entering("等待 PC2 确认本次切换的头姿数据。")
        case "handoff_wait_still": return .entering("正在等待机器人停稳。")
        case "arm_release": return .entering("正在交还双臂控制权。")
        case "restoring_service", "enter_damping": return .entering("正在恢复原厂运动服务。")
        case "stand_up": return .entering("机器人正在起身，请保持安全距离。")
        case "stand_level_wait", "settle_stand": return .entering("正在确认站立姿态和稳定性。")
        case "enter_regular", "confirm_regular": return .entering("正在确认步态控制就绪。")
        case "confirm_low", "release_service": return .entering("正在确认低层控制就绪。")
        default: return .entering("PC2 正在切换至「\(target.title)」，请保持头显追踪。")
        }
    }
}

/// Only an explicit, local mode request may keep a headset-owned lease
/// alive. A poll after a reconnect cannot start uploading head samples.
struct VisionModeLease {
    // PC2 expires manual control after 850 ms. Reserve time for the first
    // actual pose of the confirmed generation. Never guess its epoch.
    private static let grantWindow = 0.75
    private var requested: VisionModeAttempt?
    private var active: VisionModeAttempt?
    private var preflight = false
    var hasActiveLease: Bool { active != nil }

    // Expiry revokes every frame from the previous state. A pending request
    // may still get its first, fresh grant in time. A transport failure or
    // disconnect instead discards the whole lease, including the request.
    mutating func expireStatus(now: Double) {
        active = nil
        preflight = false
        if let request = requested, now >= request.sentAt + Self.grantWindow { requested = nil }
    }

    func awaitingGrant(now: Double) -> Bool {
        guard let requested else { return false }
        return now < requested.sentAt + Self.grantWindow
    }

    // A direct change may complete before the first new pose arrives. A
    // subsequent lease loss is reported one epoch after the observed grant.
    func interruption(_ s: RobotSnapshot, panel: RobotPanelStatus, revision: Int, now: Double) -> String? {
        guard let active, now < panel.expires, let h = s.hb,
              active.source.endpointRevision == revision, active.source.runtimeID == h.RUNTIME_ID,
              h.CONTROL_EPOCH == active.nextEpoch % VisionGate.maxID + 1, h.VISION_OWNS_MODE == false,
              let issue = h.MODE_ISSUE, !issue.isEmpty else { return nil }
        return issue
    }

    mutating func request(_ confirmation: VisionMotion.Confirmation, now: Double) {
        requested = confirmation.action.target == .off ? nil : VisionModeAttempt(confirmation, now: now)
        preflight = requested != nil
    }

    mutating func cancelRequest() { requested = nil }

    mutating func observe(_ status: VisionMotion?, now: Double, pollStarted: Double? = nil) {
        if let pollStarted, let request = requested, pollStarted < request.sentAt { return }
        guard let status, status.isFresh(at: now) else { self = Self(); return }
        let id = status.identity
        if active?.matches(status) != true { active = nil }
        if let request = requested {
            let onTime = awaitingGrant(now: now)
            if !onTime || request.source != id {
                requested = nil
                if onTime && request.matches(status) { active = request }
            }
        }
    }

    func canCancel(_ status: VisionMotion?, now: Double) -> Bool {
        guard let status, status.confirmation(.cancelMode, now: now) != nil else { return false }
        return active?.matches(status) == true
    }

    func permitsHeadOnly(_ status: VisionMotion?, now: Double) -> Bool {
        guard let status, !status.headFollow, status.isFresh(at: now) else { return false }
        if preflight && requested?.source == status.identity && awaitingGrant(now: now) { return true }
        return active?.matches(status) == true
    }
}
