import Darwin
import Foundation
import Network
import Security

/// The local credential is independent of both PC2 roles. Never pass through
/// request headers, expose a general proxy, or retry a command after reconnect.
@MainActor final class ManualHTTPServer {
    typealias Handler = @MainActor @Sendable (String, Data) async -> (Int, Data)
    private var listener: NWListener?
    private var startup: Task<Void, Never>?
    private var clients: [ObjectIdentifier: (connection: NWConnection, job: Task<Void, Never>)] = [:]

    func start(handler: @escaping Handler, onState: @escaping @MainActor @Sendable (String) -> Void) {
        guard listener == nil, startup == nil else { return }
        onState("本机 API 正在启动")
        startup = Task { [weak self] in
            let token = await Task.detached { try? ManualToken.load() }.value
            guard let self, !Task.isCancelled else { return }
            self.startup = nil
            guard let token else {
                onState("本机 API 凭据不可用，请检查 manual-api.token 及其权限")
                return
            }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: 18796)
            parameters.acceptLocalOnly = true
            guard let server = try? NWListener(using: parameters) else {
                onState("本机 API 启动失败")
                return
            }
            self.listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready where server.port == 18796: onState("本机 API · 127.0.0.1:18796")
                    case .waiting: onState("本机 API 等待端口 18796")
                    case .ready, .failed, .cancelled:
                        self.stop()
                        onState("本机 API 不可用，请检查端口 18796")
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server, self.clients.count < 8,
                          case .hostPort(.ipv4(let ip), _) = connection.endpoint,
                          ip.rawValue == IPv4Address.loopback.rawValue else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection, token: token, handler: handler)
                }
            }
            server.start(queue: .main)
        }
    }

    func stop() {
        startup?.cancel()
        startup = nil
        listener?.cancel()
        listener = nil
        for client in clients.values {
            client.job.cancel()
            client.connection.forceCancel()
        }
        clients.removeAll()
    }

    private func accept(_ connection: NWConnection, token: Data, handler: @escaping Handler) {
        let id = ObjectIdentifier(connection)
        connection.start(queue: .main)
        let job = Task { [weak self] in
            defer {
                connection.cancel()
                self?.clients[id] = nil
            }
            let response: (Int, Data)
            do {
                let (path, body) = try await ManualRequest.read(connection, token: token)
                guard !Task.isCancelled else { return }
                response = await handler(path, body)
            } catch ManualRequest.denied {
                response = (401, Data(#"{"error":"unauthorized"}"#.utf8))
            } catch {
                response = (400, Data(#"{"error":"invalid_request"}"#.utf8))
            }
            guard !Task.isCancelled else { return }
            let (code, body) = response
            let header = "HTTP/1.1 \(code) \(code < 300 ? "OK" : "Error")\r\nConnection: close\r\n"
                + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
            await withCheckedContinuation { done in
                connection.send(content: Data(header.utf8) + body, contentContext: .finalMessage,
                                completion: .contentProcessed { _ in done.resume() })
            }
        }
        clients[id] = (connection, job)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let connection, let client = self?.clients[id], client.connection === connection else { return }
            client.job.cancel()
            connection.forceCancel()
        }
    }
}

extension ManualHTTPServer {
    // The loopback listener and PC2 transport must accept the same command paths.
    nonisolated static func isCommand(_ path: String) -> Bool {
        ["mode", "retake", "joint", "target", "move", "jog", "deepseek",
         "keepalive", "vla", "pose", "hold", "stop", "estop"]
            .contains { path == "/v1/manual/" + $0 }
    }
}

/// One bounded HTTP/1.1 request per loopback connection. Only the PC2 manual
/// controller interprets command fields and checks the current control epoch.
private enum ManualRequest: Error {
    case invalid, denied

    static func read(_ connection: NWConnection, token: Data) async throws -> (String, Data) {
        var bytes = Data()
        let end = Data("\r\n\r\n".utf8)
        let deadline = ContinuousClock.now + .seconds(2)
        while bytes.range(of: end) == nil {
            guard bytes.count < 8192 else { throw invalid }
            bytes += try await chunk(connection, max: 8192 - bytes.count)
        }
        guard let boundary = bytes.range(of: end),
              let header = String(data: bytes[..<boundary.lowerBound], encoding: .ascii) else { throw invalid }
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].components(separatedBy: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { throw invalid }
        let path = parts[1]
        let status = path == "/v1/manual/status"
        let stop = path == "/v1/manual/stop" || path == "/v1/manual/estop"
        let command = ManualHTTPServer.isCommand(path)
        guard (parts[0] == "GET" && status) || (parts[0] == "POST" && command) else { throw invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line.utf8.allSatisfy({ (32...126).contains($0) }) else { throw invalid }
            let name = line[..<colon].lowercased()
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), headers[name] == nil,
                  !name.hasPrefix("sec-fetch-"), !name.hasPrefix("x-forwarded-"),
                  !["origin", "referer", "forwarded", "expect", "transfer-encoding", "content-encoding",
                    "upgrade", "trailer"].contains(name) else { throw invalid }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["host"] == "127.0.0.1:18796" else { throw invalid }
        let provided = (headers["authorization"] ?? "").utf8
        let expected = Data("Bearer ".utf8) + token
        guard provided.count == expected.count,
              zip(provided, expected).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { throw denied }
        let size = headers["content-length"] ?? "0"
        guard let length = Int(size), String(length) == size, (0...4096).contains(length),
              status ? length == 0 : (stop || length > 0) else { throw invalid }
        var body = Data(bytes[boundary.upperBound...])
        while body.count < length {
            body += try await chunk(connection, max: length - body.count)
        }
        guard body.count == length, ContinuousClock.now < deadline else { throw invalid }
        if length == 0 { return (path, status ? Data() : Data("{}".utf8)) }
        let type = headers["content-type"]?.lowercased().replacingOccurrences(of: " ", with: "")
        guard type == "application/json" || type == "application/json;charset=utf-8",
              String(data: body, encoding: .utf8) != nil,
              (try? JSONSerialization.jsonObject(with: body)) is [String: Any] else { throw invalid }
        return (path, body)
    }

    private static func chunk(_ connection: NWConnection, max: Int) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { result in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else {
                    result.resume(throwing: invalid)
                    return
                }
                result.resume(returning: data)
            }
        }
    }
}

