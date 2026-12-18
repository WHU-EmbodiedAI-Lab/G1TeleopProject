import XCTest
@testable import G1Controller

private func readyState() -> Snapshot {
    var state = Snapshot.preview
    state.simulation = false
    state.runtimeId = 101
    state.apiAvailable = true
    state.holdErrorLimitRad = 0.06
    state.holdSpeedLimitRadS = 0.15
    return state
}

private actor PreflightBridge: BridgeSession {
    nonisolated func close() {}
    var current = readyState()
    let next: Snapshot
    private(set) var checks = 0

    init(_ next: Snapshot) { self.next = next }
    func send(_ request: MacRequest) async throws -> Snapshot {
        switch request {
        case .status: return current
        case .sample:
            checks += 1
            // Simulate a response that still arrives after cancellation.
            try? await Task.sleep(for: .milliseconds(80))
            return next
        case .stop:
            current.locked = true
            current.mode = .stopped
            current.reason = "mac_stop"
            return current
        default: XCTFail("Unexpected control request"); throw LinkError.invalid
        }
    }
}

final class VlaReadinessTests: XCTestCase {
    func testJointFieldsAndHoldFailures() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(readyState())) as? [String: Any])
        wire["hold_confirmed"] = false
        wire["hold_error_joint"] = "left_shoulder_pitch_joint"
        wire["hold_error_rad"] = 0.072720289
        wire["hold_error_limit_rad"] = 0.06
        wire["hold_speed_rad_s"] = 0.18437
        wire["hold_speed_limit_rad_s"] = 0.15
        wire["hold_speed_joint"] = "right_wrist_roll_joint"
        wire["activation_pending"] = false
        wire["moving"] = false
        let state = try Snapshot.decode(JSONSerialization.data(withJSONObject: wire))
        let issue = try XCTUnwrap(state.vlaStartIssue(age: 0))
        for part in ["左肩俯仰", "0.0727", "0.0600", "右腕滚转", "0.1844", "0.1500"] {
            XCTAssertTrue(issue.contains(part), issue)
        }
        XCTAssertEqual(state.moving, false)
        XCTAssertEqual(state.activationPending, false)
        wire["hold_speed_rad_s"] = -0.1
        XCTAssertThrowsError(try Snapshot.decode(JSONSerialization.data(withJSONObject: wire)))
    }

    func testBothArmsMustBeIdleAndReady() {
        let original = readyState()
        XCTAssertNil(original.vlaStartIssue(age: 0.2))
        XCTAssertNotNil(original.vlaStartIssue(age: 0.91))
        let changes: [(inout Snapshot) -> Void] = [
            { $0.moving = true }, { $0.reason = "api_move" }, { $0.activationPending = true },
            { $0.apiOnline = true }, { $0.apiAvailable = nil }, { $0.apiAvailable = false },
            { $0.locked = true }, { $0.visionFollowing = true }, { $0.returning = true },
            { $0.holdConfirmed = false }, { $0.runtimeId = nil }, { $0.simulation = true },
            { $0.runtimeId = 1 << 53 }, { $0.epoch = 0 }, { $0.epoch = 1 << 53 },
            { $0.runtimeReady = false }, { $0.active = false }, { $0.ready = false },
            { $0.fatal = true }, { $0.restartPending = true }, { $0.feedbackAgeMs = 150 },
            { $0.holdErrorRad = 0.07 }, { $0.holdSpeedRadS = 0.16 }
        ]
        for change in changes {
            var state = original
            change(&state)
            XCTAssertNotNil(state.vlaStartIssue(age: 0.02))
        }
    }

    func testFullRemoteRejectionIsNotTruncatedOrMisattributed() throws {
        var output = RobotTunnel.Output()
        let line = #"{"accepted":false,"backend":"libtorch","device":"cuda","mode":"execute","side":"right","error":"target_too_far","first_step_rad":0.31,"first_step_limit_rad":0.40,"step":12,"selected_delta_rad":0.457,"selected_joint":"right_elbow_joint","limit_rad":0.4}"#
        let bytes = "G1-MAC/1 " + String(repeating: "a", count: 48) + "\nN17-LOG " + line + "\n"
        var received: String?
        for byte in bytes.utf8 {
            if case .n17Log(let value) = try output.push(byte) { received = value }
        }
        XCTAssertEqual(received, line)
        let issue = try XCTUnwrap(VlaResponse.failure(line, state: nil))
        XCTAssertTrue(issue.contains("第13步右肘关节"))
        XCTAssertTrue(issue.contains("0.4570"))
        XCTAssertFalse(issue.contains("首步"))
        XCTAssertTrue(VlaResponse.failure(#"{"accepted":false,"error":"invalid_finger"}"#, state:nil)?.contains("标定") == true)
        XCTAssertNil(VlaResponse.failure(#"{"accepted":true,"error":null}"#, state:nil))
    }

    func testRemoteTimingAtLogBoundaryAndAfterOversizedRecord() throws {
        let timing = #"{"backend":"libtorch","device":"cuda","accepted":true,"model_ms":415.1,"cycle_ms":436.7,"age_ms":452,"extra":""}"#
        let padding = String(repeating: "x", count: RobotTunnel.n17LogLimit - timing.utf8.count)
        let line = timing.replacingOccurrences(of: "\"\"", with: "\"\(padding)\"")
        XCTAssertEqual(line.utf8.count, RobotTunnel.n17LogLimit)
        let skipped = #"{"event":"expired_prediction_discarded","model_ms":801,"cycle_ms":825,"age_ms":846}"#
        let bytes = "G1-MAC/1 " + String(repeating: "a", count: 48) +
            "\nN17-LOG " + line + "\nN17-LOG " + line + "x\nN17-LOG " + skipped + "\n"
        var output = RobotTunnel.Output()
        var records = [String]()
        for byte in bytes.utf8 {
            if case .n17Log(let value) = try output.push(byte) { records.append(value) }
        }
        XCTAssertEqual(records, [line, skipped])
        XCTAssertEqual(VlaResponse.timing(line), "推理 415 ms · 整轮 437 ms · 观测延迟 452 ms")
        XCTAssertEqual(VlaResponse.timing(skipped), "推理 801 ms · 整轮 825 ms · 观测延迟 846 ms · 已跳过过期预测，继续取样")
        XCTAssertNil(VlaResponse.failure(skipped, state: nil))
        XCTAssertEqual(VlaResponse.timing(#"{"device":"mps","model_ms":452,"cycle_ms":483}"#),
                       "推理 452 ms · 整轮 483 ms")
        XCTAssertNil(VlaResponse.timing(#"{"model_ms":true,"cycle_ms":201}"#))
        XCTAssertNil(VlaResponse.timing(#"{"model_ms":123,"cycle_ms":201,"age_ms":-1}"#))
        XCTAssertNil(VlaResponse.timing("not a receipt"))
    }

    func testJetsonLauncherReportsSpecificStartupFailures() throws {
        for (code, expected) in [("inference_busy", "已有推理任务"),
                                  ("insufficient_memory", "8 GiB"),
                                  ("supervisor_unavailable", "断线保护"),
                                  ("model_unavailable", "部署文件")] {
            let line = #"{"backend":"libtorch","device":"cuda","accepted":false,"error":"\#(code)"}"#
            let message = try XCTUnwrap(VlaResponse.failure(line, state: nil))
            XCTAssertTrue(message.contains(expected), message)
            XCTAssertNil(VlaResponse.timing(line))
        }
    }

    func testRemoteScriptBindsLaunchToCheckedEpochAndRuntime() throws {
        let fixture = #"""
        import re,sys
        calls=[]
        notices=[]
        def emit(line): notices.append(line)
        class subprocess:
            PIPE,DEVNULL,STDOUT=1,2,3
            @staticmethod
            def Popen(cmd,**kw):
                calls.append(cmd)
                raise OSError()
        for params in ("right","right 0 10","left 1 0","right 1 2 extra","left +1 2",
                       "left 9007199254740992 1","left 1 9007199254740992","right 1 2\n"):
            n17_start(params)
            assert notices.pop()==b"N17-PROC invalid"
        assert not calls
        n17_start("right 9007199254740991 42")
        n17_start("left 1 9007199254740991")
        runner="/home/unitree/.local/share/g1-stage-c/jetson-current/run"
        assert calls==[[runner,"execute","right","9007199254740991","42"],
                       [runner,"execute","left","1","9007199254740991"]]
        assert notices==[b"N17-PROC launch-failed"]*2
        notices.clear()
        logs=N17Logs()
        line=b"x"*N17_LOG_LIMIT
        logs.feed(line[:4050])
        assert not notices
        logs.feed(line[4050:]+b"\n"+line)
        logs.feed(b"x\nok\n")
        assert notices==[b"N17-LOG "+line,b"N17-LOG log_record_too_long",b"N17-LOG ok"]
        notices.clear()
        class Child:
            terminated=False
            def terminate(self): self.terminated=True
            def wait(self,timeout): assert self.terminated and timeout==1
        child=Child()
        def spawn(cmd,**kwargs):
            assert cmd==[runner,"execute","right","1","101"]
            assert kwargs.get("start_new_session") and not kwargs.get("shell")
            return child
        subprocess.Popen=staticmethod(spawn)
        n17_start("right 1 101")
        n17[1].feed(b"partial")
        n17_stop()
        n17_stop()
        assert child.terminated and n17 is None
        assert notices==[b"N17-PROC right",b"N17-PROC stopped"]
        """#
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-I", "-S", "-c", RobotTunnel.visionObserver + "\n" + fixture]
        child.standardInput = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
    }

    @MainActor func testStartRechecksOnceAndCannotOutliveStopOrConnection() async throws {
        let savedTarget = UserDefaults.standard.string(forKey: "vlaTarget")
        defer { UserDefaults.standard.set(savedTarget, forKey: "vlaTarget") }
        for scenario in ["stop", "disconnect", "emergency", "newEpoch", "newRuntime", "loss", "ok"] {
            var fresh = readyState()
            if scenario == "loss" { fresh.holdConfirmed = false }
            if scenario == "newEpoch" { fresh.epoch += 1 }
            if scenario == "newRuntime" { fresh.runtimeId = 102 }
            let bridge = PreflightBridge(fresh)
            let console = Console()
            console.vlaTarget = .robot
            // Replace the entire SSH invocation. No real credentials or executor.
            let tunnel = RobotTunnel { process in
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", #"printf 'G1-MAC/1 %040d\n' 0; while read cmd; do printf 'N17-LOG %s\n' "$cmd"; done"#]
                process.environment = ["PATH": "/bin:/usr/bin"]
                try process.run()
            }
            var commands = [String]()
            tunnel.onN17Log = { commands.append($0) }
            _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
            console.beginSession(bridge, commandTunnel: tunnel)
            defer { console.endSession() }
            for _ in 0..<100 where !console.online { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNil(console.vlaStartIssue)
            console.startN17()
            console.startN17()
            for _ in 0..<100 where await bridge.checks == 0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(console.vlaStarting)
            switch scenario {
            case "stop": console.stopN17()
            case "disconnect": console.endSession()
            case "emergency": console.stop()
            default: break
            }
            try await Task.sleep(for: .milliseconds(150))
            let checks = await bridge.checks
            XCTAssertEqual(checks, 1)
            XCTAssertFalse(console.vlaStarting)
            XCTAssertEqual(console.n17Running, scenario == "ok", scenario)
            if scenario == "ok" {
                console.stop()
                for _ in 0..<100 where commands.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(commands.prefix(2), ["N17-START right 1 101", "N17-STOP"])
            } else {
                XCTAssertTrue(commands.isEmpty, scenario)
            }
        }
    }
}
