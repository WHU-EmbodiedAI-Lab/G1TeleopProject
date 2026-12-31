import XCTest
@testable import G1Controller

final class ManualModeTests: XCTestCase {
    /// Synthetic PC2 responses only. No sockets, robot, credential, or model.
    private func status(_ mode: String, _ changes: [String: Any] = [:], writable: Int? = nil) throws -> ManualStatus {
        let low = mode == "full" || mode == "upper"
        let axes: [[String: Any]] = (0..<41).map { (id: Int) in
            ["id": id, "key": "axis", "label": "关节", "group": "test",
             "min_deg": -90, "max_deg": 90, "actual_deg": 0, "writable": id == writable]
        }
        var object: [String: Any] = [
            "runtime_id": 101, "epoch": 6, "sample": 12, "mode": mode, "authority": "manual",
            "joints": axes, "moving": false, "locked": false, "switching": false,
            "ready": true, "sport_supported": true, "low_level": low, "low_active": low, "hardware_known": true,
            "mobile_ready": !low, "fsm": low ? -1 : 501, "waist_hold": mode == "mobile",
            "remaining_m": 0, "remaining_deg": 0, "gait_reason": "ready", "reason": "manual",
            "upper_supported": true, "upper_ready": true, "vla_supported": true,
            "finger_stop_supported": true, "vision_following": false, "head_follow": false,
            "speed_control": true, "max_speed_m_s": 0.30, "max_turn_deg_s": 35,
            "deepseek_available": true, "deepseek_state": "idle", "deepseek_pending": false
        ]
        object.merge(changes) { _, new in new }
        return try ManualStatus.decode(JSONSerialization.data(withJSONObject: object))
    }

    func testUpperGrantsRequireTheCorrespondingHardwareAndAuthority() throws {
        for mode in ["upper", "mobile", "full"] {
            let s = try status(mode, writable: 15)
            XCTAssertNil(s.manualVlaIssue, mode)
            XCTAssertEqual(s.canDriveBase, mode == "mobile")
            for changes: [String: Any] in [["locked": true], ["vision_following": true],
                                           ["finger_faults": [35]], ["finger_stop_supported": false],
                                           ["model_positioning": true], ["hardware_known": false]] {
                XCTAssertNotNil(try status(mode, changes).manualVlaIssue, mode)
            }
        }
        XCTAssertNil(try status("upper", ["low_level": false, "low_active": false,
                                          "fsm": 501, "mobile_ready": true]).manualVlaIssue)
        XCTAssertNotNil(try status("upper", ["upper_supported": NSNull()]).manualVlaIssue)
        XCTAssertNotNil(try status("full", ["upper_ready": false]).manualVlaIssue)
        XCTAssertNotNil(try status("full", ["low_level": false]).manualVlaIssue)
        XCTAssertNotNil(try status("mobile", ["waist_hold": false]).manualVlaIssue)
        XCTAssertNoThrow(try status("full", writable: 0))
        XCTAssertThrowsError(try status("upper", writable: 0))
    }

    func testSportUsesGaitAndNeverOffersJointsOrVla() throws {
        let sport = try status("sport")
        XCTAssertTrue(sport.canDriveBase)
        XCTAssertNotNil(sport.manualVlaIssue)
        XCTAssertThrowsError(try status("sport", writable: 17))
        XCTAssertThrowsError(try status("sport", writable: 4))
        XCTAssertEqual(try status("full").confirmation(for: "sport"), .grounded)
        XCTAssertEqual(sport.confirmation(for: "full"), .suspended)
        XCTAssertNoThrow(try status("off", ["ready": false, "pending_mode": "sport", "switching": true]))
        XCTAssertFalse(try status("sport", ["mobile_ready": false]).canDriveBase)
        XCTAssertThrowsError(try status("unknown"))
    }

