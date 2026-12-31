import Foundation

@main
struct DiagnosticTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = DiagnosticStore(directory: root)
        precondition(TeleopDiagnostics.operation("/cmd?c=CMD_START.42.445") == "CMD_START")
        precondition(TeleopDiagnostics.operation("/cmd?c=CMD_START_ARMS.42.445") == "CMD_START_ARMS")
        precondition(TeleopDiagnostics.operation("/cmd?c=CMD_HEAD_OFF") == "CMD_HEAD_OFF")
        precondition(TeleopDiagnostics.operation("/health?token=secret") == "other")
        precondition(TeleopDiagnostics.code("rejected_by_controller") == "rejected_by_controller")
        precondition(TeleopDiagnostics.code("192.0.2.1") == "other")
        for word in ["https://server.local/token", "wss://robot:8000", "Authorization: Bearer secret",
                     "api_key=secret", "token: secret", "pin=secret", "/Users/secret/test", "fe80::1:feed",
                     "10.0.0.1", "secret@host.org", "robot.local", String(repeating: "z", count: 64)] {
            log.append("redaction", "failure \(word)\nline")
        }
        let snapshot = try await log.snapshot()
        precondition(snapshot.split(separator: "\n").count == 12)
        for word in ["server.local", "wss://", "secret", "fe80", "10.0.0.1", "robot.local", "zzzz"] {
            precondition(!snapshot.contains(word))
        }
        let restarted = DiagnosticStore(directory: root)
        restarted.append("test", "new session")
        let combined = try await restarted.snapshot()
        precondition(combined.hasPrefix(snapshot) && combined.contains("new session"))
        _ = try await restarted.snapshot(clear: true)
        let cleared = try await restarted.snapshot()
        precondition(cleared.isEmpty)
        let ring = DiagnosticStore(directory: root, maxBytes: 256)
        for i in 0..<200 { ring.append("control", "entry=\(i)") }
        let rotated = try await ring.snapshot()
        precondition(rotated.utf8.count <= 4 * 256 && !rotated.contains("entry=0\n") && rotated.hasSuffix("entry=199\n"))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(files.count == 4)
        _ = try await ring.snapshot(clear: true)
        ring.append("test", "after clear")
        let fresh = try await ring.snapshot()
        precondition(fresh.hasSuffix("after clear\n") && !fresh.contains("entry="))
        print("Diagnostic redaction, session retention, rotation and clear passed")
    }
}
