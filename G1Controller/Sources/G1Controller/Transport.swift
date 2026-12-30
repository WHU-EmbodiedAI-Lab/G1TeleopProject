import Foundation

enum Mode: String, Codable, CaseIterable, Identifiable {
    case hold, vision, api, manual, stopped
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hold: "原位保持"
        case .vision: "Vision Pro"
        case .api: "VLA / API"
        case .manual: "手动控制"
        case .stopped: "已停止接收动作"
        }
    }
    var icon: String {
        switch self {
        case .hold: "pause.fill"
        case .vision: "visionpro"
        case .api: "chevron.left.forwardslash.chevron.right"
        case .manual: "switch.2"
        case .stopped: "stop.fill"
        }
    }
}

struct OnboardRecorder: Codable, Equatable {
    var recording: Bool
    var flushing: Bool
    var samples: Int
    var cameraFrames: [String:Int]
    var dropped: Int
    var bufferCameraFrames: [String:Int]?
    var bufferSeconds: Double
    var bufferDropped: Int
    var emergencyFlushing: Bool
    var error: String
    var emergencyError: String
    var lastEmergencyId: String?
    var liveFlushing: Bool?
    var liveError: String?
    var lastLiveId: String?
    var converting: Bool?
    var captureErrors: Int?
}

struct Snapshot: Codable, Equatable {
    var recorder: OnboardRecorder?
    var epoch: Int, sample: Int
    var mode: Mode
    var manualMode: String?
    var headFollow: Bool?
    var locked: Bool
    var reason: String
    var macOnline: Bool, visionOnline: Bool, visionFollowing: Bool, apiOnline: Bool
    var ready: Bool
    var q: [Double]?
    var battery: Double?
    var visionBattery: Int?
    var visionPowerState: String?
    var visionPowerAgeMs: Double?
    var headsetLevel: Int? {
        guard let v=visionBattery, (0...100).contains(v),
              let ms=visionPowerAgeMs, (0..<3000).contains(ms) else { return nil }
        return v
    }
    var headsetCharging: Bool { headsetLevel != nil && visionPowerState == "charging" }
    var rpy: [Double]?
    var joints: [Double]?
    var feedbackAgeMs: Double?
    var handLeft: [Double]?, handRight: [Double]?, handAgeMs: Double?
    var touchLeft: [Double?]?, touchRight: [Double?]?, touchAgeMs: Double?
    // Acquisition clocks belong to the PC2 boot, not wall or Mac time.
    var touchLeftNs: Int64?, touchRightNs: Int64?
    var touchLeftAgeMs: Double?, touchRightAgeMs: Double?
    var touchRawLeft: [[Double]?]?, touchRawRight: [[Double]?]?
    // Unverified raw channels only for a pure sustained-trigger flag (0x04).
    // Never substitute them for accepted readings, including at zero load.
    var touchTimeoutLeft: [[Double]?]?, touchTimeoutRight: [[Double]?]?
    var touchStatusLeft: [UInt16?]?, touchStatusRight: [UInt16?]?
    var touchUnit: String?, touchSource: String?
    var dq: [Double]?
    var holdConfirmed: Bool, simulation: Bool
    var fatal: Bool?, active: Bool?
    // Older bridges do not report these fields.
    var returning: Bool?, homeCustom: Bool?, holdErrorRad: Double?, runtimeReady: Bool?
    var holdErrorJoint: String?, holdErrorLimitRad: Double?
    var holdSpeedJoint: String?, holdSpeedRadS: Double?, holdSpeedLimitRadS: Double?
    var moving: Bool?, activationPending: Bool?, canActivateArms: Bool?
    var movePreset: String?
    var modelResetPending: Bool?
    var modelPoseWarning: Bool?
    // Protocol compatibility only. A Mac never claims or renews a control session.
    var supervisionRequired: Bool?
    var visionIndependent: Bool?
    var macStopOnly: Bool?
    // canResume alone can refer to headset-only recovery on older bridges.
    var apiAvailable: Bool?, canResume: Bool?
    var macResumeSupported: Bool?
    var restartPending: Bool?, runtimeId: Int?
    var serviceRestartMs: Int?, baseMoving: Bool?
    var trackingHold: Bool?, trackingRecovery: Bool?