    func testPausedLowLevelCanEnterModesDirectlyEvenBeforeManualReady() throws {
        let paused = try status("off", [
            "authority": "vision", "reason": "vision_stop", "ready": false,
            "direct_modes": true, "hardware_known": true, "low_level": true,
            "low_active": true, "mobile_ready": false, "fsm": -1, "standby_ready": true,
            "preflight": "ready", "roll_deg": 3.1, "pitch_deg": 8.7
        ])
        let upper = try XCTUnwrap(paused.modeAction(for: "upper", externalOwner: false).request)
        XCTAssertEqual(upper.confirmation, .ordinary)
        XCTAssertEqual(Set(upper.fields.keys), ["mode", "direct"])
        XCTAssertEqual(upper.fields["direct"] as? Bool, true)
        for target in ["mobile", "sport"] {
            let action = try XCTUnwrap(paused.modeAction(for: target, externalOwner: false).request)
            XCTAssertEqual(action.confirmation, .grounded)
            XCTAssertTrue(action.title.contains("确认着地"))
            XCTAssertEqual(action.fields["mode"] as? String, target)
            XCTAssertEqual(Set(action.fields.keys), ["mode", "direct", "supported", "grounded"])
            for flag in ["direct", "supported", "grounded"] { XCTAssertEqual(action.fields[flag] as? Bool, true) }
        }
        let full = try XCTUnwrap(paused.modeAction(for: "full", externalOwner: false).request)
        XCTAssertEqual(full.confirmation, .suspended)
        XCTAssertTrue(full.title.contains("确认悬挂"))
        XCTAssertEqual(full.fields["supported"] as? Bool, true)
        XCTAssertNil(full.fields["grounded"])
        let regular = try status("upper", ["direct_modes": true, "low_level": false, "low_active": false,
                                           "fsm": 501, "mobile_ready": true])
        let noStanding = try XCTUnwrap(regular.modeAction(for: "mobile", externalOwner: false).request)
        XCTAssertEqual(noStanding.confirmation, .ordinary)
        XCTAssertEqual(Set(noStanding.fields.keys), ["mode", "direct"])
    }

    func testDirectModesRequireCurrentSessionAndSafetyConditions() throws {
        let defaults: [String: Any] = ["direct_modes": true, "standby_ready": true]
        func option(_ changes: [String: Any] = [:]) throws -> ManualModeAction {
            try status("upper", defaults.merging(changes) { _, new in new })
                .modeAction(for: "mobile", externalOwner: false)
        }
        let action = try option()
        XCTAssertNotNil(action.request)
        XCTAssertEqual(try option(["sample": 15]), action)
        for changes: [String: Any] in [["epoch": 7], ["runtime_id": 102], ["fsm": 4, "low_level": false],
                                      ["low_level": false, "mobile_ready": true, "fsm": 501]] {
            XCTAssertNotEqual(try option(changes), action)
        }
        for key in ["locked", "switching", "moving", "jogging", "deepseek_pending", "vla_enabled",
                    "vla_active", "vision_following", "head_follow", "model_positioning"] {
            XCTAssertNotNil(try option([key: true]).issue, key)
        }
        for key in ["direct_modes", "hardware_known", "standby_ready"] {
            XCTAssertNotNil(try option([key: false]).issue, key)
        }
        XCTAssertNotNil(try option(["reason": "vision_stop_emergency"]).issue)
        let noModes = try status("off")
        XCTAssertNil(noModes.modeAction(for: "upper", externalOwner: false).request)
        let regular = try status("mobile", defaults)
        XCTAssertEqual(regular.modeAction(for: "mobile", externalOwner: false), .current)
        for target in ["off", "unknown"] {
            XCTAssertNil(regular.modeAction(for: target, externalOwner: false).request)
        }
    }

    func testLegacyHeadsetTransferRequiresExplicitConsentAndOnlyAllowsUpperModes() throws {
        let flags: [String: Any] = [
            "direct_modes": true, "vision_owns_mode": true, "can_takeover_vision": true,
            "standby_ready": true
        ]
        for mode in ["upper", "mobile"] {
            let headset = try status(mode, flags)
            for target in ["upper", "mobile"] {
                let action = try XCTUnwrap(headset.modeAction(for: target, externalOwner: true).request)
                XCTAssertTrue(action.title.contains("接管"))
                XCTAssertEqual(action.fields["takeover"] as? Bool, true)
                XCTAssertEqual(action.fields["direct"] as? Bool, true)
                XCTAssertEqual(action.fields["mode"] as? String, target)
                XCTAssertEqual(action.fields["grounded"] as? Bool, mode == "upper" && target == "mobile" ? true : nil)
            }
            for target in ["full", "sport", "off"] {
                XCTAssertNil(headset.modeAction(for: target, externalOwner: true).request)
            }
            for changes: [String: Any] in [["vision_owns_mode": false], ["can_takeover_vision": false],
                                           ["can_takeover_vision": NSNull()], ["vision_following": true],
                                           ["moving": true], ["locked": true]] {
                let other = try status(mode, flags.merging(changes) { _, new in new })
                XCTAssertNil(other.modeAction(for: "upper", externalOwner: true).request)
            }
        }
        let legacy = try status("upper", ["direct_modes": true, "standby_ready": true])
        XCTAssertNil(legacy.modeAction(for: "mobile", externalOwner: true).request)
    }

