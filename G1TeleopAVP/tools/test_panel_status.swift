// Compile with RobotLauncher.swift. Only in-memory snapshots, no network or hardware.
import Foundation

@main
struct PanelStatusCheck {
    static func snapshot(_ changes: [String: Any], state: [String: Any] = [:]) throws -> RobotSnapshot {
        // Start with an older heartbeat that omits both display-only fields.
        var hb: [String: Any] = [
            "G1_SUPERVISED": true, "MAC_ONLINE": true, "LOCKED": false, "STOP": false,
            "HOLD_CONFIRMED": false, "CONTROL_PHASE": "vision", "READY": true,
            "START": false, "INITIALIZING": false, "TRACKING_FRESH": false,
            "CONTROL_EPOCH": 11, "CONTROL_SAMPLE": 3
        ]
        hb.merge(changes) { _, value in value }
        var reply: [String: Any] = [
            "proc": "running", "teleop_port": true, "hb": hb, "hb_age": 0.1,
            "ready": true, "following": false, "paused": false, "recording": false
        ]
        reply.merge(state) { _, value in value }
        let data = try JSONSerialization.data(withJSONObject: reply)
        return try JSONDecoder().decode(RobotSnapshot.self, from: data)
    }

    static func observe(_ gate: inout VisionGate, _ s: RobotSnapshot) {
        gate.observe(s.hb, age: s.hbAge, running: s.proc == "running" && s.teleopPort,
                     following: s.following, ready: s.ready, recording: s.recording,
                     startedAt: 1, now: 1.05)
    }