    static func decode(_ data: Data) throws -> Snapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let s = try decoder.decode(Self.self, from: data)
        guard s.locked == (s.mode == .stopped), s.battery.map({(0...100).contains($0)}) ?? true,
              s.q.map({$0.count == 14}) ?? true, s.joints.map({$0.count == 29}) ?? true,
              s.rpy.map({$0.count == 3}) ?? true, s.feedbackAgeMs.map({$0 >= 0}) ?? true,
              s.holdErrorRad.map({$0.isFinite && $0 >= 0}) ?? true,
              s.holdErrorLimitRad.map({$0.isFinite && $0 > 0}) ?? true,
              s.holdSpeedRadS.map({$0.isFinite && $0 >= 0}) ?? true,
              s.holdSpeedLimitRadS.map({$0.isFinite && $0 > 0}) ?? true,
              !s.holdConfirmed || s.ready,
              !s.visionFollowing || s.mode == .vision ||
                (s.mode == .manual && ManualStatus.upperModes.contains(s.manualMode ?? "")),
              s.headFollow != true || (s.mode == .manual && s.manualMode == "mobile" && s.visionFollowing)
        else { throw LinkError.invalid }
        return s
    }

    static let neutral: [Double] = [-0.12,0,0,0.25,-0.12,0, -0.12,0,0,0.25,-0.12,0, 0,0,0,
        0.07,0.21,0,1.14,0,0,0, 0.07,-0.21,0,1.14,0,0,0]
}

