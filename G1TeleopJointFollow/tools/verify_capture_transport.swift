// macOS integration harness; started by test_capture_transport.py against a loopback PC2 service.
import Foundation

@main
struct VerifyCaptureTransport {
    static func main() async throws {
        let api = CaptureAPI(host: "127.0.0.1", port: Int(CommandLine.arguments[1])!, token: "test-pairing-token")
        let temp = URL(fileURLWithPath: CommandLine.arguments[2])
        let pairing = temp.appendingPathComponent("G1Pairing.token")
        let fixture = "local-test-credential"
        try Data((fixture + "\r\n").utf8).write(to: pairing)
        let imported = try CaptureSecret.importProvisionedFile(at: pairing) { $0 == fixture }
        guard imported == fixture, !FileManager.default.fileExists(atPath: pairing.path) else {
            throw CaptureFailure("Token import or cleanup failed")
        }
        try Data(fixture.utf8).write(to: pairing)
        do {
            _ = try CaptureSecret.importProvisionedFile(at: pairing) { _ in false }
            throw CocoaError(.fileWriteUnknown)
        } catch is CaptureFailure {}
        guard FileManager.default.fileExists(atPath: pairing.path) else {
            throw CaptureFailure("Removed token before keychain acknowledgement")
        }
        try Data(("contains space" + fixture).utf8).write(to: pairing)
        do {
            _ = try CaptureSecret.importProvisionedFile(at: pairing) { _ in true }
            throw CocoaError(.fileReadUnknown)
        } catch is CaptureFailure {}
        guard FileManager.default.fileExists(atPath: pairing.path) else {
            throw CaptureFailure("Removed invalid token")
        }
        let clock = try await api.clockObservation()
        guard clock["robot_unix_ns"] != nil else { throw CaptureFailure("Missing robot clock") }
        let id = UUID().uuidString.lowercased()
        let path = "sessions/" + id
        _ = try await api.request("POST", "sessions", json: ["id": id, "name": "分块校验", "metadata": ["clock": clock]])
        let renewal = try await api.request("POST", path + "/heartbeat", json: [:])
        guard renewal["state"] as? String == "recording", renewal["sensors"] != nil else {
            throw CaptureFailure("Heartbeat failed to renew recording")
        }
        _ = try await api.request("POST", path + "/stop", json: [:])
        let file = temp.appendingPathComponent("main-left.mjpeg")
        let bytes = Data((0..<(2 * 1024 * 1024 + 53)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        let prefix = bytes.prefix(702_831)
        // Deliberately resume in the middle of a 1 MiB chunk.
        _ = try await api.request("PUT", path + "/files/" + file.lastPathComponent, offset: 0, bytes: prefix)
        let observed = try await api.request("GET", path)["uploads"] as? [String: NSNumber]
        let inventory = try await api.transfer(file, session: id, existing: observed?[file.lastPathComponent]?.int64Value)
        let empty = temp.appendingPathComponent("hands.ndjson")
        try Data().write(to: empty)
        let emptyInventory = try await api.transfer(empty, session: id, existing: nil)
        let remote = try await api.request("POST", path + "/finish", json: [
            "files": [file.lastPathComponent: inventory, empty.lastPathComponent: emptyInventory],
            "metadata": ["capture_complete": false]
        ])
        guard remote["state"] as? String == "finished", remote["completeness"] as? String == "partial" else {
            throw CaptureFailure("Unexpected final state")
        }
        let saved = remote["files"] as? [String: Any] ?? [:]
        let local = [file.lastPathComponent: try await CaptureAPI.inventory(of: file),
                     empty.lastPathComponent: try await CaptureAPI.inventory(of: empty)]
        guard NSDictionary(dictionary: saved).isEqual(to: local) else { throw CaptureFailure("Resume inventory mismatch") }
        let archived = URL(fileURLWithPath: remote["path"] as! String).appendingPathComponent("vision_pro")
        guard try Data(contentsOf: archived.appendingPathComponent(file.lastPathComponent)) == bytes else {
            throw CaptureFailure("Archived bytes differ")
        }
    }
}
