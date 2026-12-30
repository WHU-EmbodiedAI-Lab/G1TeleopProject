// Compile with RobotLauncher.swift. No application, URLSession task or device.
import Foundation

@main
struct ReturnGateCheck {
    static func heartbeat(_ epoch: Int, _ sample: Int, _ changes: [String: Any] = [:],
                          legacy: Bool = false) throws -> SupervisorHeartbeat {
        var data: [String: Any] = [
            "G1_SUPERVISED": true, "MAC_ONLINE": true, "LOCKED": false, "STOP": false,
            "HOLD_CONFIRMED": false, "CONTROL_PHASE": "vision", "READY": true,
            "START": true, "INITIALIZING": false, "TRACKING_FRESH": true,
            "CONTROL_EPOCH": epoch, "CONTROL_SAMPLE": sample,
        ]
        if !legacy {
            data["RETURNING"] = false
            data["CAN_PAUSE_HOME"] = true
        }
        data.merge(changes) { _, new in new }
        let json = try JSONSerialization.data(withJSONObject: data)
        return try JSONDecoder().decode(SupervisorHeartbeat.self, from: json)
    }

    static func observe(_ gate: inout VisionGate, _ hb: SupervisorHeartbeat,
                        _ now: Double, recording: Bool = false) {
        gate.observe(hb, age: 0.05, running: true, following: hb.START,
                     ready: hb.READY, recording: recording, startedAt: now - 0.01, now: now)
    }

    static func checkIndependentSession(stopOnly: Bool) throws {
        var gate = VisionGate()
        func update(_ epoch: Int, _ sample: Int, _ changes: [String: Any] = [:]) throws {
            var values: [String: Any] = ["MAC_ONLINE": false, "VISION_INDEPENDENT": true]
            if stopOnly { values["MAC_STOP_ONLY"] = true }
            values.merge(changes) { _, v in v }
            observe(&gate, try heartbeat(epoch, sample, values), 1 + Double(sample) / 10)
        }
        try update(10, 1, ["START": false, "TRACKING_FRESH": false])
        precondition(gate.prepare(now: 1.1, generation: 8))
        precondition(!gate.showsFollowToolbar(1.1))
        try update(10, 2, ["START": false])
        precondition(gate.requestOnce(now: 1.2, hands: true, generation: 8) == .start(epoch: 10, sample: 2))
        try update(11, 3, ["INITIALIZING": true])
        precondition(gate.stage == .active && gate.following(1.3))
        precondition(!gate.showsFollowToolbar(1.3)) // initialization
        // Connecting or disconnecting a Mac does not change Vision authority.
        try update(11, 4, ["MAC_ONLINE": true])
        try update(11, 5)
        precondition(gate.permitFrames(now: 1.5, hands: true, generation: 8))
        precondition(gate.showsFollowToolbar(1.5) && !gate.showsFollowToolbar(3.0))
        let active = gate
        let changes: [[String: Any]] = [
            ["CONTROL_PHASE": "hold"], ["CONTROL_PHASE": "api"], ["LOCKED": true],
            ["STOP": true], ["MAC_ESTOP": true], ["MAINTENANCE_LOCK": true], ["VISION_INDEPENDENT": false], ["G1_SUPERVISED": false], ["RESTART_PENDING": true]
        ]
        for change in changes {
            gate = active
            try update(11, 6, change)
            precondition(!gate.armed && !gate.following(1.6))
            precondition(!gate.showsFollowToolbar(1.6))
            precondition(!gate.prepare(now: 1.6, generation: 8))
        }
        gate = active
        try update(12, 6, ["START": false, "LOCKED": true, "MAC_ESTOP": true,
                           "CONTROL_PHASE": "stopped", "HOLD_CONFIRMED": true])
        precondition(!gate.armed && !gate.available(1.6))
        try update(13, 7, ["START": false, "HOLD_CONFIRMED": true])
        precondition(!gate.armed && gate.available(1.7))
        precondition(!gate.permitFrames(now: 1.71, hands: true, generation: 8))
        precondition(gate.requestOnce(now: 1.72, hands: true, generation: 8) == nil)
        gate = active
        try update(12, 6, ["START": false, "HOLD_CONFIRMED": true])
        precondition(!gate.armed && !gate.following(1.6))
        precondition(gate.prepare(now: 1.61, generation: 8))
        gate = active
        precondition(gate.requestReturnOnce(now: 1.52, hands: true, generation: 8) == .pauseHome(epoch: 11, sample: 5))
        precondition(!gate.showsFollowToolbar(1.52))
        try update(12, 6, ["START": false, "RETURNING": true, "CAN_PAUSE_HOME": false])
        precondition(gate.stage == .returning && gate.returning(1.6))
        precondition(!gate.showsFollowToolbar(1.6))
        precondition(gate.permitFrames(now: 1.6, hands: true, generation: 8))
        try update(12, 7, ["START": false, "HOLD_CONFIRMED": true])
        precondition(!gate.armed && !gate.returning(1.7))
    }