enum LinkError: Error, LocalizedError {
    case invalid, denied, refused(String)
    var errorDescription: String? {
        switch self {
        case .invalid: "状态格式不匹配，请检查服务版本。"
        case .denied: "连接被拒绝，请重新连接并检查控制桥版本。"
        case .refused(let code): "服务拒绝请求（\(code)）"
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let meter: TrafficMeter?
    init(meter: TrafficMeter?) { self.meter = meter }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let meter else { return }
        for tx in metrics.transactionMetrics where tx.resourceFetchType == .networkLoad {
            let sent = max(0, tx.countOfRequestHeaderBytesSent) + max(0, tx.countOfRequestBodyBytesSent)
            let received = max(0, tx.countOfResponseHeaderBytesReceived) + max(0, tx.countOfResponseBodyBytesReceived)
            if sent + received > 0 { meter.add(.supervision, toG1: sent, fromG1: received) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PosePreset: String, CaseIterable, Sendable {
    case model, sides
}

// A preset is resolved entirely by the bridge. Do not send joint targets as a
// fallback: an older bridge could otherwise move the arms without the hands.
enum MoveTarget: Sendable {
    case preset(PosePreset)
    case joints([Double])
}

// The two read paths share a GET endpoint. The API role uses a separate token.
enum MacRequest: Sendable {
    case status, sample, stop, activate
    case resume(runtime: Int, epoch: Int, sample: Int)
    case serviceRestart(runtime: Int, epoch: Int, ticket: Int)
    case apiTarget(epoch: Int, sample: Int, seq: Int, q: [Double])
    case apiMove(epoch: Int, sample: Int, target: MoveTarget)

    static func apiMove(epoch: Int, sample: Int, q: [Double]) -> Self {
        .apiMove(epoch: epoch, sample: sample, target: .joints(q))
    }

    var route: String {
        switch self {
        case .status, .sample: "status"
        case .stop: "mac/stop"
        case .resume: "mac/resume"
        case .serviceRestart: "mac/service-restart"
        case .activate: "mac/activate"
        case .apiTarget: "api/target"
        case .apiMove: "api/move"
        }
    }

    var body: [String: Any]? {
        switch self {
        case .status, .sample: nil
        case .stop, .activate: [:]
        case .serviceRestart(let runtime, let epoch, let ticket):
            ["runtime_id": runtime, "epoch": epoch, "service_restart_ms": ticket, "confirmed": true]
        case .resume(let runtime, let epoch, let sample):
            ["runtime_id": runtime, "epoch": epoch, "sample": sample]
        case .apiTarget(let epoch, let sample, let seq, let q):
            ["epoch": epoch, "sample": sample, "seq": seq, "q": q]
        case .apiMove(let epoch, let sample, .joints(let q)):
            ["epoch": epoch, "sample": sample, "q": q]
        case .apiMove(let epoch, let sample, .preset(let preset)):
            ["epoch": epoch, "sample": sample, "preset": preset.rawValue]
        }
    }
}

protocol BridgeSession: Sendable {
    func send(_ action: MacRequest) async throws -> Snapshot
    func close()
}

struct RobotLink: BridgeSession {
    let port: UInt16
    private let token: String
    private let mainSession: URLSession
    private let prioritySession: URLSession
    private let archiveSession: URLSession
    let connectionID = UUID()
    private let meter: TrafficMeter?
    private let measurement: UUID?
    init(port: UInt16, token: String, meter: TrafficMeter? = nil) {
        self.meter = meter
        measurement = meter?.startAPI()
        self.port = port
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 0.65
        config.timeoutIntervalForResource = 0.8
        config.connectionProxyDictionary = [:]
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        mainSession = URLSession(configuration: config, delegate: NoRedirect(meter: meter), delegateQueue: nil)
        prioritySession = URLSession(configuration: config, delegate: NoRedirect(meter: meter), delegateQueue: nil)
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 12
        archiveSession = URLSession(configuration: config, delegate: NoRedirect(meter: meter), delegateQueue: nil)
    }
    func close() {
        mainSession.invalidateAndCancel()
        prioritySession.invalidateAndCancel()
        archiveSession.invalidateAndCancel()
    }
    // Recordings use the already authenticated SSH loopback. Never put bulk
    // downloads or disk-related requests in the priority stop session.
    func recordingData(_ action: String, body: Data) async throws -> Data {
        guard action == "list" || action == "read" else { throw LinkError.invalid }
        return try await recordRequest(action, body: body, download: true)
    }
    func setRecording(_ start: Bool, runtime: Int) async throws -> Snapshot {
        try await recordingCommand(start ? "start" : "stop", runtime: runtime)
    }
    func saveLive(runtime: Int) async throws -> Snapshot {
        try await recordingCommand("live", runtime: runtime)
    }
    private func recordingCommand(_ action: String, runtime: Int) async throws -> Snapshot {
        let data = try JSONSerialization.data(withJSONObject: ["runtime_id": runtime])
        let response = try await recordRequest(action, body: data, download: false)
        let snapshot = try Snapshot.decode(response)
        guard snapshot.runtimeId == runtime else { throw LinkError.invalid }
        return snapshot
    }
    private func recordRequest(_ action: String, body: Data, download: Bool) async throws -> Data {
        let url = URL(string: "http://127.0.0.1:\(port)/v1/mac/record/\(action)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        let (data, response) = try await (download ? archiveSession : mainSession).data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= (download ? 1048576 : 65536) else {
            throw LinkError.invalid
        }
        if http.statusCode == 401 || http.statusCode == 403 { throw LinkError.denied }
        guard http.statusCode == 200 else {
            let code = (try? JSONDecoder().decode([String:String].self, from: data))?["error"] ?? ""
            throw LinkError.refused(code.range(of: "^[a-z_]{1,40}$", options:.regularExpression) != nil
                                    ? code : "HTTP \(http.statusCode)")
        }
        return data
    }
    func makeManualRequest(_ path: String, body: Data) throws -> URLRequest {
        let base = "/v1/manual/"
        guard path == base + "status" || ManualHTTPServer.isCommand(path),
              let url = URL(string: "http://127.0.0.1:\(port)" + path) else { throw LinkError.invalid }
        var request = URLRequest(url: url)
        if path != base + "status" {
            request.httpMethod = "POST"
            request.httpBody = body.isEmpty ? Data("{}".utf8) : body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }
    func manualRequest(_ path: String, body: Data) async throws -> (Int, Data) {
        let base = "/v1/manual/"
        let request = try makeManualRequest(path, body: body)
        let release: Bool
        if path == base + "jog", let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            release = ["forward", "left", "turn"].allSatisfy { (fields[$0] as? Int) == 0 }
        } else if path == base + "vla", let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            release = fields["enabled"] as? Bool == false
        } else {
            release = false
        }
        let urgent = path == base + "stop" || path == base + "estop" || path == base + "hold" || release
        let (data, response) = try await (urgent ? prioritySession : mainSession).data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= 65536 else { throw LinkError.invalid }
        return (http.statusCode, data)
    }
    func send(_ action: MacRequest) async throws -> Snapshot {
        let url = URL(string: "http://127.0.0.1:\(port)/v1/\(action.route)")!
        var request = URLRequest(url: url)
        if let body = action.body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else {
            request.httpMethod = "GET"
        }
        request.setValue("G1Controller/1",forHTTPHeaderField:"User-Agent")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let channel: URLSession
        if case .stop = action { channel = prioritySession } else { channel = mainSession }
        let (data,response) = try await channel.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= 65536 else { throw LinkError.invalid }
        if http.statusCode == 401 || http.statusCode == 403 { throw LinkError.denied }
        guard http.statusCode == 200 else {
            let payload = try? JSONDecoder().decode([String:String].self, from: data)
            // Only a short symbolic server code may reach the event log.
            let code = payload?["error"] ?? ""
            throw LinkError.refused(code.range(of:"^[a-z_]{1,31}$", options:.regularExpression) != nil
                                    ? code : "HTTP \(http.statusCode)")
        }
        let state = try Snapshot.decode(data)
        switch action {
        case .status:
            if let measurement {
                meter?.api(header: http.value(forHTTPHeaderField: "X-G1-Api-Traffic"), generation: measurement)
            }
        default: break
        }
        return state
    }
}