    func testFourModeTransfersRequireAnExplicitTargetAndOperatorConfirmation() throws {
        let modes = ["upper", "mobile", "full", "sport"]
        let flags: [String: Any] = ["mode_control_v2": true, "direct_modes": true, "standby_ready": true]
        func check(_ s: ManualStatus) throws {
            let external = try XCTUnwrap(s.visionOwnsMode)
            XCTAssertEqual(s.modeControlV2, true)
            XCTAssertEqual(s.canTakeoverVision, external)
            for target in modes {
                let action = s.modeAction(for: target, externalOwner: external)
                if !external && target == s.mode {
                    XCTAssertEqual(action, .current)
                    continue
                }
                let request = try XCTUnwrap(action.request, "\(s.mode) → \(target)")
                XCTAssertEqual(request.fields["mode"] as? String, target)
                XCTAssertEqual(request.fields["direct"] as? Bool, true)
                XCTAssertEqual(request.fields["takeover"] as? Bool, external ? true : nil)
                XCTAssertEqual(request.title.contains("接管"), external)
                let grounding = s.lowLevel && ["mobile", "sport"].contains(target)
                let suspension = target == "full" || (s.lowLevel && target == "upper")
                XCTAssertEqual(request.confirmation, suspension ? .suspended : grounding ? .grounded : .ordinary)
                XCTAssertEqual(request.fields["supported"] as? Bool, suspension || grounding ? true : nil)
                XCTAssertEqual(request.fields["grounded"] as? Bool, grounding ? true : nil)
            }
            XCTAssertNil(s.modeAction(for: "off", externalOwner: external).request)
            XCTAssertEqual(s.exitRequest(ownsSession: !external) != nil, !external)
        }
        for source in modes {
            for external in [true, false] {
                var fields = flags
                fields["vision_owns_mode"] = external
                fields["can_takeover_vision"] = external
                try check(status(source, fields))
            }
        }
        // Optional replay of eight settled status objects from the PC2
        // offline fixture. No live endpoint, hardware, or credentials.
        if let file = ProcessInfo.processInfo.environment["G1_MANUAL_STATUS_FIXTURE"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            let states = try data.split(separator: 10).map { try ManualStatus.decode(Data($0)) }
            for external in [true, false] {
                XCTAssertEqual(Set(states.filter { $0.visionOwnsMode == external }.map(\.mode)), Set(modes))
            }
            try states.forEach(check)
        }
    }

    func testModeV2FailsClosedForUnreadyOrUnauthorisedSessions() throws {
        let flags: [String: Any] = ["mode_control_v2": true, "direct_modes": true, "standby_ready": true,
                                    "vision_owns_mode": true, "can_takeover_vision": true]
        for change: [String: Any] in [["vision_owns_mode": false], ["can_takeover_vision": false],
                                      ["mode_control_v2": false], ["ready": false], ["standby_ready": false],
                                      ["vision_following": true], ["finger_faults": [36], "vla_enabled": true],
                                      ["locked": true], ["moving": true], ["switching": true],
                                      ["model_positioning": true], ["head_follow": true]] {
            let s = try status("full", flags.merging(change) { _, value in value })
            XCTAssertNotNil(s.modeAction(for: "sport", externalOwner: true).issue)
        }
        let s = try status("full", flags)
        XCTAssertNotNil(s.modeAction(for: "full", externalOwner: false).issue)
        XCTAssertNil(s.exitRequest(ownsSession: true))
        let isolated = try status("full", flags.merging(["finger_faults": [36]]) { _, value in value })
        XCTAssertNotNil(isolated.modeAction(for: "mobile", externalOwner: true).request)
    }