    static func checkAPIPriority() throws {
        var gate = VisionGate()
        func update(_ epoch: Int, _ sample: Int, phase: String, following: Bool = false) throws {
            let changes: [String: Any] = ["MAC_ONLINE": false, "MAC_STOP_ONLY": true, "AUTO_API": true,
                                          "VISION_INDEPENDENT": true, "CONTROL_PHASE": phase, "START": following]
            observe(&gate, try heartbeat(epoch, sample, changes), 1 + Double(sample) / 10)
        }
        try update(7, 1, phase: "vision")
        precondition(gate.prepare(now: 1.1, generation: 4))
        try update(8, 2, phase: "api")
        precondition(!gate.armed && !gate.startable(1.2))
        precondition(gate.prepare(now: 1.2, generation: 4))
        try update(8, 3, phase: "api")
        precondition(gate.phase == "api" && gate.startable(1.3) && !gate.following(1.3))
        precondition(gate.permitFrames(now: 1.3, hands: true, generation: 4))
        let prepared = gate
        try update(9, 4, phase: "vision")
        precondition(!gate.armed && gate.requestOnce(now: 1.4, hands: true, generation: 4) == nil)

        gate = prepared
        precondition(gate.requestOnce(now: 1.3, hands: true, generation: 4) == .start(epoch: 8, sample: 3))
        precondition(gate.requestOnce(now: 1.31, hands: true, generation: 4) == nil)
        try update(8, 4, phase: "api")
        precondition(gate.stage == .requesting && !gate.following(1.4))
        let sent = gate
        for (epoch, phase) in [(8, "vision"), (10, "vision"), (9, "api")] {
            gate = sent
            try update(epoch, 5, phase: phase, following: true)
            precondition(!gate.armed)
        }
        gate = sent
        try update(9, 5, phase: "vision", following: true)
        precondition(gate.stage == .active && gate.following(1.5))
    }

