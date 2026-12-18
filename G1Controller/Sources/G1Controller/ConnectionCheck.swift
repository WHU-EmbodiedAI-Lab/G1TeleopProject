import SwiftUI

/// One-shot launcher check, independent of the console’s live connection.
struct ConnectionCheck: View {
    @EnvironmentObject var app: Console
    @StateObject private var check = LauncherCheck()

    private var target: String? {
        LauncherCheck.target(host: app.host, monitoring: app.monitoring,
                             connecting: app.connecting)
    }

    var body: some View {
        Section {
            LabeledContent("机载启动器 · 8099") {
                if check.checking {
                    ProgressView().controlSize(.small)
                } else if let date = check.completed {
                    Text("检查于 " + date.formatted(date: .omitted, time: .standard))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                Button("检查机载状态") {
                    if let target { check.start(host: target) }
                }
                .disabled(target == nil || check.checking)
                .help("仅读取机载启动器的状态，不会启动或停止服务")
            }
            if let result = check.result, target != nil {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: result.caution ? "exclamationmark.triangle" : "info.circle")
                        .foregroundStyle(result.caution ? Color.orange : Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result.summary).fontWeight(.medium)
                        Text(result.detail).font(.callout).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("连接诊断")
        } footer: {
            Text("可在连接前检查机器人是否在线。")
        }
        .onChange(of: target) { _, _ in check.clear() }
        .onDisappear { check.clear() }
    }
}

@MainActor final class LauncherCheck: ObservableObject {
    @Published private(set) var checking = false
    @Published private(set) var completed: Date?
    @Published private(set) var result: LauncherReport?
    private var job: Task<Void, Never>?

    nonisolated static func target(host: String, monitoring: Bool, connecting: Bool) -> String? {
        guard !monitoring, !connecting, RobotTunnel.validHost(host) else { return nil }
        return host
    }

    func clear() {
        job?.cancel()
        job = nil
        checking = false
        completed = nil
        result = nil
    }

    @discardableResult
    func start(host: String, read: @escaping LauncherReader = LauncherHTTP.read) -> Task<Void, Never>? {
        guard !checking else { return nil }
        clear()
        guard let request = LauncherHTTP.request(host: host) else { return nil }
        checking = true
        let operation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let report: LauncherReport
            do {
                let (status, data) = try await read(request)
                report = LauncherReport.interpret(status: status, data: data)
            } catch let error as URLError where error.code == .timedOut {
                report = .timeout
            } catch let error as URLError where error.code == .userCancelledAuthentication ||
                                                    error.code == .userAuthenticationRequired {
                report = .restricted
            } catch {
                report = .unavailable
            }
            guard !Task.isCancelled, let self else { return }
            self.result = report
            self.completed = Date()
            self.checking = false
            self.job = nil
        }
        job = operation
        return operation
    }
}

typealias LauncherReader = @Sendable (URLRequest) async throws -> (Int, Data)

enum LauncherHTTP {
    static let limit = 65_536

    static func request(host: String) -> URLRequest? {
        guard RobotTunnel.validHost(host) else { return nil }
        let address = host.contains(":") ? "[\(host)]" : host
        guard let url = URL(string: "http://\(address):8099/state") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 2)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store, no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        return config
    }

    static let read: LauncherReader = { request in
        let session = URLSession(configuration: configuration(), delegate: LauncherHTTPPolicy(),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { return (0, Data()) }
        guard http.statusCode == 200, http.expectedContentLength <= limit else {
            return (http.statusCode, Data())
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { return (200, Data()) }
            body.append(byte)
        }
        return (200, body)
    }
}

final class LauncherHTTPPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

struct LauncherReport: Equatable, Sendable {
    let summary: String
    let detail: String
    var caution = true

    static let restricted = Self(summary: "启动器限制访问", detail: "无法从此 Mac 读取状态，不能据此判断机器人是否在线。")
    static let timeout = Self(summary: "检查超时", detail: "未能确认机载状态，请检查地址和网络。")
    static let unavailable = Self(summary: "未收到机载状态", detail: "请检查机器人地址、网络和启动器。")
    static let invalid = Self(summary: "无法识别机载状态", detail: "请核对机器人地址和启动器版本。")
    static let stale = Self(summary: "启动器有响应，遥操作心跳已过期", detail: "无法确认当前跟随状态或控制桥版本。")
    static let redirect = Self(summary: "已拒绝重定向", detail: "请核对机器人地址，未访问其他页面。")

    private struct State: Decodable {
        enum Process: String, Decodable { case running, starting, stopped, error }
        struct Heartbeat: Decodable {
            let G1_SUPERVISED: Bool?
            let MAC_STOP_ONLY: Bool?
            let STOP: Bool?
        }
        let proc: Process
        let ready, paused, following, recording: Bool
        let hb_age: Double
        let hb: Heartbeat
    }

    static func interpret(status: Int, data: Data) -> Self {
        switch status {
        case 401, 403: return .restricted
        case 300..<400: return .redirect
        case 200: break
        case 400..<600: return Self(summary: "启动器返回 HTTP \(status)", detail: "本次未能读取机载状态。")
        default: return .invalid
        }
        guard data.count <= LauncherHTTP.limit, let state = try? JSONDecoder().decode(State.self, from: data),
              state.hb_age.isFinite, state.hb_age >= 0 else { return .invalid }
        switch state.proc {
        case .starting: return Self(summary: "遥操作服务启动中", detail: "启动完成后可再次检查。", caution: false)
        case .stopped: return Self(summary: "遥操作服务已停止", detail: "启动器有响应，当前无法验证控制桥。")
        case .error: return Self(summary: "遥操作服务报告异常", detail: "请在机载端检查服务状态。")
        case .running: break
        }
        // The launcher uses a two-second heartbeat cutoff. Its top-level
        // paused flag can be inferred from READY && !START, even when the
        // heartbeat's PAUSED is false. It is not an arm-hold acknowledgement.
        guard state.hb_age < 2 else { return .stale }
        if state.hb.STOP == true {
            return Self(summary: "遥操作服务正在停止", detail: "当前无法验证控制桥。")
        }
        let activity = state.following ? "头显跟随中" : state.paused ? "头显跟随已暂停" : "头显未跟随"
        let facts = [state.ready ? "遥操作已就绪" : "遥操作未就绪", activity,
                     state.recording ? "录制中" : "未录制", String(format: "心跳 %.0f ms", state.hb_age * 1000)]
            .joined(separator: " · ")
        if state.hb.MAC_STOP_ONLY == true || state.hb.G1_SUPERVISED == true {
            return Self(summary: "检测到新版控制桥标记", detail: facts, caution: false)
        }
        return Self(summary: "未检测到新版控制桥，需先在机载端部署", detail: facts)
    }
}