    func testSmoothingPreservesLeaseButDisablesInputAndReleaseDropsLease() throws {
        let progress: [String: Any] = ["switching": true, "ready": false, "gait_reason": "handoff_smoothing",
                                      "mode_control_v2": true, "direct_modes": true]
        for mode in ["upper", "mobile", "full", "sport"] {
            let s = try status(mode, progress)
            XCTAssertTrue(s.inSession)
            XCTAssertTrue(s.smoothing)
            XCTAssertTrue(s.detail.contains("平滑"))
            XCTAssertFalse(s.canDriveBase)
            XCTAssertNotNil(s.manualVlaIssue)
            XCTAssertNil(s.exitRequest(ownsSession: true))
            XCTAssertNil(s.modeAction(for: "mobile", externalOwner: false).request)
            XCTAssertThrowsError(try status(mode, progress, writable: 15))
        }
        let released = try status("mobile", ["switching": true, "ready": false, "release_phase": "blend"])
        XCTAssertFalse(released.inSession)
        XCTAssertNil(released.exitRequest(ownsSession: true))
    }

    func testExitAndCancelBindToOwnerAndEntryStateEvenAtSameEpoch() throws {
        let pending = try status("off", ["mode_control_v2": true, "pending_mode": "mobile",
                                         "ready": false, "switching": true])
        let live = try status("mobile", ["mode_control_v2": true, "smooth_exit_supported": true])
        XCTAssertEqual(pending.epoch, live.epoch)
        for s in [pending, live] { XCTAssertNil(s.exitRequest(ownsSession: false)) }
        let cancel = try XCTUnwrap(pending.exitRequest(ownsSession: true))
        let exit = try XCTUnwrap(live.exitRequest(ownsSession: true))
        XCTAssertNotEqual(cancel, exit)
        XCTAssertEqual(cancel.fields["cancel_pending"] as? Bool, true)
        XCTAssertEqual(cancel.fields["mode"] as? String, "off")
        XCTAssertTrue(exit.returnArms)
        XCTAssertEqual(exit.fields as? [String: String], ["mode": "off"])
        for flag in ["vision_owns_mode", "vision_following", "moving", "deepseek_pending", "jogging",
                     "vla_enabled", "model_positioning", "locked"] {
            XCTAssertNil(try status("mobile", [flag: true]).exitRequest(ownsSession: true))
        }
        let old = try status("off", ["pending_mode": "mobile", "ready": false, "switching": true])
        XCTAssertEqual(old.exitRequest(ownsSession: true)?.fields as? [String: String], ["mode": "off"])
    }

    func testHandoffProgressAndRejectionAreVisible() throws {
        let pending = try status("off", ["pending_mode": "mobile", "switching": true,
                                         "ready": false, "gait_reason": "hold_settling"])
        XCTAssertTrue(pending.detail.contains("重力"))
        let failed = try status("off", ["reason": "hold_unsettled"])
        XCTAssertTrue(failed.detail.contains("关节偏差"))
        XCTAssertTrue(ManualStatus.explain("recording_busy").contains("录制"))
        XCTAssertTrue(try status("off", ["reason": "handoff_interrupted"]).detail.contains("对齐已中断"))
        XCTAssertTrue(try status("off", ["locked": true, "reason": "handoff_tracking_error"]).detail.contains("偏差超限"))
    }

    func testDeepSeekRequiresIdleGaitAndOneBoundedInstruction() throws {
        func command(_ text: String = " 前进 10 厘米 ", _ travel: Double = 0.2,
                     speed: Double = 0.12, turn: Double = 15) -> DeepSeekCommand {
            DeepSeekCommand(instruction: text, speed: .init(linear: speed, turn: turn), maxTravel: travel)
        }
        for mode in ["upper", "full", "off"] {
            XCTAssertNil(command().fields(for: try status(mode)))
        }
        for mode in ["mobile", "sport"] {
            let s = try status(mode)
            let fields = try XCTUnwrap(command().fields(for: s))
            XCTAssertEqual(Set(fields.keys), ["instruction", "max_travel_m", "speed_m_s", "turn_deg_s"])
            XCTAssertEqual(fields["instruction"] as? String, "前进 10 厘米")
            XCTAssertEqual(fields["max_travel_m"] as? Double, 0.2)
            XCTAssertEqual(fields["speed_m_s"] as? Double, 0.12)
            XCTAssertEqual(fields["turn_deg_s"] as? Double, 15)
            for invalid in [command(" "), command("move\nstop"), command(String(repeating: "左", count: 171)),
                            command("a", 0.04), command("a", 1.01), command("a", .nan),
                            command(speed: 0.31), command(speed: .infinity), command(turn: 36)] {
                XCTAssertNil(invalid.fields(for: s))
            }
            for changes: [String: Any] in [["deepseek_available": false], ["deepseek_pending": true],
                                           ["deepseek_state": "moving"], ["moving": true],
                                           ["max_speed_m_s": 0.10], ["max_turn_deg_s": 12],
                                           ["head_follow": true], ["locked": true]] {
                XCTAssertNil(command().fields(for: try status(mode, changes)))
            }
            XCTAssertFalse(try status(mode, ["deepseek_pending": true]).canDriveBase)
        }
        XCTAssertTrue(ManualHTTPServer.isCommand("/v1/manual/deepseek"))
        XCTAssertTrue(ManualHTTPServer.isCommand("/v1/manual/estop"))
        XCTAssertFalse(ManualHTTPServer.isCommand("/v1/manual/deepseek?key=value"))
        XCTAssertFalse(ManualHTTPServer.isCommand("/v1/manual/deepseek/execute"))
    }