    static func checkRestart() throws {
        let idle: [String: Any] = [
            "CAN_RESTART": true, "RESTART_PENDING": false, "RUNTIME_ID": 8,
            "RECORD_RUNNING": false, "RETURNING": false, "RUNTIME_READY": false
        ]
        func ticket(_ changes: [String: Any] = [:], state: [String: Any] = [:],
                    revision: Int = 2) throws -> RuntimeRestart? {
            let s = try snapshot(idle.merging(changes) { _, value in value }, state: state)
            let panel = RobotPanelStatus(s, startedAt: 1, now: 1.05)
            return RuntimeRestart(s, panel: panel, revision: revision, now: 1.05)
        }
        let denials: [[String: Any]] = [
            ["CAN_RESTART": false], ["CAN_RESTART": NSNull()], ["RESTART_PENDING": true],
            ["RESTART_PENDING": NSNull()], ["RUNTIME_ID": 0], ["RUNTIME_ID": VisionGate.maxID + 1],
            ["MAC_ONLINE": false], ["CONTROL_PHASE": "api"], ["CONTROL_PHASE": "hold"],
            ["LOCKED": true], ["STOP": true], ["MAINTENANCE_LOCK": true], ["HOLD_CONFIRMED": true],
            ["RETURNING": true], ["TRACKING_FRESH": true], ["TRACKING_HOLD": true],
            ["TRACKING_RECOVERY": true], ["INITIALIZING": true], ["RUNTIME_READY": true],
            ["RECORD_RUNNING": true], ["START": true], ["CONTROL_SAMPLE": 0], ["CONTROL_EPOCH": 0]
        ]
        for change in denials {
            let result = try ticket(change)
            precondition(result == nil, "Unexpected restart permission for \(change)")
        }
        let conflicts: [[String: Any]] = [
            ["hb_age": 0.7], ["teleop_port": false], ["recording": true], ["following": true]
        ]
        for state in conflicts {
            let result = try ticket(state: state)
            precondition(result == nil)
        }

        let standalone = try ticket(["MAC_ONLINE": false, "VISION_INDEPENDENT": true])
        precondition(standalone != nil)
        for phase in ["hold", "api", "stopped"] {
            let denied = try ticket(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "CONTROL_PHASE": phase])
            precondition(denied == nil)
        }
        for (key, value) in ["LOCKED": true, "STOP": true, "CAN_RESTART": false, "G1_SUPERVISED": false] {
            let denied = try ticket(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, key: value])
            precondition(denied == nil)
        }

        let consent = try ticket()!.identity
        let latest = try ticket(["CONTROL_SAMPLE": 9])!
        let path = latest.path(confirmed: consent, now: 1.1)!
        precondition(path == "/cmd?c=CMD_RESTART.11.9")
        let req = try RobotClient(host: "192.0.2.1", port: 8099).makeRequest(path, method: "POST", timeout: 2)
        precondition(req.httpMethod == "POST" && req.httpBody == nil)
        precondition(req.url?.query == "c=CMD_RESTART.11.9")
        precondition(latest.path(confirmed: consent, now: 1.7) == nil)
        for changed in [try ticket(["RUNTIME_ID": 9]), try ticket(["CONTROL_EPOCH": 12]),
                        try ticket(revision: 3)] {
            precondition(changed?.path(confirmed: consent, now: 1.1) == nil)
        }

        let attempt = RuntimeRestart.Attempt(identity: consent, startedAt: 2)
        let restarted: [String: Any] = [
            "RUNTIME_ID": 9, "LOCKED": true, "MAINTENANCE_LOCK": true, "CONTROL_PHASE": "stopped",
            "MAC_ONLINE": false, "READY": false, "RESTART_PENDING": false, "RETURNING": false
        ]
        func completed(_ changes: [String: Any], at t: Double = 4, revision: Int = 2) throws -> Bool {
            let s = try snapshot(restarted.merging(changes) { _, value in value })
            let panel = RobotPanelStatus(s, startedAt: t, now: t + 0.1)
            return attempt.completed(s, panel: panel, revision: revision, pollStarted: t, now: t + 0.1)
        }
        let accepted = try completed([:])
        precondition(accepted && !attempt.expired(at: 61.9) && attempt.expired(at: 62))
        let incomplete: [[String: Any]] = [
            ["RUNTIME_ID": 8], ["RUNTIME_ID": 0], ["RUNTIME_ID": NSNull()],
            ["MAINTENANCE_LOCK": false], ["LOCKED": false], ["RESTART_PENDING": true],
            ["CONTROL_PHASE": "vision"], ["INITIALIZING": true], ["START": true]
        ]
        for change in incomplete {
            let result = try completed(change)
            precondition(!result)
        }
        let oldPoll = try completed([:], at: 1.95)
        let late = try completed([:], at: 62)
        let other = try completed([:], revision: 3)
        precondition(!oldPoll && !late && !other)
    }

    static func checkServiceRestart() throws {
        let offered: [String: Any] = [
            "SERVICE_RESTART_MS": 5_000_000_000, "RUNTIME_ID": 8, "RESTART_PENDING": false,
            "CAN_RESTART": false, "RECORD_RUNNING": false, "RETURNING": false, "RUNTIME_READY": false
        ]
        func ticket(_ changes: [String: Any] = [:], state: [String: Any] = [:],
                    revision: Int = 2, elapsed: Double = 0.05) throws -> RuntimeRestart? {
            let s = try snapshot(offered.merging(changes) { _, v in v }, state: state)
            let panel = RobotPanelStatus(s, startedAt: 1, now: 1 + elapsed)
            return RuntimeRestart(s, panel: panel, revision: revision, now: 1 + elapsed)
        }

        let confirmed = try ticket()!.identity
        for phase in ["vision", "hold", "manual", "api", "stopped"] {
            let active = try ticket([
                "CONTROL_PHASE": phase, "CONTROL_SAMPLE": NSNull(), "READY": false, "MAC_ONLINE": false,
                "START": true, "INITIALIZING": true, "TRACKING_FRESH": true, "MOVING": true,
                "MODE_SWITCHING": true, "RECORD_RUNNING": true, "RUNTIME_READY": true, "RETURNING": true
            ], state: ["recording": true, "following": true, "ready": false, "hb_age": 999,
                       "teleop_port": false, "proc": "starting"])
            precondition(active?.identity == confirmed)
        }
        for lock in ["MAC_ESTOP", "MAINTENANCE_LOCK", "FATAL"] {
            let stopped = try ticket([lock: true, "LOCKED": true, "CONTROL_PHASE": "stopped"])
            precondition(stopped?.identity == confirmed)
        }

        let missingSample = try snapshot([:], state: ["hb": offered.merging([
            "G1_SUPERVISED": true, "CONTROL_EPOCH": 11
        ]) { _, v in v }])
        let stale = RobotPanelStatus(missingSample, startedAt: 1, now: 1.05)
        var gate = VisionGate()
        observe(&gate, missingSample)
        precondition(!gate.available(1.06) && !stale.expires.isFinite)
        precondition(RuntimeRestart(missingSample, panel: stale, revision: 2, now: 1.06)?.identity == confirmed)
        precondition(StandbyResume(missingSample, panel: stale, revision: 2, now: 1.06) == nil)

        let latest = try ticket(["SERVICE_RESTART_MS": 5_000_000_123, "CONTROL_SAMPLE": 0])!
        let path = latest.path(confirmed: confirmed, now: 1.1)!
        precondition(path == "/cmd?c=CMD_SERVICE_RESTART.8.11.5000000123")
        let req = try RobotClient(host: "192.0.2.1", port: 8099).makeRequest(path, method: "POST", timeout: 2)
        precondition(req.httpMethod == "POST" && req.httpBody == nil)
        precondition(latest.path(confirmed: confirmed, now: 1.7) == nil)
        for changed in [try ticket(["RUNTIME_ID": 9]), try ticket(["CONTROL_EPOCH": 12]),
                        try ticket(revision: 3)] {
            precondition(changed?.path(confirmed: confirmed, now: 1.1) == nil)
        }
        let legacy = try snapshot(["RUNTIME_ID": 8, "CAN_RESTART": true, "RESTART_PENDING": false,
                                   "RECORD_RUNNING": false, "RETURNING": false])
        let panel = RobotPanelStatus(legacy, startedAt: 1, now: 1.05)
        let old = RuntimeRestart(legacy, panel: panel, revision: 2, now: 1.05)!
        precondition(old.path(confirmed: confirmed, now: 1.1) == nil)
        precondition(latest.path(confirmed: old.identity, now: 1.1) == nil)
        for invalid: [String: Any] in [
            ["SERVICE_RESTART_MS": NSNull()], ["SERVICE_RESTART_MS": "10"], ["SERVICE_RESTART_MS": 0],
            ["SERVICE_RESTART_MS": VisionGate.maxID + 1],
            ["SERVICE_RESTART_MS": -1], ["SERVICE_RESTART_MS": 12.5], ["RESTART_PENDING": true],
            ["RUNTIME_ID": 0], ["RUNTIME_ID": VisionGate.maxID + 1], ["CONTROL_EPOCH": 0],
            ["CONTROL_EPOCH": VisionGate.maxID + 1], ["G1_SUPERVISED": false]
        ] {
            let result = try ticket(invalid.merging(["CAN_RESTART": true]) { _, v in v })
            precondition(result == nil, "Malformed ticket must not fall back to legacy restart")
        }
        let expired = try ticket(elapsed: 0.7)
        let future = try ticket(elapsed: -0.1)
        precondition(expired == nil && future == nil)

        let locked = offered.merging([
            "RUNTIME_ID": 9, "LOCKED": true, "CONTROL_PHASE": "stopped", "CONTROL_SAMPLE": NSNull(),
            "MAC_ESTOP": true, "READY": false
        ]) { _, v in v }
        let attempt = RuntimeRestart.Attempt(identity: confirmed, startedAt: 2)
        func completed(_ changes: [String: Any] = [:], revision: Int = 2,
                       poll: Double = 3, elapsed: Double = 0.1) throws -> Bool {
            let s = try snapshot(locked.merging(changes) { _, v in v }, state: ["hb_age": 999, "ready": false])
            let panel = RobotPanelStatus(s, startedAt: poll, now: poll + elapsed)
            return attempt.completed(s, panel: panel, revision: revision, pollStarted: poll, now: poll + elapsed)
        }
        let stopped = try completed()
        let maintenance = try completed(["MAC_ESTOP": false, "MAINTENANCE_LOCK": true])
        let fault = try completed(["MAC_ESTOP": false, "FATAL": true])
        precondition(stopped && maintenance && fault)
        for change: [String: Any] in [
            ["RUNTIME_ID": 8], ["LOCKED": false], ["MAC_ESTOP": false], ["CONTROL_PHASE": "vision"],
            ["RESTART_PENDING": true], ["START": true], ["INITIALIZING": true], ["STOP": true],
            ["RECORD_RUNNING": true], ["RUNTIME_READY": true], ["RETURNING": true], ["MOVING": true],
            ["HEAD_FOLLOW": true], ["MODE_SWITCHING": true], ["RUNTIME_READY": NSNull()]
        ] {
            let result = try completed(change)
            precondition(!result)
        }
        let invalid = try [completed(revision: 3), completed(poll: 1.95), completed(poll: 62),
                           completed(elapsed: 0.7)]
        precondition(!invalid.contains(true))
    }

    static func checkStandbyResume() throws {
        let stop: [String: Any] = [
            "CONTROL_PHASE": "stopped", "MAC_STOP_ONLY": true, "MAC_ONLINE": false, "MAC_ESTOP": true,
            "VISION_INDEPENDENT": true, "LOCKED": true, "CAN_RESUME": true, "MAINTENANCE_LOCK": false,
            "RESTART_PENDING": false, "RECORD_RUNNING": false, "RETURNING": false, "RUNTIME_ID": 8
        ]
        func ticket(_ changes: [String: Any] = [:], state: [String: Any] = [:],
                    revision: Int = 2) throws -> StandbyResume? {
            let s = try snapshot(stop.merging(changes) { _, value in value }, state: state)
            let panel = RobotPanelStatus(s, startedAt: 1, now: 1.05)
            return StandbyResume(s, panel: panel, revision: revision, now: 1.05)
        }
        let denials: [[String: Any]] = [
            ["MAC_STOP_ONLY": false], ["MAC_ESTOP": false], ["VISION_INDEPENDENT": false],
            ["LOCKED": false], ["CONTROL_PHASE": "api"], ["CONTROL_PHASE": "vision"],
            ["CAN_RESUME": false], ["CAN_RESUME": NSNull()], ["MAINTENANCE_LOCK": true],
            ["READY": false], ["FATAL": true],
            ["STOP": true], ["RESTART_PENDING": true], ["RECORD_RUNNING": true],
            ["START": true], ["RETURNING": true], ["INITIALIZING": true], ["RUNTIME_ID": 0],
            ["CONTROL_SAMPLE": 0], ["CONTROL_EPOCH": 0], ["G1_SUPERVISED": false]
        ]
        for change in denials {
            let result = try ticket(change)
            precondition(result == nil, "Unexpected resume for \(change)")
        }
        for state: [String: Any] in [["ready": false], ["hb_age": 0.7], ["teleop_port": false], ["recording": true], ["following": true]] {
            let result = try ticket(state: state)
            precondition(result == nil)
        }

        let pressed = try ticket()!.identity
        for source in ["vision", "mac"] {
            let cold = try snapshot(stop.merging(["ESTOP_SOURCE": source, "RUNTIME_READY": false]) { _, v in v })
            let coldPanel = RobotPanelStatus(cold, startedAt: 1, now: 1.05)
            precondition(coldPanel.reason(at: 1.05)?.contains("双臂未启动") == true)
            precondition(StandbyResume(cold, panel: coldPanel, revision: 2, now: 1.05) != nil)
        }
        let recent = try ticket(["CONTROL_SAMPLE": 4])!
        let path = recent.path(pressed: pressed, now: 1.1)!
        precondition(path == "/cmd?c=CMD_RESUME.11.4")
        let req = try RobotClient(host: "192.0.2.1", port: 8099).makeRequest(path, method: "POST", timeout: 2)
        precondition(req.httpMethod == "POST" && req.httpBody == nil)
        precondition(recent.path(pressed: pressed, now: 1.5) == nil)
        for changed in [try ticket(["RUNTIME_ID": 9]), try ticket(["CONTROL_EPOCH": 12]), try ticket(revision: 3)] {
            precondition(changed?.path(pressed: pressed, now: 1.1) == nil)
        }

        let next = stop.merging(["CONTROL_PHASE": "vision", "MAC_ESTOP": false, "CONTROL_EPOCH": 12,
                                 "CAN_RESUME": false, "LOCKED": false]) { _, new in new }
        func verify(_ changes: [String: Any] = [:], revision: Int = 2, now: Double = 2.1) throws -> Bool {
            let s = try snapshot(next.merging(changes) { _, new in new })
            let panel = RobotPanelStatus(s, startedAt: 2, now: 2.05)
            return recent.completed(s, panel: panel, revision: revision, now: now)
        }
        let success = try verify()
        let expired = try verify(now: 2.7)
        let wrongDevice = try verify(revision: 3)
        precondition(success && !expired && !wrongDevice)
        // An accepted resume neither arms the stream nor reuses the old hand sample.
        // With a confirmed hold, one new prepared pair lets the operator choose either path.
        var gate = VisionGate()
        func apply(_ values: [String: Any], _ time: Double) throws {
            let snapshot = try snapshot(values)
            gate.observe(snapshot.hb, age: snapshot.hbAge, running: true, following: snapshot.following,
                         ready: snapshot.ready, recording: false, startedAt: time - 0.01, now: time)
        }
        try apply(stop.merging(["ESTOP_SOURCE": "vision"]) { _, v in v }, 2)
        precondition(!gate.armed && !gate.prepare(now: 2, generation: 6))
        var held = next.merging(["HOLD_CONFIRMED": true, "RUNTIME_READY": true, "HOME_AVAILABLE": true,
                                 "CAN_SET_HOME": false, "CAN_PAUSE_HOME": false]) { _, v in v }
        try apply(held, 2.1)
        precondition(!gate.armed && !gate.startable(2.1) && !gate.canReturn(2.1))
        precondition(gate.prepare(now: 2.11, generation: 6) && !gate.canReturn(2.11))
        held["CONTROL_SAMPLE"] = 6
        held["TRACKING_FRESH"] = true
        held["CAN_PAUSE_HOME"] = true
        try apply(held, 2.2)
        var directHome = gate
        precondition(gate.requestOnce(now: 2.2, hands: true, generation: 6) == .start(epoch: 12, sample: 6))
        precondition(directHome.requestReturnOnce(now: 2.2, hands: true, generation: 6) == .pauseHome(epoch: 12, sample: 6))
        precondition(directHome.canSendReturn(2.21))
        for change: [String: Any] in [["RUNTIME_ID": 9], ["CONTROL_EPOCH": 11], ["CONTROL_EPOCH": 13],
                                       ["MAC_ESTOP": true], ["CONTROL_PHASE": "api"], ["LOCKED": true],
                                       ["RETURNING": true], ["RECORD_RUNNING": true], ["START": true]] {
            let result = try verify(change)
            precondition(!result)
        }
    }

    static func checkBriefOcclusion() throws {
        precondition(VisionGate.continuousAnchor(removed: false, stamp: 1.14, previous: 1))
        precondition(!VisionGate.continuousAnchor(removed: false, stamp: 1.16, previous: 1))
        precondition(!VisionGate.continuousAnchor(removed: true, stamp: 1.01, previous: 1))
        precondition(!VisionGate.continuousAnchor(removed: false, stamp: 0.99, previous: 1))
        precondition(!VisionGate.continuousAnchor(removed: false, stamp: .nan, previous: 1))
        for upgraded in [true, false] {
            var gate = VisionGate()
            observe(&gate, try snapshot([:]))
            precondition(gate.prepare(now: 1.05, generation: 2))
            observe(&gate, try snapshot(["CONTROL_SAMPLE": 4, "TRACKING_FRESH": true]))
            precondition(!gate.canWaitForHands(now: 1.05, generation: 2))
            precondition(gate.requestOnce(now: 1.05, hands: true, generation: 2) != nil)
            var hb: [String:Any] = ["START": true, "CONTROL_EPOCH": 12, "TRACKING_FRESH": true]
            if upgraded { hb["TRACKING_HOLD"] = true; hb["TRACKING_RECOVERY"] = false }
            observe(&gate, try snapshot(hb, state: ["following": true]))
            precondition(gate.stage == .active)
            precondition(gate.canWaitForHands(now: 1.09, generation: 2) == upgraded)
            precondition(!gate.canWaitForHands(now: 1.09, generation: 3))
            precondition(!gate.canWaitForHands(now: 1.71, generation: 2))
            precondition(gate.permitFrames(now: 1.15, hands: true, generation: 2))
            hb["INITIALIZING"] = true
            observe(&gate, try snapshot(hb, state: ["following": true]))
            precondition(!gate.canWaitForHands(now: 1.16, generation: 2))
        }
    }

    static func checkOperatorControls() throws {
        let active: [String: Any] = [
            "CAN_SET_HOME": true, "HOME_REVISION": 8, "HOME_CUSTOM": true, "HOME_AVAILABLE": true,
            "HOME_SAVING": false, "HOME_SAVE_ERROR": false, "START": true, "TRACKING_FRESH": true,
            "RUNTIME_ID": 7, "RECORD_RUNNING": false, "RETURNING": false, "CAN_ESTOP": true
        ]
        func frame(_ updates: [String: Any] = [:]) throws -> RobotSnapshot {
            try snapshot(active.merging(updates) { _, v in v }, state: ["following": true])
        }
        func ticket(_ updates: [String: Any] = [:]) throws -> HomeCapture? {
            let snap = try frame(updates)
            return HomeCapture(snap, panel: RobotPanelStatus(snap, startedAt: 1, now: 1.1), revision: 5, now: 1.1)
        }
        let item = try ticket()!
        precondition(item.path(pressed: item.identity, now: 1.1) == "/cmd?c=CMD_SET_HOME.11.3")
        precondition(item.path(pressed: item.identity, now: 1.65) == nil)
        let stale = RuntimeIdentity(endpointRevision: 4, runtimeID: 7, epoch: 11)
        precondition(item.path(pressed: stale, now: 1.1) == nil)
        let blocked: [[String: Any]] = [
            ["HOME_SAVING": true], ["CAN_SET_HOME": false], ["LOCKED": true],
            ["RETURNING": true], ["RECORD_RUNNING": true], ["CONTROL_PHASE": "api"],
            ["RUNTIME_ID": 0], ["HOME_REVISION": -1], ["TRACKING_FRESH": false],
            ["INITIALIZING": true], ["CAN_SET_HOME": NSNull()]
        ]
        for update in blocked {
            let denied = try ticket(update)
            precondition(denied == nil)
        }
        let reply = try JSONDecoder().decode(RobotReply.self, from: Data(#"{"ok":true,"home_revision":9}"#.utf8))
        precondition(reply.homeRevision == 9)
        let cases: [([String: Any], HomeCapture.Outcome)] = [
            ([:], .pending), (["HOME_SAVING": true], .pending), (["HOME_REVISION": 9], .saved),
            (["HOME_SAVE_ERROR": true], .failed), (["RUNTIME_ID": 11, "HOME_REVISION": 9], .unknown),
            (["HOME_REVISION": 10], .unknown), (["HOME_REVISION": 9, "HOME_CUSTOM": false], .unknown)
        ]
        for (change, expected) in cases {
            let next = try frame(change)
            let panel = RobotPanelStatus(next, startedAt: 1, now: 1.1)
            precondition(item.outcome(next, panel: panel, revision: 5, now: 1.1,
                                      acceptedRevision: 9) == expected)
        }
        let client = RobotClient(host: "192.0.2.1", port: 8099)
        let stop = try client.makeRequest(RobotClient.emergencyPath, method: "POST", timeout: 0.7)
        precondition(stop.url?.query == "c=CMD_ESTOP" && stop.httpMethod == "POST" && stop.httpBody == nil)
        for held in [true, false] {
            let snap = try snapshot(["CONTROL_PHASE": "stopped", "LOCKED": true,
                                     "CAN_ESTOP": true, "ESTOP_SOURCE": "vision",
                                     "MAC_ESTOP": true, "HOLD_CONFIRMED": held])
            let panel = RobotPanelStatus(snap, startedAt: 1, now: 1.1)
            precondition(panel.emergencyStopped(at: 1.1))
            precondition(panel.reason(at: 1.1)?.contains("头显") == true)
            precondition(panel.reason(at: 1.1)?.contains(held ? "已确认" : "未确认") == true)
        }
    }

    static func checkMotionModes() throws {
        var reads = RobotStatusReads()
        let preCommand = reads.begin(1)
        reads.invalidate()
        precondition(!reads.current(preCommand) && reads.endpoint == nil)
        let postCommand = reads.begin(1)
        reads.finish(preCommand) // stale failure cannot clear the newer request
        precondition(!reads.current(preCommand) && reads.current(postCommand) && reads.endpoint == 1)
        reads.finish(postCommand)
        precondition(reads.endpoint == nil)

        let capable: [String: Any] = [
            "MODE_CONTROL_V2": true, "MANUAL_READY": true,
            "MANUAL_MODE": "off", "CAN_VISION": false, "VISION_OWNS_MODE": false,
            "MODE_SWITCHING": false, "HEAD_FOLLOW": false, "MAC_STOP_ONLY": true,
            "VISION_INDEPENDENT": true, "RUNTIME_ID": 10, "CAN_ESTOP": true,
            "RETURNING": false, "RECORD_RUNNING": false
        ]
        func snap(_ fields: [String: Any], following: Bool = false) throws -> RobotSnapshot {
            var data = capable.merging(fields) { _, next in next }
            data["START"] = following
            return try snapshot(data, state: ["following": following])
        }
        func movement(_ s: RobotSnapshot, revision: Int = 1, startedAt: Double = 1) -> VisionMotion? {
            let panel = RobotPanelStatus(s, startedAt: startedAt, now: startedAt + 0.05)
            return VisionMotion(s, panel: panel, revision: revision, now: startedAt + 0.05)
        }
        let legacy = movement(try snapshot([:]))
        precondition(legacy == nil)
        let idle = movement(try snap([:]))!
        precondition(idle.manualSession(revision: 1, now: 1.08) == nil)
        let legacyPC2 = movement(try snap(["MODE_CONTROL_V2": NSNull(), "MANUAL_READY": NSNull()]))!
        precondition(legacyPC2.confirmation(.upper, now: 1.08) != nil)
        precondition(legacyPC2.confirmation(.mobile, now: 1.08) != nil)
        for action in [VisionMotion.Action.sport, .full, .off] {
            precondition(legacyPC2.confirmation(action, now: 1.08) == nil)
        }
        let upper = idle.confirmation(.upper, now: 1.08)!
        let mobile = idle.confirmation(.mobile, now: 1.08)!
        let noMac = try snap(["MAC_ONLINE": false])
        precondition(movement(noMac)?.confirmation(.upper, now: 1.08) == upper)
        precondition(movement(noMac)?.confirmation(.mobile, now: 1.08) == mobile)
        var prepared = VisionGate()
        observe(&prepared, noMac)
        precondition(prepared.prepare(now: 1.08, generation: 1) && prepared.allowsModeSelection)
        observe(&prepared, try snap(["TRACKING_FRESH": true, "CONTROL_SAMPLE": 4]))
        precondition(prepared.requestOnce(now: 1.09, hands: true, generation: 1) != nil)
        precondition(!prepared.allowsModeSelection)
        let latest = movement(try snap(["CONTROL_SAMPLE": 9]))!
        precondition(latest.path(upper, now: 1.1) == "/cmd?c=CMD_UPPER.11.9")
        precondition(latest.path(mobile, now: 1.1) == "/cmd?c=CMD_MOBILE.11.9")
        precondition(latest.path(mobile, now: 1.36) == nil)
        precondition(latest.confirmation(.headOn, now: 1.1) == nil)
        let invalid: [[String: Any]] = [
            ["CONTROL_EPOCH": 12], ["RUNTIME_ID": 11], ["LOCKED": true], ["STOP": true],
            ["MODE_SWITCHING": true], ["RECORD_RUNNING": true], ["INITIALIZING": true],
            ["CAN_ESTOP": false], ["CONTROL_PHASE": "api"], ["MANUAL_MODE": "unknown"],
            ["MOVING": true], ["PENDING_MODE": "mobile"], ["READY": false], ["FATAL": true]
        ]
        for changes in invalid {
            let denied = movement(try snap(changes))
            precondition(denied?.path(mobile, now: 1.1) == nil)
        }
        let changed = movement(try snap([:]), revision: 2)
        precondition(changed?.path(upper, now: 1.1) == nil)

        var lease = VisionModeLease()
        let pending = movement(try snap(["CONTROL_PHASE": "manual", "MODE_SWITCHING": true,
                                         "INITIALIZING": true, "MAC_ONLINE": false,
                                         "VISION_OWNS_MODE": true, "PENDING_MODE": "mobile",
                                         "CONTROL_EPOCH": 12]))!
        let session = pending.manualSession(revision: 1, now: 1.1)!
        precondition(session.runtime == 10 && session.epoch == 12)
        precondition(pending.manualSession(revision: 2, now: 1.1) == nil)
        precondition(pending.manualSession(revision: 1, now: 1.7) == nil)
        lease.observe(pending, now: 1.1)
        precondition(!lease.permitsHeadOnly(pending, now: 1.1))
        lease.request(mobile, now: 1.1)
        precondition(lease.permitsHeadOnly(idle, now: 1.11))
        lease.observe(nil, now: 1.15, pollStarted: 1.09)
        lease.observe(pending, now: 1.2, pollStarted: 1.11)
        precondition(lease.permitsHeadOnly(pending, now: 1.21))
        var expiredActive = lease
        expiredActive.expireStatus(now: 1.61)
        precondition(!expiredActive.hasActiveLease && !expiredActive.awaitingGrant(now: 1.61))
        var inFlight = VisionModeLease()
        inFlight.request(mobile, now: 1.1)
        inFlight.expireStatus(now: 1.61)
        precondition(inFlight.awaitingGrant(now: 1.61) && !inFlight.hasActiveLease)
        let prior = movement(try snap([:]), startedAt: 1.62)!
        inFlight.observe(prior, now: 1.67, pollStarted: 1.62)
        precondition(!inFlight.permitsHeadOnly(prior, now: 1.67))
        var disconnected = inFlight
        disconnected.observe(nil, now: 1.68, pollStarted: 1.63)
        let newGrant = movement(try snap(["CONTROL_PHASE": "manual", "CONTROL_EPOCH": 12,
                                        "MANUAL_MODE": "mobile", "VISION_OWNS_MODE": true]), startedAt: 1.69)!
        inFlight.observe(newGrant, now: 1.74, pollStarted: 1.69)
        precondition(inFlight.permitsHeadOnly(newGrant, now: 1.75))
        disconnected.observe(newGrant, now: 1.74, pollStarted: 1.69)
        precondition(!disconnected.permitsHeadOnly(newGrant, now: 1.75))
        var delayed = VisionModeLease()
        delayed.request(mobile, now: 1.1)
        let lateGrant = movement(try snap(["CONTROL_PHASE": "manual", "CONTROL_EPOCH": 12,
                                         "MANUAL_MODE": "mobile", "VISION_OWNS_MODE": true]), startedAt: 1.8)!
        delayed.observe(lateGrant, now: 1.86)
        precondition(!delayed.hasActiveLease && !delayed.permitsHeadOnly(lateGrant, now: 1.87))
        let ownedHeartbeat = try snap(["CONTROL_PHASE": "manual", "MANUAL_MODE": "mobile",
                                       "VISION_OWNS_MODE": true, "CONTROL_EPOCH": 12])
        let owned = movement(ownedHeartbeat)!
        precondition(owned.manualSession(revision: 1, now: 1.3)?.epoch == 12)
        let refreshed = movement(ownedHeartbeat, startedAt: 2.45)!
        lease.observe(refreshed, now: 2.5)
        precondition(lease.permitsHeadOnly(refreshed, now: 2.6))
        precondition(!lease.permitsHeadOnly(owned, now: 2.6))
        precondition(owned.confirmation(.upper, now: 1.1) != nil)
        precondition(owned.confirmation(.mobile, now: 1.1) == nil)
        let renew = owned.confirmation(.mobile, now: 1.1, renewOwned: true)!
        precondition(renew.renewsOwnership && !renew.takesOwnership)
        precondition(owned.path(renew, now: 1.1) == "/cmd?c=CMD_MOBILE.12.3")
        precondition(pending.path(renew, now: 1.1) == nil && owned.path(renew, now: 1.7) == nil)
        lease.observe(nil, now: 2.7)
        lease.observe(refreshed, now: 2.8)
        precondition(!lease.permitsHeadOnly(refreshed, now: 2.8))

        // A stable external mode may be transferred only on the explicit
        // PC2 offer. Selection can target the same mode as the previous owner.
        let modes: [VisionMotion.Action] = [.upper, .mobile, .sport, .full]
        for action in modes {
            let enter = idle.confirmation(action, now: 1.08)!
            precondition(latest.path(enter, now: 1.1) == "/cmd?c=\(action.rawValue).11.9")
        }
        precondition(idle.confirmation(.off, now: 1.08) == nil)
        for source in modes {
            let name = source.target!.rawValue
            let fields: [String: Any] = [
                "CONTROL_PHASE": "manual", "MANUAL_MODE": name, "VISION_CAN_TAKEOVER": true,
                "MOVING": false, "MAC_ONLINE": false
            ]
            let external = movement(try snap(fields))!
            let take = external.confirmation(.mobile, now: 1.08)!
            precondition(external.canTakeOver && take.takesOwnership)
            precondition(external.confirmation(.off, now: 1.08) == nil)
            let local = movement(try snap(fields.merging(["VISION_OWNS_MODE": true, "VISION_CAN_TAKEOVER": false]) { _, new in new }))!
            precondition(local.confirmation(.off, now: 1.08) != nil)
            for action in modes {
                let takeover = external.confirmation(action, now: 1.08)!
                precondition(takeover.takesOwnership)
                precondition(external.path(takeover, now: 1.08) == "/cmd?c=\(action.rawValue).11.3")
                precondition((local.confirmation(action, now: 1.08) == nil) == (action == source))
                let outcome = movement(try snap(["CONTROL_PHASE": "manual", "MANUAL_MODE": action.target!.rawValue,
                                                 "VISION_OWNS_MODE": true, "CONTROL_EPOCH": 12]))!
                var cross = VisionModeLease()
                cross.request(takeover, now: 1.08)
                cross.observe(outcome, now: 1.15)
                precondition(cross.permitsHeadOnly(outcome, now: 1.15))
                precondition(outcome.manualSession(revision: 1, now: 1.15)?.epoch == 12)
            }
            precondition(external.confirmation(.upper, now: 1.08)?.takesOwnership == true)
            precondition(external.path(take, now: 1.09) == "/cmd?c=CMD_MOBILE.11.3")
            precondition(external.manualSession(revision: 1, now: 1.1)?.epoch == 11)
            var transfer = VisionModeLease()
            transfer.observe(external, now: 1.09)
            precondition(!transfer.permitsHeadOnly(external, now: 1.1))
            transfer.request(take, now: 1.11)
            transfer.observe(owned, now: 1.2)
            precondition(transfer.permitsHeadOnly(owned, now: 1.21))
            precondition(!owned.canTakeOver)
            for denied: [String: Any] in [
                ["VISION_CAN_TAKEOVER": false], ["VISION_CAN_TAKEOVER": NSNull()],
                ["MANUAL_READY": false], ["MANUAL_READY": NSNull()], ["CONTROL_PHASE": "api"],
                ["MOVING": true], ["MODE_SWITCHING": true], ["LOCKED": true], ["HEAD_FOLLOW": true],
                ["RECORD_RUNNING": true], ["RETURNING": true], ["VISION_INDEPENDENT": false]
            ] {
                let blocked = movement(try snap(fields.merging(denied) { _, next in next }))
                precondition(blocked?.confirmation(.upper, now: 1.1) == nil)
                precondition(blocked?.confirmation(.mobile, now: 1.1) == nil)
            }
            let following = movement(try snap(fields, following: true))
            precondition(following?.path(take, now: 1.1) == nil)
            let ownershipChanged = movement(try snap(fields.merging(["VISION_OWNS_MODE": true]) { _, v in v }))
            precondition(ownershipChanged?.path(take, now: 1.1) == nil)
        }
        let monitor = try JSONDecoder().decode(RobotSnapshot.self, from: Data(
            #"{"proc":"running","following":false,"paused":true,"recording":false,"ready":true,"hb":{"G1_SUPERVISED":true,"STOP":false},"hb_age":0.01}"#.utf8))
        precondition(monitor.monitorOnly && !monitor.teleopPort && movement(monitor) == nil)
        let monitorPanel = RobotPanelStatus(monitor, startedAt: 1, now: 1.01)
        precondition(monitorPanel.reason(at: 1.02)?.contains("监看") == true)
        let pair = StartUplink(connection: 3, generation: 5, left: 9.99, right: 10, head: 9.95)
        precondition(pair.valid(now: 10.05, connection: 3, generation: 5))
        precondition(!pair.valid(now: 10.11, connection: 3, generation: 5))
        precondition(!pair.valid(now: 10.05, connection: 4, generation: 5))
        precondition(!pair.valid(now: 10.05, connection: 3, generation: 6))
        let stale = StartUplink(connection: 3, generation: 5, left: 9.88, right: 10, head: 10)
        precondition(!stale.valid(now: 10.05, connection: 3, generation: 5))

        // A Mac-owned mobile lease cannot silently become an arms-only grant.
        var fault: [String: Any] = ["CONTROL_PHASE": "manual", "MANUAL_MODE": "mobile",
            "FINGER_FAULT_MASK": 128, "VISION_ARMS_ONLY": false, "VISION_CAN_TAKEOVER": true, "MOVING": false,
            "VISION_START_ISSUE": "手指已隔离，请先接管", "CAN_VISION": false]
        let blocked = try snap(fault)
        precondition(blocked.hb?.connectionIssue == "手指已隔离，请先接管")
        precondition(movement(blocked)?.fingerNotice?.contains("右拇指辅助旋转") == true)
        let grant = movement(blocked)!.confirmation(.mobile, now: 1.08)!
        precondition(grant.takesOwnership && !grant.renewsOwnership)
        var gated = VisionGate()
        observe(&gated, blocked)
        precondition(!gated.prepare(now: 1.08, generation: 1))
        fault["VISION_START_ISSUE"] = NSNull()
        fault["VISION_ARMS_ONLY"] = true
        fault["CAN_VISION"] = true
        observe(&gated, try snap(fault))
        precondition(!gated.prepare(now: 1.08, generation: 1))
        fault["VISION_OWNS_MODE"] = true
        fault["VISION_CAN_TAKEOVER"] = false
        fault["CONTROL_EPOCH"] = 12
        observe(&gated, try snap(fault))
        precondition(gated.prepare(now: 1.08, generation: 1))
        fault["CONTROL_SAMPLE"] = 5
        fault["TRACKING_FRESH"] = true
        observe(&gated, try snap(fault))
        precondition(gated.requestOnce(now: 1.09, hands: true, generation: 1) == nil)
        let arms = gated.requestOnce(now: 1.09, hands: true, generation: 1, confirmArmsOnly: true)
        precondition(arms?.path == "/cmd?c=CMD_START_ARMS.12.5" && arms?.method == "GET")
        precondition(gated.canSendStart(now: 1.10, ticketDeadline: 1.12))
        precondition(!gated.canSendStart(now: 1.13, ticketDeadline: 1.12))
        let armsLive = try snap(fault, following: true)
        for mismatch: [String: Any] in [["HEAD_FOLLOW": true], ["MOVING": true], ["RUNTIME_ID": 9],
                                          ["VISION_OWNS_MODE": false], ["FINGER_FAULT_MASK": 4096]] {
            var blockedGate = gated
            let changed = try snap(fault.merging(mismatch) { _, new in new }, following: true)
            observe(&blockedGate, changed)
            precondition(!blockedGate.armed)
        }
        observe(&gated, armsLive)
        precondition(gated.showsFollowToolbar(1.1))
        precondition(movement(armsLive)!.confirmation(.headOn, now: 1.1) == nil)
        fault["FINGER_FAULT_MASK"] = 0
        fault["VISION_ARMS_ONLY"] = false
        observe(&gated, try snap(fault, following: true))
        precondition(!gated.armed)
        let denied = try JSONDecoder().decode(RobotReply.self, from: Data(#"{"ok":false,"msg":"请等待底盘停稳"}"#.utf8))
        precondition(denied.movementRejection == "请等待底盘停稳")

        // Exercise a real upper -> mobile switch. PC2 grants the new
        // generation before it has finished the standing checks.
        let previous = movement(try snap(["CONTROL_PHASE": "manual", "MANUAL_MODE": "upper",
                                          "VISION_OWNS_MODE": true]))!
        let switchToMobile = previous.confirmation(.mobile, now: 1.08)!
        var attempt = VisionModeAttempt(switchToMobile, now: 1.1)!
        var handoff = VisionModeLease()
        handoff.request(switchToMobile, now: 1.1)
        handoff.observe(pending, now: 1.15, pollStarted: 1.09)
        precondition(!handoff.permitsHeadOnly(pending, now: 1.16))
        handoff.observe(pending, now: 1.2, pollStarted: 1.11)
        precondition(handoff.permitsHeadOnly(pending, now: 1.21))
        handoff.observe(refreshed, now: 2.5)
        precondition(handoff.permitsHeadOnly(refreshed, now: 2.6))
        let expired = try snap(["CONTROL_EPOCH": 13, "CONTROL_REASON": "manual_expired",
                                "MODE_ISSUE": "新控制会话的心跳中断"])
        let expiryPanel = RobotPanelStatus(expired, startedAt: 2.6, now: 2.65)
        precondition(handoff.interruption(expired, panel: expiryPanel, revision: 1, now: 2.65) == "新控制会话的心跳中断")
        precondition(handoff.interruption(expired, panel: expiryPanel, revision: 2, now: 2.65) == nil)
        precondition(handoff.interruption(expired, panel: expiryPanel, revision: 1, now: 3.3) == nil)

        func result(_ changes: [String: Any], at start: Double = 1.2, age: Double = 0.1,
                    revision: Int = 1) throws -> VisionModeAttempt.Outcome {
            let s = try snapshot(capable.merging(changes) { _, value in value }, state: ["hb_age": age])
            let now = start + 0.05
            let panel = RobotPanelStatus(s, startedAt: start, now: now)
            return attempt.observe(s, panel: panel, state: movement(s, revision: revision, startedAt: start),
                                   revision: revision, pollStarted: start, now: now)
        }
        let granted: [String: Any] = ["CONTROL_PHASE": "manual", "MANUAL_MODE": "mobile",
                                      "VISION_OWNS_MODE": true, "CONTROL_EPOCH": 12]
        let entering: [String: Any] = ["CONTROL_PHASE": "manual", "PENDING_MODE": "mobile",
                                       "MODE_SWITCHING": true, "VISION_OWNS_MODE": true,
                                       "CONTROL_EPOCH": 12, "READY": false, "INITIALIZING": true]
        for changes: [String: Any] in [
            ["MODE_SWITCHING": true, "MODE_PROGRESS": "handoff_smoothing"],
            ["MANUAL_READY": false], ["INITIALIZING": true], ["READY": false]
        ] {
            let fields = granted.merging(changes) { _, value in value }
            guard case .entering = try result(fields) else { preconditionFailure("Premature ready") }
            let status = movement(try snap(fields))!
            var ramp = VisionModeLease()
            ramp.request(switchToMobile, now: 1.1)
            ramp.observe(status, now: 1.2)
            precondition(ramp.permitsHeadOnly(status, now: 1.2))
            precondition(status.confirmation(.off, now: 1.2) == nil)
        }
        attempt = VisionModeAttempt(switchToMobile, now: 1.1)!
        // A cancel belongs to the pending entry, even if its completion
        // would otherwise have exactly the same runtime and epoch.
        let cancellable = movement(try snap(entering))!
        let cancel = cancellable.confirmation(.cancelMode, now: 1.2)!
        precondition(cancel.pending == .mobile && !cancel.renewsOwnership)
        precondition(cancellable.path(cancel, now: 1.21) == "/cmd?c=CMD_CANCEL_MODE.12.3")
        precondition(cancellable.confirmation(.off, now: 1.21) == nil)
        precondition(owned.path(cancel, now: 1.21) == nil)
        for conflict: [String: Any] in [
            ["VISION_OWNS_MODE": false], ["MODE_CONTROL_V2": false], ["CONTROL_EPOCH": 13],
            ["PENDING_MODE": "full"], ["PENDING_MODE": NSNull()], ["MANUAL_MODE": "mobile"],
            ["MODE_SWITCHING": false], ["RECORD_RUNNING": true], ["RETURNING": true]
        ] {
            let invalid = movement(try snap(entering.merging(conflict) { _, v in v }))
            precondition(invalid?.path(cancel, now: 1.21) == nil)
        }
        var cancellation = VisionModeLease()
        precondition(!cancellation.canCancel(cancellable, now: 1.2))
        cancellation.request(switchToMobile, now: 1.1)
        cancellation.observe(cancellable, now: 1.2)
        precondition(cancellation.canCancel(cancellable, now: 1.2))
        cancellation.request(cancel, now: 1.2)
        precondition(!cancellation.awaitingGrant(now: 1.2) && cancellation.permitsHeadOnly(cancellable, now: 1.2))
        cancellation.observe(owned, now: 1.22)
        precondition(!cancellation.canCancel(owned, now: 1.22) && cancellation.permitsHeadOnly(owned, now: 1.22))
        attempt = VisionModeAttempt(cancel, now: 1.2)!
        let lateCancel = try result(granted, at: 1.23)
        guard case .interrupted = lateCancel else { preconditionFailure("Late cancellation treated as exit") }
        let cancelledButSwitching = try result(["CONTROL_REASON": "manual_exit", "CONTROL_EPOCH": 13,
                                                "MODE_SWITCHING": true], at: 1.24)
        guard case .entering = cancelledButSwitching else { preconditionFailure("Wait for vendor release") }
        let cancelled = try result(["CONTROL_REASON": "manual_exit", "CONTROL_EPOCH": 13], at: 1.25)
        let wrongGeneration = try result(["CONTROL_REASON": "manual_exit", "CONTROL_EPOCH": 14], at: 1.25)
        precondition(cancelled == .completed && wrongGeneration == .unknown)
        attempt = VisionModeAttempt(switchToMobile, now: 1.1)!
        let priorIssue = try result(["MODE_ISSUE": "之前的请求未能切换"])
        let oldPoll = try result(granted, at: 1.09)
        let stalePoll = try result(granted, age: 0.7)
        precondition(priorIssue == .waiting && oldPoll == .waiting && stalePoll == .waiting)
        precondition(attempt.expired(at: 3.2))
        for (stage, message) in [("hold_settling", "持位"), ("handoff_wait_lease", "头姿"),
                                 ("stand_level_wait", "站立"), ("confirm_regular", "步态")] {
            let update = try result(entering.merging(["MODE_PROGRESS": stage]) { _, new in new })
            guard case .entering(let progress) = update, progress.contains(message) else {
                preconditionFailure("Missing progress for \(stage)")
            }
        }
        precondition(!attempt.expired(at: 36.1) && attempt.expired(at: 38.1))
        let timeout = try result(granted, at: 38.1)
        let completed = try result(granted, at: 35.8)
        precondition(timeout == .unknown && completed == .completed)
        for failure in ["hold_unsettled", "transition_lease_lost", "stand_not_level", "transition_feedback_lost"] {
            let failed = try result(["CONTROL_EPOCH": 13, "MODE_ISSUE": "现场反馈异常", "CONTROL_REASON": failure])
            precondition(failed == .interrupted("现场反馈异常"))
        }
        let oldPC2 = try result(["CONTROL_EPOCH": 13])
        guard case .interrupted(let message) = oldPC2, message.contains("待命") else {
            preconditionFailure("Missing fallback for a legacy handoff that returned to standby")
        }
        let stopped = try result(["CONTROL_EPOCH": 13, "CONTROL_PHASE": "stopped", "LOCKED": true,
                                  "FATAL": true, "MODE_ISSUE": "机载故障"])
        precondition(stopped == .interrupted("机载故障"))
        for conflict: [String: Any] in [
            ["CONTROL_EPOCH": 13], ["RUNTIME_ID": 21], ["MANUAL_MODE": "upper"],
            ["VISION_OWNS_MODE": false], ["MODE_SWITCHING": true], ["CONTROL_PHASE": "api"],
            ["PENDING_MODE": "upper"], ["MODE_SWITCHING": true, "PENDING_MODE": "mobile"]
        ] {
            let fields = granted.merging(conflict) { _, next in next }
            let invalidResult = try result(fields)
            precondition(invalidResult == .unknown)
            let invalidStatus = movement(try snap(fields))!
            var rejectedLease = VisionModeLease()
            rejectedLease.request(switchToMobile, now: 1.1)
            rejectedLease.observe(invalidStatus, now: 1.2)
            precondition(!rejectedLease.permitsHeadOnly(invalidStatus, now: 1.21))
            rejectedLease.observe(owned, now: 1.22)
            precondition(!rejectedLease.permitsHeadOnly(owned, now: 1.23))
        }
        let otherPC2 = try result(granted, revision: 2)
        precondition(otherPC2 == .unknown)
        let back = owned.confirmation(.upper, now: 1.2)!
        attempt = VisionModeAttempt(back, now: 1.25)!
        let backToUpper = try result(["MANUAL_MODE": "upper", "VISION_OWNS_MODE": true,
                                      "CONTROL_EPOCH": 13, "CONTROL_PHASE": "manual"], at: 1.3)
        precondition(backToUpper == .completed)

        let turnOff = owned.confirmation(.off, now: 1.2)!
        precondition(owned.path(turnOff, now: 1.2) == "/cmd?c=CMD_OFF.12.3")
        var exitLease = VisionModeLease()
        exitLease.request(turnOff, now: 1.2)
        precondition(!exitLease.permitsHeadOnly(owned, now: 1.21))
        attempt = VisionModeAttempt(turnOff, now: 1.2)!
        let releasing = try result(["CONTROL_PHASE": "manual", "CONTROL_EPOCH": 13, "MANUAL_MODE": "mobile",
                                    "MODE_SWITCHING": true, "CONTROL_REASON": "manual_exit"], at: 1.3)
        guard case .entering = releasing else { preconditionFailure("SDK release must wait") }
        for epoch in [13, 14] {
            let success = try result(["CONTROL_EPOCH": epoch, "CONTROL_REASON": "manual_exit"], at: 1.5)
            let expiry = try result(["CONTROL_EPOCH": epoch, "CONTROL_REASON": "manual_expired"], at: 1.5)
            precondition(success == .completed && expiry != .completed)
        }
        for name in ["upper", "mobile", "full", "sport"] {
            // Even inconsistent permissions in a manual heartbeat cannot
            // enable any of the three independent vision return paths.
            var data: [String: Any] = [
                "CONTROL_PHASE": "manual", "MANUAL_MODE": name, "CAN_VISION": true,
                "CAN_PAUSE_HOME": true, "HOME_AVAILABLE": true, "CAN_PAUSE_MODEL": true,
                "CAN_PAUSE_SIDES": true, "RETURN_HEAD_SUPPORTED": true, "HOLD_CONFIRMED": true,
                "CAN_SET_HOME": true
            ]
            let waiting = try snap(data)
            let other = movement(waiting)!
            precondition(other.confirmation(.upper, now: 1.1) == nil && other.confirmation(.mobile, now: 1.1) == nil)
            var gate = VisionGate()
            observe(&gate, waiting)
            precondition(!gate.prepare(now: 1.05, generation: 1))
            data["VISION_OWNS_MODE"] = true
            observe(&gate, try snap(data))
            if name == "sport" {
                precondition(!gate.prepare(now: 1.05, generation: 1))
                continue
            }
            precondition(gate.prepare(now: 1.05, generation: 1))
            data["CONTROL_SAMPLE"] = 4
            data["TRACKING_FRESH"] = true
            observe(&gate, try snap(data))
            precondition(!gate.supportsReturn && !gate.supportsPresets && gate.returnIdentity(endpoint: 1) == nil)
            for pose in ReturnPose.allCases {
                precondition(gate.requestReturnOnce(now: 1.06, hands: true, generation: 1, pose: pose) == nil)
            }
            precondition(gate.requestOnce(now: 1.06, hands: true, generation: 1) == .start(epoch: 11, sample: 4))
            let requesting = gate
            let live = try snap(data, following: true)
            observe(&gate, live)
            precondition(gate.showsFollowToolbar(1.07) && !gate.canReturn(1.07))
            precondition(!gate.allowsModeSelection)
            for pose in ReturnPose.allCases {
                precondition(gate.requestReturnOnce(now: 1.07, hands: true, generation: 1, pose: pose) == nil)
            }
            let panel = movement(live)!
            let manual = panel.manualSession(revision: 1, now: 1.1)!
            precondition(manual.runtime == 10 && manual.epoch == 11)
            let on = panel.confirmation(.headOn, now: 1.1)
            if name == "mobile" {
                precondition(panel.path(on!, now: 1.1) == "/cmd?c=CMD_HEAD_ON.11.4")
                for field in ["TRACKING_HOLD", "TRACKING_RECOVERY", "HEAD_FOLLOW", "MODE_SWITCHING", "MOVING", "MAC_ESTOP"] {
                    let denied = movement(try snap(data.merging([field: true]) { _, new in new }, following: true))
                    precondition(denied?.path(on!, now: 1.1) == nil)
                }
            } else {
                precondition(on == nil)
            }
            data["CAN_VISION"] = false
            observe(&gate, try snap(data))
            precondition(!gate.armed && !gate.available(1.1))
            gate = requesting
            data["CAN_VISION"] = true
            data["CONTROL_EPOCH"] = 12
            observe(&gate, try snap(data, following: true))
            precondition(!gate.armed)
        }
    }

    static func main() throws {
        try checkMotionModes()
        try checkOperatorControls()
        try checkBriefOcclusion()
        @discardableResult
        func check(_ changes: [String: Any], state: [String: Any] = [:], battery: Int? = nil,
                   reason: String? = nil, file: StaticString = #file, line: UInt = #line) throws -> RobotPanelStatus {
            let s = try snapshot(changes, state: state)
            let panel = RobotPanelStatus(s, startedAt: 1, now: 1.05)
            precondition(panel.batteryPercent(at: 1.05) == battery, file: file, line: line)
            precondition(panel.reason(at: 1.05) == reason, file: file, line: line)
            var gate = VisionGate()
            observe(&gate, s)
            precondition(!gate.armed && !gate.startable(1.05), file: file, line: line)
            precondition(gate.prepare(now: 1.05, generation: 4) == (reason == nil && !s.following),
                         file: file, line: line)
            return panel
        }

        try check([:])
        try checkRestart()
        try checkServiceRestart()
        try checkStandbyResume()
        try check(["RESTART_PENDING": true], reason: "PC2 正在重启遥操服务")
        let lost = try check(["TRACKING_HOLD": true])
        let held = try check(["TRACKING_HOLD": true, "START": true, "TRACKING_FRESH": true],
                             state: ["following": true])
        let recovery = try check(["TRACKING_RECOVERY": true])
        let interrupted = try check(["RETURN_STATE": "interrupted", "HOLD_CONFIRMED": true])
        precondition(interrupted.trackingNotice(at: 1.1)?.contains("回位已取消") == true)
        try check(["RETURN_STATE": "interrupted", "HOLD_CONFIRMED": false],
                  reason: "追踪中断，回位已取消。双臂持位未确认，请核对现场。")
        precondition(lost.trackingNotice(at: 1.1)?.contains("手动重新准备") == true)
        precondition(held.trackingNotice(at: 1.1)?.contains("上一帧") == true)
        precondition(recovery.trackingNotice(at: 1.1)?.contains("恢复") == true)
        precondition(recovery.trackingNotice(at: recovery.expires) == nil)
        for (raw, percent) in [(0.0, 0), (27.6, 28), (100.0, 100)] {
            try check(["G1_BATTERY": raw], battery: percent)
        }
        let malformed: [Any] = [-0.1, 100.1, "29", true, NSNull(), [29]]
        for value in malformed { try check(["G1_BATTERY": value]) }

        var lock: [String: Any] = [
            "CONTROL_PHASE": "stopped", "LOCKED": true, "MAC_ONLINE": false,
            "MAINTENANCE_LOCK": true, "G1_BATTERY": 29, "READY": false
        ]
        let locked = try check(lock, battery: 29, reason: "PC2 处于维护状态，请现场复核")
        // Permission is denied immediately. The battery has its own freshness deadline.
        precondition(locked.batteryPercent(at: 1.59) == 29)
        precondition(locked.batteryPercent(at: locked.expires) == nil)
        precondition(locked.reason(at: locked.expires) == "PC2 状态已过期")
        lock["MAC_ONLINE"] = true
        try check(lock, battery: 29, reason: "PC2 处于维护状态，请现场复核")
        lock["STOP"] = true
        try check(lock, battery: 29, reason: "PC2 正在停机，请核实机器人状态")
        try check(["LOCKED": true, "MAC_ONLINE": false], reason: "G1 已停止，请现场核查机载状态")
        try check(["MAC_ONLINE": false], reason: "PC2 未启用头显独立遥操，请核对机载配置")
        let solo = try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "G1_BATTERY": 80], battery: 80)
        precondition(solo.independentVision)
        let stopOnly: [String: Any] = ["MAC_STOP_ONLY": true, "VISION_INDEPENDENT": true, "MAC_ONLINE": false]
        for (key, value) in ["MAC_ONLINE": NSNull(), "MAC_ESTOP": false] as [String: Any] {
            let result = try check(stopOnly.merging([key: value]) { _, new in new })
            precondition(result.independentVision)
        }
        try check(["MAC_STOP_ONLY": true, "MAC_ONLINE": true],
                  reason: "PC2 未启用头显独立遥操，请核对机载配置")
        try check(["MAC_STOP_ONLY": true, "MAC_ONLINE": true, "VISION_INDEPENDENT": false],
                  reason: "PC2 未启用头显独立遥操，请核对机载配置")
        let api = stopOnly.merging(["AUTO_API": true, "CONTROL_PHASE": "api"]) { _, new in new }
        let priority = try check(api)
        precondition(priority.canTakeOverAPI(at: 1.05) && !priority.canTakeOverAPI(at: priority.expires))
        for field in ["AUTO_API", "MAC_STOP_ONLY", "VISION_INDEPENDENT"] {
            var legacy = api
            legacy.removeValue(forKey: field)
            try check(legacy, reason: "API 正在控制，头显跟随不可用")
        }
        var stopped = stopOnly
        stopped["MAC_ESTOP"] = true
        try check(stopped, reason: "Mac 已急停，双臂持位未确认")
        stopped["LOCKED"] = true
        stopped["CONTROL_PHASE"] = "stopped"
        stopped["HOLD_CONFIRMED"] = true
        let stopPanel = try check(stopped, reason: "Mac 已急停，双臂持位已确认")
        precondition(stopPanel.emergencyStopped(at: 1.05) && !stopPanel.emergencyStopped(at: stopPanel.expires))
        precondition(!stopPanel.independentVision)
        try check(stopped.merging(["FATAL": true]) { _, new in new }, reason: "PC2 报告故障，请现场核查")
        stopped["RESTART_PENDING"] = true
        try check(stopped, reason: "Mac 已急停，双臂持位已确认")
        stopped["RECORD_RUNNING"] = true
        try check(stopped, state: ["recording": true], reason: "Mac 已急停，双臂持位已确认")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": false],
                  reason: "PC2 未启用头显独立遥操，请核对机载配置")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": NSNull()],
                  reason: "PC2 未启用头显独立遥操，请核对机载配置")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "CONTROL_PHASE": "api"],
                  reason: "API 正在控制，头显跟随不可用")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "CONTROL_PHASE": "hold"],
                  reason: "原位保持中，头显跟随不可用")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "LOCKED": true],
                  reason: "G1 已停止，请现场核查机载状态")
        try check(["MAC_ONLINE": false, "VISION_INDEPENDENT": true, "G1_SUPERVISED": false],
                  reason: "缺少机载状态，请核对头显 IP 和机载配置")
        try check(["CONTROL_PHASE": "hold"], reason: "原位保持中，头显跟随不可用")
        try check(["CONTROL_PHASE": "api"], reason: "API 正在控制，头显跟随不可用")
        try check(["INITIALIZING": true], reason: "PC2 正在初始化")
        try check(["READY": false], reason: "PC2 尚未准备好，请核对机载反馈")
        try check(["START": true], reason: "跟随状态正在同步")
        try check(["START": true], state: ["following": true], reason: "PC2 未收到有效双手追踪")
        try check(["START": true, "TRACKING_FRESH": true, "G1_BATTERY": 28],
                  state: ["following": true], battery: 28)

        for age in [0.66, -0.01] {
            try check(["G1_BATTERY": 28], state: ["hb_age": age], reason: "PC2 状态已过期或不完整")
        }
        try check(["CONTROL_SAMPLE": 0, "G1_BATTERY": 28], reason: "PC2 状态已过期或不完整")
        try check([:], state: ["hb": NSNull()], reason: "缺少机载状态，请核对头显 IP 和机载配置")
        try check(["G1_BATTERY": 28], state: ["teleop_port": false], reason: "PC2 遥操服务未就绪")

        // Neither a fresh battery nor a change in its value can replace a new tracking sample.
        var gate = VisionGate()
        observe(&gate, try snapshot(["G1_BATTERY": 29]))
        precondition(gate.prepare(now: 1.05, generation: 4))
        observe(&gate, try snapshot(["G1_BATTERY": 28, "TRACKING_FRESH": true]))
        precondition(!gate.startable(1.05))
        observe(&gate, try snapshot(["CONTROL_SAMPLE": 4, "TRACKING_FRESH": true]))
        precondition(gate.startable(1.05))
        observe(&gate, try snapshot(lock))
        precondition(!gate.armed && !gate.startable(1.05))
        var clock = HandPairClock()
        precondition(clock.take(left: 1, right: 1, now: 1))
        precondition(!clock.take(left: 1, right: 1, now: 1.02))
        precondition(!clock.take(left: 1.04, right: 1, now: 1.04))
        precondition(clock.take(left: 1.04, right: 1.03, now: 1.04))
        precondition(!clock.take(left: 1.05, right: 1.04, now: 1.30))
        precondition(clock.take(left: 1.31, right: 1.31, now: 1.32))
        print("Panel status passed")
    }
}
