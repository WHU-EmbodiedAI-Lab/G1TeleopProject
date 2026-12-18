import Foundation
import CryptoKit
import ImageIO
import Security
import os

nonisolated struct CameraProfile: Equatable, Sendable, Codable {
    enum Quality: String, Codable, CaseIterable, Sendable {
        case auto, smooth, balanced, detail
    }
    static let rates = [10, 30, 60]
    var fps = 30
    var quality: Quality = .auto
}

/// 前向广角 USB 单路图传。逐帧解码、交付后回 ack。
nonisolated struct USBCameraStream: Sendable {
    private static var token: String { Bundle.main.object(forInfoDictionaryKey: "G1USBCameraToken") as? String ?? "" }
    private static var pin: String { Bundle.main.object(forInfoDictionaryKey: "G1USBCameraCertSHA256") as? String ?? "" }
    static var configured: Bool { isHexKey(token) && isHexKey(pin) }

    private static func isHexKey(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    enum Status: Sendable, Equatable {
        case waiting(String)
        case streaming(fps: Double, kbps: Double, legacy: Bool = false)

        var live: Bool {
            if case .streaming = self { return true }
            return false
        }

        var fps: Double {
            if case let .streaming(rate, _, _) = self { return rate }
            return 0
        }

        var label: String {
            switch self {
            case let .waiting(message): return message
            case let .streaming(rate, bandwidth, legacy):
                #if targetEnvironment(simulator)
                return rate == 0 ? "模拟画面" : String(format: "模拟 · %.1f fps", rate)
                #else
                if legacy { return rate > 0 ? String(format: "旧服务 · %.1f fps", rate) : "旧服务 · 上限 10 fps" }
                guard rate > 0 else { return "已连接" }
                return String(format: "%.1f fps · %.0f KB/s", rate, bandwidth)
                #endif
            }
        }
    }

    static func endpoint(host: String, profile: CameraProfile = .init(), legacy: Bool = false) -> URL? {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CameraProfile.rates.contains(profile.fps), !address.isEmpty, address.utf8.count <= 253,
              address.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }
        let query = legacy ? "fps=10" : "fps=\(profile.fps)&quality=\(profile.quality.rawValue)"
        return URL(string: "wss://\(address):8102/v1/camera/front?\(query)")
    }

    typealias FrameHandler = @MainActor @Sendable (CGImage) async -> Void
    typealias StatusHandler = @MainActor @Sendable (Status) -> Void

    static func run(host: String, profile: CameraProfile = .init(),
                    onFrame: @escaping FrameHandler, onStatus: @escaping StatusHandler) async {
        await run(host: host, profile: profile, token: token, pin: pin,
                  onFrame: onFrame, onStatus: onStatus)
    }

    /// 显式参数用于 Mac 端联调，不把配对信息写进测试代码或命令行参数。
    @concurrent
    static func run(host: String, profile: CameraProfile = .init(), token: String, pin: String,
                    onFrame display: @escaping FrameHandler, onStatus report: @escaping StatusHandler) async {
        let onFrame: FrameHandler = { if !Task.isCancelled { await display($0) } }
        let onStatus: StatusHandler = { if !Task.isCancelled { report($0) } }
        guard isHexKey(token), isHexKey(pin) else { return await onStatus(.waiting("相机未配对")) }
        guard let url = endpoint(host: host, profile: profile), let address = url.host,
              let previousURL = endpoint(host: host, legacy: true) else {
            return await onStatus(.waiting("相机地址无效"))
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 5
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        var delay = 0.5
        var legacy = false
        while !Task.isCancelled {
            request.url = legacy ? previousURL : url
            let trust = PinnedCamera(host: address, pin: pin)
            let session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 1_048_576
            let deadline = OSAllocatedUnfairLock(initialState: ContinuousClock.now + .seconds(5))
            // 独立看门狗既覆盖握手，也处理网络半开和 ack 卡住的情况。
            let watchdog = Task {
                while !Task.isCancelled {
                    let limit = deadline.withLock { $0 }
                    if .now >= limit {
                        socket.cancel()
                        return
                    }
                    // 首帧到达时握手超时将缩短，不能再等到原来的五秒。
                    let wake = min(limit, .now + .seconds(1))
                    do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
                }
            }
            let failure: String
            var receivedFrame = false
            do {
                await onStatus(.waiting("连接中"))
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    socket.resume()
                    var start = ContinuousClock.now
                    var count = 0
                    var bytes = 0
                    while !Task.isCancelled {
                        let message = try await socket.receive()
                        try Task.checkCancellation()
                        if case .string(let reason) = message { throw Failure(remote: reason) }
                        guard case .data(let jpeg) = message, let frame = decode(jpeg) else {
                            throw Failure.invalid
                        }
                        deadline.withLock { $0 = .now + .milliseconds(1500) }
                        await onFrame(frame)
                        try Task.checkCancellation()
                        let now = ContinuousClock.now
                        if !receivedFrame {
                            receivedFrame = true
                            start = now
                            await onStatus(.streaming(fps: 0, kbps: 0, legacy: legacy))
                        } else {
                            count += 1
                            bytes += jpeg.count
                            let span = now - start
                            if span >= .seconds(1) {
                                delay = 0.5
                                let seconds = span / Duration.seconds(1)
                                await onStatus(.streaming(fps: Double(count) / seconds,
                                                          kbps: Double(bytes) / seconds / 1024, legacy: legacy))
                                count = 0
                                bytes = 0
                                start = now
                            }
                        }
                        try await socket.send(.string("ack"))
                    }
                } onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                    session.invalidateAndCancel()
                }
                failure = "连接中断"
            } catch let e as Failure {
                failure = e.rawValue
            } catch {
                let code = (socket.response as? HTTPURLResponse)?.statusCode
                if trust.rejected.withLock({ $0 }) { failure = "证书不匹配" }
                else if code == 401 || code == 403 { failure = "配对失效" }
                else if code == 409 { failure = "相机被占用" }
                // Older PC2 builds reject the new query with HTTP 400. On some OS
                // versions URLSession only exposes badServerResponse for a failed upgrade.
                else if !legacy && !receivedFrame && (code == 400 ||
                            (code == nil && (error as? URLError)?.code == .badServerResponse)) {
                    legacy = true
                    failure = "正在兼容旧服务"
                }
                else { failure = "信号中断" }
            }
            watchdog.cancel()
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            guard !Task.isCancelled else { return }
            if receivedFrame { legacy = false }
            await onStatus(.waiting(failure))
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(6, delay * 2)
        }
    }

    private enum Failure: String, Error {
        case busy = "相机被占用", offline = "相机离线", timeout = "取帧超时", invalid = "画面异常"
        init(remote: String) {
            switch remote {
            case "busy": self = .busy
            case "offline": self = .offline
            case "timeout": self = .timeout
            default: self = .invalid
            }
        }
    }

    static func decode(_ jpeg: Data) -> CGImage? {
        autoreleasepool {
            guard jpeg.starts(with: [0xff, 0xd8]), let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  CGImageSourceGetStatus(src) == .statusComplete,
                  let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = info[kCGImagePropertyPixelWidth] as? Int, (1...1920).contains(w),
                  let h = info[kCGImagePropertyPixelHeight] as? Int, (1...1080).contains(h) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 848,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        }
    }
}

/// 仅信任配对的自签名叶证书，拒绝重定向，不向其他服务发送相机令牌。
private nonisolated final class PinnedCamera: NSObject, URLSessionTaskDelegate {
    private let host: String
    private let pin: String
    let rejected = OSAllocatedUnfairLock(initialState: false)

    init(host: String, pin: String) {
        self.host = host
        self.pin = pin
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == host.lowercased(), space.port == 8102,
              let trust = space.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let cert = chain.first,
              SHA256.hash(data: SecCertificateCopyData(cert) as Data).map({ String(format: "%02x", $0) }).joined() == pin else {
            rejected.withLock { $0 = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