private enum ManualToken {
    static func load() throws -> Data {
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY
        let root = open(URL.applicationSupportDirectory.path, flags)
        guard root >= 0 else { throw ManualRequest.denied }
        defer { close(root) }
        let folder = "local.tealab.G1CameraPreview"
        guard mkdirat(root, folder, 0o700) == 0 || errno == EEXIST else { throw ManualRequest.denied }
        let directory = openat(root, folder, flags)
        guard directory >= 0 else { throw ManualRequest.denied }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw ManualRequest.denied }
        let name = "manual-api.token"
        let fileFlags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let created = openat(directory, name, fileFlags | O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if created >= 0 {
            let handle = FileHandle(fileDescriptor: created, closeOnDealloc: true)
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess
            else { throw ManualRequest.denied }
            let key = random.map { String(format: "%02x", $0) }.joined()
            try handle.write(contentsOf: Data((key + "\n").utf8))
            try handle.close()
        } else if errno != EEXIST { throw ManualRequest.denied }
        let fd = openat(directory, name, fileFlags | O_RDONLY)
        guard fd >= 0 else { throw ManualRequest.denied }
        defer { close(fd) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600, info.st_size == 65,
              let bytes = try handle.read(upToCount: 66), bytes.count == 65, bytes.last == 10,
              bytes.dropLast().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw ManualRequest.denied }
        return bytes.dropLast()
    }
}