    // Drive the same heartbeat path whether the one POST was acknowledged,
    // rejected or lost. No reply can independently cancel a return.
    static func checkReturnOutcomes(_ active: VisionGate, generation: Int) throws {
        var noHome = active
        observe(&noHome, try heartbeat(32, 5, ["HOME_AVAILABLE": false]), 1.4)
        precondition(noHome.supportsReturn && noHome.homeAvailable == false)
        precondition(!noHome.canReturn(1.4))
        precondition(noHome.requestReturnOnce(now: 1.4, hands: true, generation: generation) == nil)

        var waiting = active
        let command = waiting.requestReturnOnce(now: 1.31, hands: true, generation: generation)
        precondition(command == .pauseHome(epoch: 32, sample: 4))
        precondition(waiting.requestReturnOnce(now: 1.32, hands: true, generation: generation) == nil)
        precondition(waiting.unconfirmedReturnEpoch(at: 1.72) == nil)
        // The pre-POST snapshot cannot cause a timeout pause after it expires.
        precondition(waiting.unconfirmedReturnEpoch(at: 2.12) == nil)
        observe(&waiting, try heartbeat(32, 5), 1.86)
        precondition(waiting.unconfirmedReturnEpoch(at: 2.10) == nil)
        precondition(waiting.unconfirmedReturnEpoch(at: 2.12) == 32)
        var stopped = waiting
        stopped.reset()
        precondition(stopped.unconfirmedReturnEpoch(at: 2.12) == nil)

        for outcome in ["rejected", "cancelled", "unsettled", "hand_unconfirmed", "hand_lost", "timeout"] {
            var denied = waiting
            observe(&denied, try heartbeat(33, 6, [
                "RETURN_STATE": outcome, "START": false, "TRACKING_FRESH": false,
                "CAN_PAUSE_HOME": false, "HOME_AVAILABLE": true
            ]), 1.96)
            precondition(!denied.armed && !denied.following(1.97))
            precondition(denied.returnState == outcome && denied.returnOutcome != nil)
            precondition(denied.unconfirmedReturnEpoch(at: 2.12) == nil)
        }

        var accepted = waiting
        for (i, state) in ["settling", "moving"].enumerated() {
            let t = 2.0 + Double(i) * 0.2
            observe(&accepted, try heartbeat(33, 6 + i, [
                "START": false, "RETURNING": true, "RETURN_STATE": state,
                "HOME_AVAILABLE": true, "CAN_PAUSE_HOME": false
            ]), t)
            precondition(accepted.stage == .returning && accepted.returning(t))
            precondition(accepted.returnState == state && accepted.returnOutcome == nil)
            precondition(accepted.unconfirmedReturnEpoch(at: t + 0.14) == nil)
            precondition(accepted.permitFrames(now: t + 0.01, hands: true, generation: generation))
            precondition(!accepted.canSendReturn(t))
        }
        observe(&accepted, try heartbeat(33, 8, [
            "START": false, "HOLD_CONFIRMED": true, "RETURN_STATE": "completed",
            "TRACKING_FRESH": false, "CAN_PAUSE_HOME": false
        ]), 2.4)
        precondition(!accepted.armed && !accepted.returning(2.4))
        precondition(accepted.returnOutcome?.contains("持位已确认") == true)
        precondition(accepted.unconfirmedReturnEpoch(at: 2.4) == nil)
        observe(&accepted, try heartbeat(33, 9, ["START": false, "RETURN_STATE": "idle"]), 2.5)
        precondition(accepted.returnOutcome == nil)
    }

    static func checkHoldReturnAndFrameGap() throws {
        var gate = VisionGate()
        let hold: [String:Any] = ["START": false, "CAN_SET_HOME": false, "HOLD_CONFIRMED": true,
                                  "HOME_AVAILABLE": true, "HOME_CUSTOM": true]
        observe(&gate, try heartbeat(12, 1, hold), 2.1)
        precondition(!gate.canReturn(2.1))
        precondition(gate.prepare(now: 2.1, generation: 4))
        precondition(!gate.canReturn(2.1))
        observe(&gate, try heartbeat(12, 2, hold), 2.2)
        precondition(gate.canReturn(2.2))
        var active = gate
        precondition(gate.requestReturnOnce(now: 2.2, hands: true, generation: 4) == .pauseHome(epoch: 12, sample: 2))
        precondition(gate.canSendReturn(2.2))
        observe(&gate, try heartbeat(12, 3, hold), 2.3)
        precondition(gate.stage == .requestingReturn && gate.canSendReturn(2.3))
        observe(&gate, try heartbeat(13, 4, ["START": false, "RETURNING": true]), 2.4)
        precondition(gate.stage == .returning && gate.returning(2.4))
        observe(&gate, try heartbeat(14, 5, ["START": false, "MAC_ESTOP": true, "LOCKED": true]), 2.5)
        precondition(!gate.armed && !gate.returning(2.5))
        precondition(active.requestOnce(now: 2.2, hands: true, generation: 4) != nil)
        observe(&active, try heartbeat(13, 3), 2.3)
        let gap: [String: Any] = ["TRACKING_FRESH": false, "TRACKING_HOLD": true, "TRACKING_RECOVERY": false]
        observe(&active, try heartbeat(13, 4, gap), 2.4)
        precondition(active.stage == .active && !active.canReturn(2.4))
        precondition(active.showsFollowToolbar(2.4))
        precondition(active.permitFrames(now: 2.4, hands: true, generation: 4))
        var expired = active
        observe(&expired, try heartbeat(14, 5, gap), 2.5)
        precondition(!expired.armed)
        observe(&active, try heartbeat(13, 5), 2.5)
        precondition(active.following(2.5) && active.canReturn(2.5))
    }

