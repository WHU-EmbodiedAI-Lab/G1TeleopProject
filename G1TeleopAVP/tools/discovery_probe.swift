// macOS only. No control, motion, recording or video requests.
import Foundation

@main
struct DiscoveryProbe {
    @MainActor static func main() async throws {
        let good = #"{"proc":"running","ready":true,"following":false,"paused":true,"recording":false,"teleop_port":true}"#
        let decoder = JSONDecoder()
        let valid = try decoder.decode(RobotSnapshot.self, from: Data(good.utf8))
        precondition(valid.ready && valid.teleopPort)
        for invalid in ["{}", #"{"status":"error","msg":"Unauthorized"}"#, #"{"ok":true}"#,
                        good.replacingOccurrences(of: "running", with: "unknown"),
                        good.replacingOccurrences(of: "teleop_port", with: "other")] {
            precondition((try? decoder.decode(RobotSnapshot.self, from: Data(invalid.utf8))) == nil)
        }
        print("G1 state validation OK")
        guard CommandLine.arguments.contains("--live") else { return }
        let discovery = G1Bonjour()
        discovery.start()
        defer { discovery.stop() }
        for _ in 0..<24 {
            if !discovery.candidates.isEmpty { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        let ip = "192.168.123.164"
        print("Local G1 Bonjour:", discovery.candidates.contains(ip) ? "found" : "not found")
        let pc2 = RobotClient(host: ip, port: 8099)
        guard await pc2.health(), let s = await pc2.state() else { exit(1) }
        print("PC2 service: \(s.proc), teleop port: \(s.teleopPort), ready: \(s.ready), following: \(s.following), recording: \(s.recording)")
        if discovery.candidates.isEmpty { exit(2) }
    }
}
