// Input comes from runtime_test --handoff-json, never a hardware endpoint.
import Foundation

@main
struct MobileHandoff {
    static func main() throws {
        let snapshots = try JSONDecoder().decode([RobotSnapshot].self, from: FileHandle.standardInput.readDataToEndOfFile())
        precondition(snapshots.count == 11)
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
        // Directly replay PC2's HTTP states. Entry confirms the new lease
        // before the new writer is ready. Exit must retire that lease.
        var lease = VisionModeLease()
        for (origin, action, target) in [(5, VisionMotion.Action.full, 7), (7, .sport, 9), (9, .off, 10)] {
            let state = observe(origin)!
            let selection = state.confirmation(action, now: time)!
            let hb = snapshots[origin].hb!
            precondition(state.path(selection, now: time) == "/cmd?c=\(action.rawValue).\(hb.CONTROL_EPOCH).\(hb.CONTROL_SAMPLE)")
            var attempt = VisionModeAttempt(selection, now: time)!
            lease.request(selection, now: time)
            for index in (origin + 1)...target {
                let current = observe(index)!
                let snapshot = snapshots[index]
                let panel = RobotPanelStatus(snapshot, startedAt: time, now: time)
                lease.observe(current, now: time, pollStarted: time)
                precondition(lease.permitsHeadOnly(current, now: time) == (action != .off))
                let outcome = attempt.observe(snapshot, panel: panel, state: current,
                                              revision: 1, pollStarted: time, now: time)
                if index == target {
                    precondition(outcome == .completed && current.ready && current.mode == action.target)
                } else {
                    guard case .entering = outcome else { preconditionFailure("Premature grant: \(outcome)") }
                    precondition(!current.ready && current.pending == action.target)
                }
                precondition(!gate.armed && !gate.following(time))
            }
        }
        print("PC2 → Swift: four modes, pending and ready states, arms-only start, pause, bidirectional takeover, exit and stale intent rejection passed.")
    }
}
