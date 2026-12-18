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
//  3. 收发全为 msgpack 二进制帧。
//

import Foundation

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
            let s = state
            DispatchQueue.main.async { [onState] in onState?(s) }
        }
    }

    public private(set) var host: String = ""
    public private(set) var port: Int = 8012

    /// 收到的图像帧回调（在后台串行队列上调用）
    public var onImage: ((VuerImageFrame) -> Void)?
    /// 收到的消息类型回调，调试用（在后台串行队列上调用）
    public var onEventType: ((String) -> Void)?
    /// 连接状态回调（主线程）
    public var onState: ((ConnectionState) -> Void)?

    /// 是否跳过 TLS 证书校验（机器人是自签名证书，必须为 true）
    public var allowInsecureTLS = true

    public private(set) var bytesSent: Int = 0
    public private(set) var messagesSent: Int = 0
    public private(set) var messagesReceived: Int = 0

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private let callbackQueue = DispatchQueue(label: "vuer.callback", qos: .userInitiated)

    public override init() { super.init() }

    // MARK: 连接管理

    public func connect(host: String, port: Int) {
        disconnect()

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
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
        self.session = session

        let wsTask = session.webSocketTask(with: url)
        self.task = wsTask
        bytesSent = 0
        messagesSent = 0
        messagesReceived = 0
        state = .connecting
        wsTask.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(wsTask)
        }
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        let previous = task
        task = nil
        previous?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        session = nil
        if state != .idle { state = .idle }
    }

    // MARK: 发送

    public func send(_ data: Data) async {
        guard let task else { return }
        do {
            try await task.send(.data(data))
            bytesSent += data.count
            messagesSent += 1
        } catch {
            guard self.task === task else { return }
            state = .failed("发送失败：\(error.localizedDescription)")
        }
    }

    // MARK: 接收

    private func receiveLoop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let payload: Data?
                switch message {
                case let .data(data): payload = data
                case let .string(text): payload = text.data(using: .utf8)
                @unknown default: payload = nil
                }
                guard self.task === task else { return }
                guard let payload else { continue }
                messagesReceived += 1
                handle(payload)
            } catch {
                if !Task.isCancelled, self.task === task {
                    state = .failed("连接中断：\(error.localizedDescription)")
                }
                return
            }
        }
    }

    private func handle(_ payload: Data) {
        let (etype, images) = VuerProtocol.parseInbound(payload)
        guard !etype.isEmpty else { return }
        callbackQueue.async { [weak self] in
            guard let self else { return }
            self.onEventType?(etype)
            for frame in images { self.onImage?(frame) }
        }
    }
}

// MARK: - URLSession delegate

extension VuerClient: URLSessionWebSocketDelegate {
    /// 接收自签名证书
    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard allowInsecureTLS,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        guard task === webSocketTask else { return }
        state = .connected
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        guard task === webSocketTask else { return }
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        state = .failed("服务端关闭连接 \(closeCode.rawValue) \(text)")
    }
}