    static func checkInterruptedReturn() throws {
        for fromHold in [false, true] {
            var gate = VisionGate()
            func report(_ epoch: Int, _ sample: Int, _ changes: [String: Any]) throws {
                var state: [String: Any] = ["START": false, "VISION_INDEPENDENT": true, "MAC_ONLINE": false,
                    "MAC_STOP_ONLY": true, "TRACKING_HOLD": false, "TRACKING_RECOVERY": false,
                    "CAN_SET_HOME": false, "HOLD_CONFIRMED": true]
                state.merge(changes) { _, v in v }
                observe(&gate, try heartbeat(epoch, sample, state), Double(sample) / 10)
            }
            try report(1, 1, ["TRACKING_FRESH": false])
            precondition(gate.prepare(now: 0.1, generation: 3))
            try report(1, 2, [:])
            if !fromHold {
                precondition(gate.requestOnce(now: 0.2, hands: true, generation: 3) != nil)
                try report(2, 3, ["START": true, "HOLD_CONFIRMED": false])
            }
            let epoch = fromHold ? 1 : 2
            precondition(gate.requestReturnOnce(now: 0.31, hands: true, generation: 3) != nil)
            precondition(gate.canWaitForHands(now: 0.32, generation: 3))
            precondition(!gate.canWaitForHands(now: 0.32, generation: 4))
            try report(epoch + 1, 4, ["RETURNING": true, "RETURN_STATE": "moving", "HOLD_CONFIRMED": false])
            precondition(gate.canWaitForHands(now: 0.41, generation: 3))
            precondition(!gate.canWaitForHands(now: 1.2, generation: 3))
            precondition(gate.permitFrames(now: 0.48, hands: true, generation: 3))
            try report(epoch + 2, 5, ["RETURN_STATE": "interrupted", "HOLD_CONFIRMED": false, "TRACKING_FRESH": false])
            precondition(!gate.armed && !gate.available(0.51) && !gate.returning(0.51))
            precondition(gate.returnOutcome?.contains("持位未确认") == true)
            try report(epoch + 2, 6, ["RETURN_STATE": "interrupted", "TRACKING_FRESH": false])
            precondition(!gate.armed && gate.available(0.61) && gate.returnOutcome?.contains("重新准备") == true)
            precondition(gate.requestOnce(now: 0.61, hands: true, generation: 4) == nil)
            precondition(gate.prepare(now: 0.62, generation: 4))
            precondition(!gate.startable(0.62) && !gate.canReturn(0.62))
            try report(epoch + 2, 7, ["RETURN_STATE": "interrupted"])
            precondition(gate.startable(0.71) && gate.canReturn(0.71))
            if fromHold {
                precondition(gate.requestReturnOnce(now: 0.71, hands: true, generation: 4) ==
                             .pauseHome(epoch: epoch + 2, sample: 7))
            } else {
                precondition(gate.requestOnce(now: 0.71, hands: true, generation: 4) ==
                             .start(epoch: epoch + 2, sample: 7))
            }
        }
    }

