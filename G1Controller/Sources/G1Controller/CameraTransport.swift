import CryptoKit
import Darwin
import Foundation
import ImageIO
import Security
import os

enum CameraFailure: String, Error, Sendable {
    case pairing = "配对文件无效"
    case address = "请填写 PC2 主机名或 IPv4 地址"
    case rejected = "相机令牌未通过验证"
    case certificate = "证书指纹不匹配"
    case busy = "相机已由其他客户端占用"
    case offline = "未检测到相机"
    case timeout = "接收超时"
    case interrupted = "连接中断"
    case invalid = "JPEG 画面异常"
    case calibration = "相机标定无效，请在标定面板检查设置"

    init(serverMessage: String) {
        switch serverMessage {
        case "busy": self = .busy
        case "offline": self = .offline
        case "timeout": self = .timeout
        default: self = .invalid
        }
    }
}

// Never import Xcode includes, environment variables, comments as data or persistent secrets.
struct CameraPairing: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let token: String
    fileprivate let pin: String
    var description: String { "CameraPairing(<redacted>)" }
    var debugDescription: String { description }

    init(text: String) throws {
        guard text.utf8.count <= 4096 else { throw CameraFailure.pairing }
        let assignment = try NSRegularExpression(pattern:
            #"^(G1_USB_TOKEN|G1_USB_PIN)(?:\[sdk=xros\*\])?[ \t]*=[ \t]*([a-fA-F0-9]{64})$"#)
        var fields = [String: String]()
        for line in text.components(separatedBy: .newlines) {
            let row = line.trimmingCharacters(in: .whitespaces)
            if row.isEmpty || row.hasPrefix("//") { continue }
            guard let m = assignment.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)),
                  let key = Range(m.range(at: 1), in: row),
                  let value = Range(m.range(at: 2), in: row),
                  fields[String(row[key])] == nil else { throw CameraFailure.pairing }
            fields[String(row[key])] = String(row[value])
        }
        guard let token = fields["G1_USB_TOKEN"], let pin = fields["G1_USB_PIN"] else {
            throw CameraFailure.pairing
        }
        self.token = token
        self.pin = pin.lowercased()
    }

    init(file: URL) throws {
        guard file.isFileURL, file.pathExtension.lowercased() == "xcconfig" else { throw CameraFailure.pairing }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CameraFailure.pairing }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (1...4096).contains(info.st_size),
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 4097),
              bytes.count == info.st_size, let text = String(data: bytes, encoding: .utf8) else {
            throw CameraFailure.pairing
        }
        try self.init(text: text)
    }

    func matchesCertificate(_ der: Data) -> Bool {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined() == pin
    }
}

struct CameraEndpoint: Sendable {
    let host: String
    let camera: USBCamera
    let settings: CameraDisplaySettings
    var channel: TrafficChannel {
        switch camera {
        case .front: .front
        case .left: .left
        case .right: .right
        }
    }
    let pairing: CameraPairing

    static func hostname(_ name: String) -> String? {
        let host = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (1...253).contains(host.utf8.count) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else { return nil }
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            guard labels.count == 4, labels.allSatisfy({ UInt8($0).map(String.init) == String($0) })
                else { return nil }
        }
        return host
    }

    init(host: String, camera: USBCamera, settings: CameraDisplaySettings, pairing: CameraPairing) throws {
        guard let name = Self.hostname(host), CameraDisplaySettings.rates.contains(settings.fps),
              CameraDisplaySettings.qualities.contains(settings.quality) else { throw CameraFailure.address }
        self.host = name
        self.camera = camera
        self.settings = settings
        self.pairing = pairing
    }

    func request() throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "wss"
        url.host = host
        url.port = 8102
        url.path = "/v1/camera/" + camera.rawValue
        url.queryItems = [URLQueryItem(name: "fps", value: String(settings.fps)),
                          URLQueryItem(name: "quality", value: settings.quality)]
        guard let target = url.url, target.host == host else { throw CameraFailure.address }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer " + pairing.token, forHTTPHeaderField: "Authorization")
        return request
    }
}

struct CameraPacket: Sendable {
    let jpeg: Data
    let image: CGImage
    let received: Double
    static let maxBytes = 512 * 1024

    init(jpeg: Data, received: Double, rectification: CameraRectification? = nil) throws {
        guard jpeg.count <= Self.maxBytes, jpeg.starts(with: [0xff, 0xd8]),
              jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == 848,
              info[kCGImagePropertyPixelHeight] as? Int == 480,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
              else { throw CameraFailure.invalid }
        self.jpeg = jpeg
        // Send the untouched JPEG to recorders. Only rectify the display image.
        self.image = try rectification?.render(image) ?? image
        self.received = received
    }
}

private final class CameraTLS: NSObject, URLSessionTaskDelegate {
    private let endpoint: CameraEndpoint
    let rejected = OSAllocatedUnfairLock(initialState: false)

    init(_ endpoint: CameraEndpoint) { self.endpoint = endpoint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == endpoint.host, space.port == 8102,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              endpoint.pairing.matchesCertificate(SecCertificateCopyData(leaf) as Data) else {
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

typealias CameraDelivery = @MainActor @Sendable (CameraPacket) -> Void
typealias CameraReader = @Sendable (CameraEndpoint, @escaping CameraDelivery) async throws -> Void

enum CameraTransport {
    // A busy reply ends this attempt without reclaiming a device.
    static func run(_ endpoint: CameraEndpoint, deliver: @escaping CameraDelivery) async throws {
        try Task.checkCancellation()
        let request = try endpoint.request()
        // One lookup table per fixed calibration and feed lifetime.
        let rectification = try CameraRectification(endpoint.settings.optics)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 5
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let trust = CameraTLS(endpoint)
        let session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = CameraPacket.maxBytes
        let deadline = OSAllocatedUnfairLock(initialState: ContinuousClock.now + .seconds(5))
        let watchdog = Task {
            while !Task.isCancelled {
                if deadline.withLock({ $0 <= .now }) {
                    socket.cancel()
                    session.invalidateAndCancel()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
        }
        defer {
            watchdog.cancel()
            socket.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                socket.resume()
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    let received = ProcessInfo.processInfo.systemUptime
                    try Task.checkCancellation()
                    guard case .data(let bytes) = message else {
                        if case .string(let code) = message { throw CameraFailure(serverMessage: code) }
                        throw CameraFailure.invalid
                    }
                    TrafficMeter.shared.add(endpoint.channel, fromG1: Int64(bytes.count))
                    let packet = try autoreleasepool {
                        try CameraPacket(jpeg: bytes, received: received, rectification: rectification)
                    }
                    deadline.withLock { $0 = .now + .milliseconds(1500) }
                    await deliver(packet)
                    try Task.checkCancellation()
                    let reply = "ack"
                    try await socket.send(.string(reply))
                    TrafficMeter.shared.add(endpoint.channel, toG1: Int64(reply.utf8.count))
                }
            } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
            }
        } catch let failure as CameraFailure {
            throw failure
        } catch {
            try Task.checkCancellation()
            if trust.rejected.withLock({ $0 }) { throw CameraFailure.certificate }
            if let code = (socket.response as? HTTPURLResponse)?.statusCode {
                if [401, 403].contains(code) { throw CameraFailure.rejected }
                if code == 409 { throw CameraFailure.busy }
                if code == 404 { throw CameraFailure.offline }
            }
            if deadline.withLock({ $0 <= .now }) { throw CameraFailure.timeout }
            throw CameraFailure.interrupted
        }
    }
}
