//
//  VuerClient.swift
//  G1Teleop
//
//  和机器人上的 vuer 服务（wss://<PC2>:8012/）通信的 WebSocket 客户端。
//
//  关键点：
//  1. vuer 用「裸 WebSocket」，不是 socket.io —— 一个 URLSessionWebSocketTask 就够。
//  2. 机器人用的是自签名证书（televuer 里的 rootCA/cert），
//     浏览器里点 “Proceed to ... (unsafe)” 就是绕过校验，
//     原生端在 URLSessionDelegate 里接受 serverTrust 即可。
//  3. 上行发送 msgpack 动捕帧，此通道不接入图传。
//

import Foundation

// Keep lifecycle and status delivery on the same actor. The Swift 5 CLI
// harness also calls connect/disconnect from its main run loop.
@preconcurrency @MainActor
public final class VuerClient: NSObject {
    public enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    // MARK: 对外状态

    public private(set) var state: ConnectionState = .idle {
        didSet {
            guard state != oldValue else { return }
            if state != .connected { compactHands = false }
            onState?(state)
        }
    }

    // Negotiate separately on every socket. Older servers ignore this header.
    private static let handsHeader = "X-G1-Hands"
    private static let handsFormat = "xyz32-v1"
    public private(set) var compactHands = false

    public private(set) var host: String = ""
    public private(set) var port: Int = 8012

    /// 连接状态回调（主线程）
    public var onState: ((ConnectionState) -> Void)?

    /// 是否跳过 TLS 证书校验（机器人是自签名证书，必须为 true）
    public var allowInsecureTLS = true

    public private(set) var bytesSent: Int = 0
    public private(set) var messagesSent: Int = 0
    public private(set) var messagesReceived: Int = 0

    private(set) var connectionRevision = 0
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var handshakeDeadline: Task<Void, Never>?

    public override init() { super.init() }

    // MARK: 连接管理

    public func connect(host: String, port: Int) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        // PC2 admits one tracking socket. Entering VR must not open a competing connection.
        if self.host == trimmed, self.port == port, let current = task {
            if state == .connecting { return }
            if state == .connected {
                state = .connecting
                armDeadline(for: current)
                probe(current)
                return
            }
        }
        disconnect()
        guard !trimmed.isEmpty else {
            state = .failed("地址为空")
            return
        }
        self.host = trimmed
        self.port = port

        var urlString = trimmed
        if !urlString.contains("://") {
            urlString = "wss://\(trimmed):\(port)/"
        } else if let schemeRange = urlString.range(of: "://") {
            // 允许用户直接粘贴 https:// 或 wss://...:8012
            var rest = String(urlString[schemeRange.upperBound...])
            if !rest.contains(":") { rest += ":\(port)" }
            urlString = "wss://" + rest
        }

        guard let url = URL(string: urlString) else {
            state = .failed("地址不合法：\(urlString)")
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 3600 * 8
        config.waitsForConnectivity = false

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.setValue(Self.handsFormat, forHTTPHeaderField: Self.handsHeader)
        let wsTask = session.webSocketTask(with: request)
        attach(session, task: wsTask)
        armDeadline(for: wsTask)
        wsTask.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(wsTask)
        }
    }

    // Installing a socket never resumes it. Only connect() starts network I/O.
    func attach(_ session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
        bytesSent = 0
        messagesSent = 0
        messagesReceived = 0
        state = .connecting
    }

    public func disconnect() {
        connectionRevision &+= 1
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        if state != .idle { state = .idle }
    }

    // A busy peer also upgrades HTTP to WebSocket. Only an admitted socket reads
    // the ping and returns a pong. No tracking data is sent to test the link.
    private func probe(_ source: URLSessionWebSocketTask) {
        source.sendPing { [weak self, weak source] error in
            DispatchQueue.main.async {
                guard let self, let source else { return }
                self.finishProbe(for: source, error: error)
            }
        }
    }

    func finishProbe(for source: URLSessionWebSocketTask, error: Error?) {
        guard task === source, state == .connecting else { return }
        if error != nil {
            // A busy server can close the socket before URLSession delivers its text frame.
            fail("动捕通道未应答，可能仍被占用或网络已中断。请稍后重新连接。", for: source)
            return
        }
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        let response = source.response as? HTTPURLResponse
        compactHands = response?.statusCode == 101 &&
            response?.value(forHTTPHeaderField: Self.handsHeader) == Self.handsFormat
        state = .connected
    }

    private func armDeadline(for source: URLSessionWebSocketTask) {
        handshakeDeadline?.cancel()
        handshakeDeadline = Task { [weak self, weak source] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard !Task.isCancelled, let self, let source else { return }
            self.expireHandshake(for: source)
        }
    }

    func expireHandshake(for source: URLSessionWebSocketTask) {
        guard task === source, state == .connecting else { return }
        fail("动捕连接超时，请检查网络后重新连接。", for: source)
    }

    // MARK: 发送

    @discardableResult
    public func send(_ data: Data) async -> Bool {
        guard let task, state == .connected else { return false }
        do {
            try await task.send(.data(data))
            guard self.task === task, state == .connected else { return false }
            bytesSent += data.count
            messagesSent += 1
            return true
        } catch {
            fail("发送失败：\(error.localizedDescription)", for: task)
            return false
        }
    }

    /// /cmd uses a separate HTTP connection. PC2 handles the previous
    /// WebSocket message before reading this ping. A pong is an ordering
    /// barrier only; PC2 still validates the pose and decides the request.
    func confirmPoseDelivery() async -> Bool {
        guard let source = task, state == .connected else { return false }
        let delivered: Bool = await withCheckedContinuation { continuation in
            var finished = false
            @MainActor func finish(_ success: Bool) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: success)
            }
            source.sendPing { error in
                DispatchQueue.main.async { finish(error == nil) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { finish(false) }
        }
        return delivered && !Task.isCancelled && task === source && state == .connected
    }

    func fail(_ reason: String, for source: URLSessionWebSocketTask) {
        guard task === source, state == .connecting || state == .connected else { return }
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        source.cancel()
        session?.invalidateAndCancel()
        state = .failed(reason)
    }

    // MARK: 接收

    nonisolated private func receiveLoop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                if case .string("busy") = message {
                    await fail("PC2 动捕通道正被占用，请等上一条连接关闭后重连。", for: task)
                    return
                }
                await countMessage(from: task)
            } catch {
                if !Task.isCancelled {
                    await fail("连接中断：\(error.localizedDescription)", for: task)
                }
                return
            }
        }
    }

    func countMessage(from source: URLSessionWebSocketTask) {
        guard task === source, state == .connected else { return }
        messagesReceived += 1
    }
}

// MARK: - URLSession delegate

extension VuerClient: URLSessionWebSocketDelegate {
    /// 接收自签名证书
    nonisolated public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === session, self.allowInsecureTLS,
                  challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust
            else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === session, self.task === webSocketTask,
                  self.state == .connecting else { return }
            self.probe(webSocketTask)
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask,
                                       didCompleteWithError error: Error?) {
        guard let error, let socket = task as? URLSessionWebSocketTask else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === session else { return }
            self.fail("动捕连接失败：\(error.localizedDescription)", for: socket)
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === session else { return }
            self.fail("服务端关闭连接 \(closeCode.rawValue) \(text)", for: webSocketTask)
        }
    }
}