    static func checkHeadReturn() throws {
        var gate = VisionGate()
        let initial: [String:Any] = ["START": false, "HOLD_CONFIRMED": true, "CAN_SET_HOME": false,
            "RETURN_HEAD_SUPPORTED": true, "RUNTIME_ID": 74]
        let start = VisionGate.maxID
        observe(&gate, try heartbeat(start, 7, initial), 1)
        precondition(gate.prepare(now: 1, generation: 1))
        observe(&gate, try heartbeat(start, 8, initial), 1.1)
        precondition(!gate.beginReturnUpload(now: 1.1, connection: 4))
        precondition(gate.requestReturnOnce(now: 1.11, hands: true, generation: 1) != nil)
        precondition(!gate.permitsReturnHead(now: 1.11, connection: 4))
        precondition(gate.beginReturnUpload(now: 1.12, connection: 4))
        precondition(gate.returnHead?.epoch == 1 && gate.returnHead?.runtime == 74)
        precondition(gate.permitsReturnHead(now: 1.13, connection: 4))
        precondition(!gate.permitsReturnHead(now: 1.13, connection: 5))
        let moving: [String:Any] = ["START": false, "RETURNING": true, "RETURN_STATE": "moving",
                                   "RETURN_HEAD_SUPPORTED": true, "RUNTIME_ID": 74]
        let ack = try heartbeat(1, 9, moving)
        observe(&gate, ack, 1.3)
        precondition(gate.stage == .returning && gate.permitsReturnHead(now: 1.31, connection: 4))
        precondition(!gate.permitsReturnHead(now: 2.5, connection: 4))
        var passive = VisionGate()
        observe(&passive, ack, 1.3)
        precondition(passive.returning(1.3) && !passive.permitsReturnHead(now: 1.3, connection: 4))
        for change: [String: Any] in [["RETURNING": false], ["LOCKED": true], ["RUNTIME_ID": 75],
                                      ["RETURN_HEAD_SUPPORTED": false], ["TRACKING_FRESH": false]] {
            var changed = gate
            let hb = try heartbeat(1, 10, moving.merging(change) { _, new in new })
            observe(&changed, hb, 1.4)
            precondition(changed.returnHead == nil && !changed.permitsReturnHead(now: 1.4, connection: 4))
        }
        gate.reset()
        precondition(gate.returnHead == nil && !gate.permitsReturnHead(now: 1.4, connection: 4))
        var legacy = initial
        legacy.removeValue(forKey: "RETURN_HEAD_SUPPORTED")
        observe(&gate, try heartbeat(2, 10, legacy), 1.5)
        precondition(gate.prepare(now: 1.5, generation: 2))
        observe(&gate, try heartbeat(2, 11, legacy), 1.6)
        precondition(gate.requestReturnOnce(now: 1.61, hands: true, generation: 2) != nil)
        precondition(gate.beginReturnUpload(now: 1.62, connection: 4) && gate.returnHead == nil)
    }

