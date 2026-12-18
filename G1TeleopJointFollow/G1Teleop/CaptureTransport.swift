import CryptoKit
import Foundation
import Security

struct CaptureFailure: LocalizedError {
    let message: String
    let status: Int?
    init(_ message: String, status: Int? = nil) { self.message = message; self.status = status }
    var errorDescription: String? { message }
}

enum CaptureSecret {
    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "G1TeleopJointFollow",
        kSecAttrAccount as String: "robot-capture-token"
    ]

    static func read() -> String {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Imports an optional first-run file delivered through the paired developer connection.
    /// Never includes the token in an error message. A failed import leaves the source for retry.
    static func importProvisionedFile(at file: URL, store: (String) -> Bool) throws -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              (16...514).contains(attributes.fileSize ?? 0) else {
            throw CaptureFailure("配对文件无效，请重新传入或手动输入令牌")
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var bytes = try input.read(upToCount: 515) ?? Data()
        if bytes.last == 10 {
            bytes.removeLast()
            if bytes.last == 13 { bytes.removeLast() }
        }
        guard (16...512).contains(bytes.count), bytes.allSatisfy({ (33...126).contains($0) }) else {
            throw CaptureFailure("配对文件格式无效，请重新传入或手动输入令牌")
        }
        let token = String(decoding: bytes, as: UTF8.self)
        guard store(token) else { throw CaptureFailure("无法保存配对令牌，文件已保留，可手动输入") }
        try FileManager.default.removeItem(at: file)
        return token
    }

    static func save(_ token: String) -> Bool {
        if token.isEmpty {
            let status = SecItemDelete(key as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let attributes = [kSecValueData as String: Data(token.utf8),
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(key.merging(attributes) { _, value in value } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}

private final class CaptureRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct CaptureAPI {
    let host: String
    let port: Int
    let token: String
    private static let network = URLSession(configuration: .ephemeral, delegate: CaptureRedirectPolicy(), delegateQueue: nil)
    static func unixNS() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }

    /// A read-only status request uses the same redirect policy as recording uploads.
    func readStatus<T: Decodable & Sendable>(_ path: String, as type: T.Type) async throws -> T {
        var address = URLComponents()
        address.scheme = "http"
        address.host = host
        address.port = (1...65535).contains(port) ? port : nil
        address.path = path
        guard !host.isEmpty, address.port != nil, let url = address.url else {
            throw CaptureFailure("机器人地址或端口无效")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await Self.network.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw CaptureFailure("服务器响应无效") }
        guard response.statusCode == 200 else {
            throw CaptureFailure("HTTP \(response.statusCode)", status: response.statusCode)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func request(_ method: String, _ path: String, json: [String: Any]? = nil,
                 offset: Int64? = nil, bytes: Data? = nil) async throws -> [String: Any] {
        guard (1...65535).contains(port) else { throw CaptureFailure("录制服务端口无效") }
        var address = URLComponents()
        address.scheme = "http"; address.host = host; address.port = port
        address.path = "/v1/" + path
        if let offset { address.queryItems = [URLQueryItem(name: "offset", value: String(offset))] }
        guard !token.isEmpty, let url = address.url else {
            throw CaptureFailure("请填写录制服务地址、端口与配对令牌")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = path.hasSuffix("/finish") ? 300 : (path.hasSuffix("/heartbeat") ? 4 : 30)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let bytes {
            request.httpBody = bytes
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.network.data(for: request)
        let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let http = response as? HTTPURLResponse else { throw CaptureFailure("录制服务响应无效") }
        guard (200..<300).contains(http.statusCode) else {
            throw CaptureFailure(result?["error"] as? String ?? "HTTP \(http.statusCode)", status: http.statusCode)
        }
        guard let result else { throw CaptureFailure("录制服务未返回 JSON") }
        return result
    }

    func clockObservation() async throws -> [String: Any] {
        let send = Self.unixNS()
        let start = ProcessInfo.processInfo.systemUptime
        let response = try await request("GET", "time")
        let receive = Self.unixNS()
        guard let robot = response["unix_ns"] as? NSNumber else { throw CaptureFailure("机器人时钟响应无效") }
        return ["avp_send_unix_ns": send, "avp_receive_unix_ns": receive, "robot_unix_ns": robot,
                "rtt_ms": (ProcessInfo.processInfo.systemUptime - start) * 1000,
                "estimated_robot_minus_avp_ns": robot.int64Value - (send + (receive - send) / 2)]
    }

    static func inventory(of file: URL) async throws -> [String: Any] {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var digest = SHA256()
        var size: Int64 = 0
        while let bytes = try reader.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            digest.update(data: bytes)
            size += Int64(bytes.count)
        }
        return ["size": size, "sha256": digest.finalize().map { String(format: "%02x", $0) }.joined()]
    }

    // Network acknowledgements and chunk offsets are authoritative on every retry.
    func transfer(_ file: URL, session: String, existing: Int64?) async throws -> [String: Any] {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let size = try reader.seekToEnd()
        guard size <= UInt64(Int64.max), existing ?? 0 >= 0, UInt64(existing ?? 0) <= size else {
            throw CaptureFailure("本机文件大小与机器人副本不符：" + file.lastPathComponent)
        }
        try reader.seek(toOffset: 0)
        var hash = SHA256(), position: Int64 = 0
        let remote = existing ?? 0
        let endpoint = "sessions/\(session)/files/\(file.lastPathComponent)"
        while let bytes = try reader.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            hash.update(data: bytes)
            let end = position + Int64(bytes.count)
            if end > remote {
                let begin = max(position, remote)
                let payload = Data(bytes.dropFirst(Int(begin - position)))
                let response = try await request("PUT", endpoint, offset: begin, bytes: payload)
                guard (response["size"] as? NSNumber)?.int64Value == end else {
                    throw CaptureFailure("分块写入未被完整确认：" + file.lastPathComponent)
                }
            }
            position = end
        }
        if size == 0, existing == nil { _ = try await request("PUT", endpoint, offset: 0, bytes: Data()) }
        guard position == Int64(size) else { throw CaptureFailure("读取期间文件大小发生变化") }
        return ["size": Int64(size), "sha256": hash.finalize().map { String(format: "%02x", $0) }.joined()]
    }
}
