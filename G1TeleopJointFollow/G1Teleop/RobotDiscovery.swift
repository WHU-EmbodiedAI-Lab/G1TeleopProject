import CryptoKit
import Foundation
import Network
import Observation

/// Advertise the foreground App. A paired PC2 signs the route it used to reach this headset.
@MainActor @Observable
final class RobotDiscovery {
    var status = "等待配对"
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var connections: [UUID: NWConnection] = [:]
    @ObservationIgnored private var generation = UUID()

    func start(token: @escaping () -> String, found: @escaping (String, Int, Int, Int) -> Void) {
        guard listener == nil else { return }
        do {
            let incoming = try NWListener(using: .tcp)
            incoming.service = NWListener.Service(type: "_g1-avp._tcp")
            let current = UUID()
            generation = current
            incoming.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.generation == current else { return }
                    switch state {
                    case .ready: self.status = "等待机器人发现头显"
                    case .failed(let error):
                        self.stop()
                        self.status = error.localizedDescription
                        self.retry = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(5))
                            guard !Task.isCancelled else { return }
                            self?.start(token: token, found: found)
                        }
                    default: break
                    }
                }
            }
            incoming.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == current else { connection.cancel(); return }
                    self.accept(connection, token: token(), found: found)
                }
            }
            listener = incoming
            incoming.start(queue: .main)
        } catch { status = error.localizedDescription }
    }

    func stop() {
        generation = UUID()
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        status = "自动发现已关闭"
    }

    private func accept(_ connection: NWConnection, token: String,
                        found: @escaping (String, Int, Int, Int) -> Void) {
        guard !token.isEmpty, connections.count < 8 else {
            connection.cancel()
            if token.isEmpty { status = "请先填写机器人的配对令牌" }
            return
        }
        let id = UUID()
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = SymmetricKey(data: Data(token.utf8))
        connections[id] = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.connections.removeValue(forKey: id)?.cancel()
        }
        connection.send(content: Data((nonce + "\n").utf8), completion: .contentProcessed { _ in })
        receiveLine(connection, prefix: Data()) { [weak self] line in
            guard let self, self.connections[id] != nil else { return }
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 7, fields[0] == "g1-avp-v1", fields[1] == nonce,
                  IPv4Address(fields[2]) != nil,
                  let vuer = UInt16(fields[3]), let panel = UInt16(fields[4]),
                  let capture = UInt16(fields[5]), min(vuer, panel, capture) > 0 else {
                connection.cancel()
                return
            }
            let message = fields.dropLast().joined(separator: " ")
            let signature = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
            let hex = signature.map { String(format: "%02x", $0) }.joined()
            guard hex == fields[6] else {
                self.status = "配对失败，请核对机器人的令牌"
                connection.cancel()
                return
            }
            self.status = "已配对机器人 " + fields[2]
            let ack = HMAC<SHA256>.authenticationCode(for: Data(("accepted " + message).utf8), using: key)
            let response = ack.map { String(format: "%02x", $0) }.joined() + "\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            found(fields[2], Int(vuer), Int(panel), Int(capture))
        }
    }

    private func receiveLine(_ connection: NWConnection, prefix: Data, finished: @escaping (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 - prefix.count) { [weak self] part, _, eof, error in
            Task { @MainActor in
                var buffer = prefix
                if let part { buffer.append(part) }
                if let end = buffer.firstIndex(of: 10), let line = String(data: buffer[..<end], encoding: .ascii) {
                    finished(line)
                } else if !eof, error == nil, buffer.count < 256 {
                    self?.receiveLine(connection, prefix: buffer, finished: finished)
                } else { connection.cancel() }
            }
        }
    }
}