    static func checkPresetReturns() throws {
        let client = RobotClient(host: "192.0.2.1", port: 8099)
        let common: [String: Any] = [
            "CAN_PAUSE_HOME": false, "HOME_AVAILABLE": false, "CAN_SET_HOME": false,
            "CAN_PAUSE_SIDES": true, "CAN_PAUSE_MODEL": true,
            "RETURN_HEAD_SUPPORTED": true, "RUNTIME_ID": 74,
        ]
        for held in [false, true] {
            var base = VisionGate()
            let initial = common.merging(["START": false, "HOLD_CONFIRMED": true]) { _, v in v }
            observe(&base, try heartbeat(11, 1, initial), 1)
            precondition(base.prepare(now: 1.01, generation: 7))
            observe(&base, try heartbeat(11, 2, initial), 1.1)
            if !held {
                precondition(base.requestOnce(now: 1.11, hands: true, generation: 7) != nil)
                observe(&base, try heartbeat(12, 3, common), 1.2)
            }
            let epoch = held ? 11 : 12
            let sample = held ? 2 : 3
            precondition(!base.canReturn(1.21) && base.supportsPresets)
            precondition(base.returnIdentity(endpoint: 4) == RuntimeIdentity(endpointRevision: 4, runtimeID: 74, epoch: epoch))
            for pose in [ReturnPose.model, .sides] {
                var gate = base
                let command = gate.requestReturnOnce(now: 1.21, hands: true, generation: 7, pose: pose)!
                let req = try client.makeRequest(command.path, method: command.method, timeout: 0.4)
                let token = pose == .model ? "CMD_PAUSE_MODEL" : "CMD_PAUSE_SIDES"
                precondition(req.httpMethod == "POST" && req.httpBody == nil)
                precondition(req.url?.query == "c=\(token).\(epoch).\(sample)")
                precondition(gate.requestReturnOnce(now: 1.22, hands: true, generation: 7, pose: pose) == nil)
                precondition(gate.beginReturnUpload(now: 1.22, connection: 8))
                precondition(gate.needsHandStream && gate.permitsReturnHead(now: 1.23, connection: 8))
                // A pre-acceptance poll must not starve the live hand stream.
                observe(&gate, try heartbeat(epoch, 4, held ? initial : common), 1.26)
                precondition(gate.needsHandStream && gate.requestedPose == pose)
                var refused = gate
                precondition(refused.declineReturn(now: 1.27, hands: true, generation: 7))
                precondition(refused.stage == base.stage && refused.returnHead == nil)
                precondition(refused.needsHandStream && !refused.returnRequested)
                var stale = gate
                precondition(!stale.declineReturn(now: 1.27, hands: true, generation: 9))
                stale.reset()
                precondition(!stale.declineReturn(now: 1.29, hands: true, generation: 7))
                if held {
                    gate.acknowledgeReturn()
                    precondition(!gate.needsHandStream && gate.permitsReturnHead(now: 1.27, connection: 8))
                }
                let moving = common.merging(["START": false, "RETURNING": true]) { _, v in v }
                observe(&gate, try heartbeat(epoch + 1, 5, moving), 1.3)
                precondition(gate.stage == .returning && !gate.needsHandStream)
                precondition(gate.permitsReturnHead(now: 1.31, connection: 8))
                precondition(!gate.declineReturn(now: 1.31, hands: true, generation: 7))
                precondition(!gate.permitsReturnHead(now: 1.32, connection: 9))
            }
            for change in [["CAN_PAUSE_MODEL": false], ["RECORD_RUNNING": true], ["HOME_SAVING": true]] {
                var denied = base
                let fields = (held ? initial : common).merging(change) { _, v in v }
                observe(&denied, try heartbeat(epoch, 4, fields), 1.3)
                precondition(!denied.canReturn(1.31, pose: .model))
                precondition(denied.canReturn(1.31, pose: .sides) == (change["CAN_PAUSE_MODEL"] == false))
            }
        }
    }

