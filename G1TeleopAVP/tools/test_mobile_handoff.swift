// Input comes from runtime_test --handoff-json, never a hardware endpoint.
import Foundation

@main
struct MobileHandoff {
    static func main() throws {
        let snapshots = try JSONDecoder().decode([RobotSnapshot].self, from: FileHandle.standardInput.readDataToEndOfFile())
        precondition(snapshots.count == 6)
        var gate = VisionGate()
        let time = 10.0
        func observe(_ index: Int) -> VisionMotion? {
            let s = snapshots[index]
            gate.observe(s.hb, age: s.hbAge, running: s.proc == "running" && s.teleopPort,
                         following: s.following, ready: s.ready, recording: s.recording,
                         startedAt: time, now: time)
            let panel = RobotPanelStatus(s, startedAt: time, now: time)
            return VisionMotion(s, panel: panel, revision: 1, now: time)
        }
        precondition(snapshots[0].hb?.VISION_START_CODE == "arms_only_takeover")
        precondition(observe(0)?.canTakeOver == true && !gate.armed)
        precondition(observe(1)?.armsOnly == true && gate.prepare(now: time, generation: 1))
        precondition(observe(2)?.ownsMode == true && gate.startable(time))
        precondition(gate.requestOnce(now: time, hands: true, generation: 1) == nil)
        let request = gate.requestOnce(now: time, hands: true, generation: 1, confirmArmsOnly: true)
        let live = snapshots[2].hb!
        precondition(request == .startArms(epoch: live.CONTROL_EPOCH, sample: live.CONTROL_SAMPLE))
        let active = observe(3)
        precondition(active?.targetFresh == true && active?.confirmation(.headOn, now: time) == nil)
        precondition(gate.showsFollowToolbar(time))
        precondition(observe(4)?.canTakeOver == true && !gate.armed)
        precondition(observe(5)?.ownsMode == true && !gate.following(time) && !gate.armed)
        print("PC2 → Swift: mobile handoff, explicit arms-only start, pause, Mac takeover and stale intent rejection passed.")
    }
}
