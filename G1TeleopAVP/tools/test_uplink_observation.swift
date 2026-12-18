// macOS, Foundation only. No ARKit, network, or device access.
import Foundation

@main
struct UplinkObservationCheck {
    static func main() throws {
        func issue(_ left: Bool, removed: Bool = false, tracked: Bool = true,
                   skeleton: Bool = true, t: Double = 2) -> String {
            UplinkObservation.anchor(left: left, removed: removed, tracked: tracked,
                                     skeleton: skeleton, timestamp: t, previous: 1)
        }
        precondition(issue(true, removed: true, tracked: false) == "左手锚点已移除")
        precondition(issue(false, tracked: false) == "右手追踪丢失")
        precondition(issue(true, skeleton: false) == "左手缺少骨骼数据")
        precondition(issue(false, t: .nan) == "右手时间戳异常")
        precondition(issue(true, t: 0.99) == "左手时间戳异常")
        precondition(issue(false, t: 1.151) == "右手更新间隔超过 150 ms")
        precondition(UplinkObservation.staleHands(left: 0, right: 0.15, now: 0.15) == nil)
        for (left, right, side) in [(0.8, 1.0, "左手"), (1, 1.1, "右手"), (0.8, 0.8, "双手")] {
            precondition(UplinkObservation.staleHands(left: left, right: right, now: 1)?.hasPrefix(side) == true)
        }
        func status(_ changes: [String: Any], expired: Bool = false) throws -> String {
            var hb: [String: Any] = [
                "G1_SUPERVISED": true, "MAC_ONLINE": true, "LOCKED": false, "STOP": false,
                "HOLD_CONFIRMED": false, "CONTROL_PHASE": "vision", "READY": true,
                "START": true, "INITIALIZING": false, "TRACKING_FRESH": true,
                "CONTROL_EPOCH": 1, "CONTROL_SAMPLE": 1
            ]
            hb.merge(changes) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: [
                "proc": "running", "teleop_port": true, "hb": hb, "hb_age": 0.1,
                "ready": true, "following": true, "paused": false, "recording": false
            ])
            let snapshot = try JSONDecoder().decode(RobotSnapshot.self, from: data)
            return UplinkObservation.status(snapshot, expired: expired)
        }
        let locked = try status(["LOCKED": true, "TRACKING_FRESH": false])
        let stale = try status([:], expired: true)
        let offline = try status(["MAC_ONLINE": false])
        let noTracking = try status(["TRACKING_FRESH": false])
        precondition(locked == "G1 已停止，请现场核查机载状态" && stale == "PC2 状态已过期")
        precondition(offline == "PC2 未启用头显独立遥操，请核对机载配置" && noTracking == "PC2 未收到有效追踪数据")
        let emergency = try status(["MAC_ESTOP": true, "MAC_STOP_ONLY": true, "LOCKED": true])
        precondition(emergency == "Mac 已急停")
        let paused = try status(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "TRACKING_FRESH": false])
        let revoked = try status(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "CONTROL_PHASE": "api"])
        let expired = try status(["MAC_ONLINE": false, "VISION_INDEPENDENT": true], expired: true)
        precondition(paused == "PC2 未收到有效追踪数据" && revoked == "API 正在控制，头显跟随不可用")
        precondition(expired == "PC2 状态已过期")
        print("Uplink observations passed")
    }
}