    static func main() throws {
        try checkPresetReturns()
        try checkHeadReturn()
        try checkInterruptedReturn()
        try checkHoldReturnAndFrameGap()
        try checkIndependentSession(stopOnly: false)
        try checkIndependentSession(stopOnly: true)
        try checkAPIPriority()
        var gate = VisionGate()
        let generation = 7
        let client = RobotClient(host: "192.0.2.1", port: 8099)
        let standby = try heartbeat(31, 1, ["START": false, "TRACKING_FRESH": false])
        observe(&gate, standby, 1)
        precondition(gate.prepare(now: 1, generation: generation))
        observe(&gate, try heartbeat(31, 2, ["START": false]), 1.1)
        precondition(gate.requestOnce(now: 1.1, hands: true, generation: generation) == .start(epoch: 31, sample: 2))
        precondition(!gate.canReturn(1.1))
        observe(&gate, try heartbeat(32, 3, ["INITIALIZING": true]), 1.2)
        precondition(gate.stage == .active && !gate.canReturn(1.2))
        let active = try heartbeat(32, 4)
        observe(&gate, active, 1.3)
        precondition(gate.canReturn(1.3) && !gate.canReturn(1.8))
        let following = gate
        precondition(!gate.supportsPresets && !gate.canReturn(1.3, pose: .model) && !gate.canReturn(1.3, pose: .sides))
        try checkReturnOutcomes(following, generation: generation)
        for hb in [
            try heartbeat(32, 5, legacy: true),
            try heartbeat(32, 5, ["CAN_PAUSE_HOME": false]),
            try heartbeat(32, 5, ["TRACKING_FRESH": false]),
            try heartbeat(32, 5, ["CONTROL_PHASE": "api", "CAN_TAKEOVER_API": true]),
            try heartbeat(33, 5),
        ] {
            var denied = following
            observe(&denied, hb, 1.4)
            precondition(denied.requestReturnOnce(now: 1.4, hands: true, generation: generation) == nil)
        }
        var recording = following
        observe(&recording, active, 1.4, recording: true)
        precondition(recording.showsFollowToolbar(1.4))
        precondition(recording.requestReturnOnce(now: 1.4, hands: true, generation: generation) == nil)
        var removed = following
        precondition(removed.requestReturnOnce(now: 1.4, hands: true, generation: generation + 1) == nil)
        precondition(!removed.armed)

        let command = gate.requestReturnOnce(now: 1.31, hands: true, generation: generation)!
        precondition(command == .pauseHome(epoch: 32, sample: 4))
        let request = try client.makeRequest(command.path, method: command.method, timeout: 0.4)
        precondition(request.httpMethod == "POST" && request.httpBody == nil)
        precondition(request.url?.query == "c=CMD_PAUSE_HOME.32.4")
        precondition(request.value(forHTTPHeaderField: "X-G1-Vision-Power") == nil)
        precondition(FollowCommand.pause.method == "GET" && FollowCommand.pause.path == "/cmd?c=CMD_PAUSE")
        precondition(gate.requestReturnOnce(now: 1.32, hands: true, generation: generation) == nil)
        precondition(gate.canSendReturn(1.32))
        // A poll started before the single POST may still report following.
        observe(&gate, active, 1.35)
        precondition(gate.stage == .requestingReturn && gate.permitFrames(now: 1.36, hands: true, generation: generation))
        var timedOut = gate
        observe(&timedOut, active, 1.85)
        precondition(!timedOut.permitFrames(now: 2.12, hands: true, generation: generation))
        let returning = try heartbeat(33, 6, ["RETURNING": true, "START": false, "CAN_PAUSE_HOME": false])
        observe(&gate, returning, 1.55)
        precondition(gate.stage == .returning && gate.returning(1.55) && !gate.following(1.55))
        precondition(!gate.canSendReturn(1.55) && !gate.canReturn(1.55))
        precondition(gate.permitFrames(now: 1.56, hands: true, generation: generation))
        precondition(gate.requestOnce(now: 1.57, hands: true, generation: generation) == nil)
        var reconnect = VisionGate()
        observe(&reconnect, returning, 1.55)
        precondition(reconnect.returning(1.55) && !reconnect.armed)
        precondition(!reconnect.prepare(now: 1.56, generation: generation))
        for (hands, id, t) in [(false, generation, 1.6), (true, generation + 1, 1.6), (true, generation, 2.3)] {
            var lost = gate
            precondition(!lost.permitFrames(now: t, hands: hands, generation: id))
            observe(&lost, returning, t + 0.1)
            precondition(!lost.permitFrames(now: t + 0.1, hands: true, generation: generation))
        }
        for change in [["LOCKED": true], ["MAC_ONLINE": false], ["TRACKING_FRESH": false], ["START": true]] {
            var lost = gate
            var state: [String: Any] = ["RETURNING": true, "START": false]
            state.merge(change) { _, new in new }
            observe(&lost, try heartbeat(33, 7, state), 1.65)
            precondition(!lost.armed)
        }
        // Even another fresh return from a different epoch cannot inherit our stream.
        var replaced = gate
        observe(&replaced, try heartbeat(34, 7, ["RETURNING": true, "START": false]), 1.7)
        precondition(!replaced.armed)
        observe(&gate, try heartbeat(33, 8, ["START": false, "HOLD_CONFIRMED": true]), 1.8)
        precondition(!gate.returning(1.8) && !gate.armed && !gate.startable(1.8))
        precondition(!gate.permitFrames(now: 1.81, hands: true, generation: generation))
        precondition(gate.prepare(now: 1.82, generation: generation))
        print("Return gate passed")
    }
}