    func testManualTargetPreservesOwnerIdentifiersAndOrderedArmAngles() throws {
        let link = RobotLink(port: 1, token: "synthetic")
        defer { link.close() }
        let payload: [String: Any] = ["runtime_id": 101, "client": String(repeating: "a", count: 32),
                                      "epoch": 11, "sample": 120, "seq": 34,
                                      "q": (0..<14).map { Double($0) / 100 }]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let path = "/v1/manual/target"
        XCTAssertTrue(ManualHTTPServer.isCommand(path))
        let request = try link.makeManualRequest(path, body: body)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:1/v1/manual/target")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        for invalid in ["/v1/api/target", path + "/", path + "?seq=42"] {
            XCTAssertFalse(ManualHTTPServer.isCommand(invalid))
            XCTAssertThrowsError(try link.makeManualRequest(invalid, body: body))
        }
    }

    func testLoopbackRequestCannotIncreaseMacLimits() throws {
        let limits = ManualDriveLimits(linear: 0.15, turn: 17, travel: 0.2)
        var fields: [String: Any] = ["speed_m_s": 0.15, "turn_deg_s": 17, "max_travel_m": 0.20,
                                     "sample": 9_007_199_254_740_991, "instruction": "左转 15 度"]
        let wire = try JSONSerialization.data(withJSONObject: fields)
        let checked = try XCTUnwrap(limits.checkedRequest(wire))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: checked) as? [String: Any])
        XCTAssertEqual(reply["sample"] as? Int, 9_007_199_254_740_991)
        XCTAssertEqual(reply["instruction"] as? String, "左转 15 度")
        for (key, value) in [("speed_m_s", 0.16), ("turn_deg_s", 18.0), ("max_travel_m", 0.21)] {
            var excess = fields
            excess[key] = value
            XCTAssertNil(limits.checkedRequest(try JSONSerialization.data(withJSONObject: excess)))
        }
        fields.removeValue(forKey: "max_travel_m")
        XCTAssertNil(limits.checkedRequest(try JSONSerialization.data(withJSONObject: fields)))
    }

    @MainActor func testHeadFollowIsVisibleAndStopClearsItOffline() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var s = Snapshot.preview
        s.mode = .manual
        s.visionFollowing = true
        for mode in ["upper", "mobile", "full"] {
            s.manualMode = mode
            XCTAssertNoThrow(try Snapshot.decode(encoder.encode(s)))
        }
        s.headFollow = true
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(s)))
        s.manualMode = "mobile"
        let checked = try Snapshot.decode(encoder.encode(s))
        XCTAssertEqual(TelemetryPanel.visionStatus(checked).label, "跟随移动")
        XCTAssertTrue(checked.authorityHint.contains("急停"))
        let command = try status("mobile", ["vision_following": true, "head_follow": true])
        XCTAssertFalse(command.canDriveBase)
        XCTAssertFalse(command.canRequestDeepSeek)
        let console = Console()
        console.showFixture(checked)
        console.stop()
        XCTAssertEqual(console.snapshot?.headFollow, false)
        XCTAssertEqual(console.snapshot?.visionFollowing, false)
        XCTAssertEqual(console.snapshot?.locked, true)
    }
}
