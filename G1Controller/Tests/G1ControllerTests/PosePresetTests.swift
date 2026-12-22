import XCTest
@testable import G1Controller

// In-memory monitor and API endpoints. No URLSession, SSH, credentials or hardware.
private actor PoseBridge: BridgeSession {
    enum Scenario { case normal, delay, epoch, runtime, hold, missingHands, oldService, pending, pendingAtCheck }
    let scenario: Scenario
    private var state: Snapshot
    private(set) var checks = 0
    private(set) var moves = [PosePreset]()

    init(_ scenario: Scenario = .normal) {
        self.scenario = scenario
        var initial = Snapshot.preview
        initial.simulation = false
        initial.runtimeId = 101
        initial.apiAvailable = true
        initial.modelResetPending = scenario == .pending
        self.state = initial
    }
    nonisolated func close() {}
    func finish(_ reason: String) {
        state.moving = false
        state.reason = reason
        state.holdConfirmed = true
        state.apiOnline = false
        if reason != "api_move_done" { state.movePreset = nil }
        else if state.movePreset == "model" { state.modelResetPending = false }
    }
    func send(_ action: MacRequest) async throws -> Snapshot {
        switch action {
        case .status: return state
        case .stop:
            state.locked = true
            state.mode = .stopped
            state.reason = "mac_stop"
            state.movePreset = nil
            state.epoch += 1
            return state
        case .sample:
            checks += 1
            var checked = state
            checked.sample = 12
            switch scenario {
            case .delay: try? await Task.sleep(for: .milliseconds(200))
            case .epoch: checked.epoch += 1
            case .runtime: checked.runtimeId = 102
            case .hold: checked.holdConfirmed = false
            case .pendingAtCheck: checked.modelResetPending = true
            default: break
            }
            return checked
        case .apiMove(let epoch, let sample, .preset(let preset)):
            XCTAssertEqual(epoch, state.epoch)
            XCTAssertEqual(sample, 12, "Use the sample taken after operator confirmation")
            moves.append(preset)
            if scenario == .missingHands { throw LinkError.refused("hand_feedback_expired") }
            if scenario == .oldService { throw LinkError.refused("invalid_fields") }
            state.epoch += 1
            state.reason = "api_move"
            state.mode = .api
            state.moving = true
            state.apiOnline = true
            state.holdConfirmed = false
            state.movePreset = preset.rawValue
            if preset == .model { state.modelResetPending = true }
            return state
        default:
            XCTFail("Unexpected command or a raw-joints fallback")
            throw LinkError.invalid
        }
    }
}

final class PosePresetTests: XCTestCase {
    @MainActor private func wait(_ ready: () async -> Bool) async throws {
        for _ in 0..<160 {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for pose feedback")
    }

    @MainActor private func connected(_ bridge: PoseBridge) async throws -> Console {
        let task = VlaTask.defaults(for: .right, target: .robot)
        let app = Console(taskCatalog: .init(tasks: [task], selectedID: task.id))
        let tunnel = RobotTunnel { _ in XCTFail("No external connections") }
        app.beginSession(bridge, commandTunnel: tunnel, poseAPI: bridge)
        try await wait { app.online }
        return app
    }

    func testExclusivePresetAndJointPayloads() throws {
        for pose in PosePreset.allCases {
            let request = MacRequest.apiMove(epoch: 7, sample: 11, target: .preset(pose))
            XCTAssertEqual(request.route, "api/move")
            let body = try XCTUnwrap(request.body)
            XCTAssertEqual(Set(body.keys), ["epoch", "sample", "preset"])
            XCTAssertEqual(body["preset"] as? String, pose == .model ? "model" : "sides")
            XCTAssertEqual(body["sample"] as? Int, 11)
            XCTAssertEqual(body["epoch"] as? Int, 7)
        }
        let legacy = MacRequest.apiMove(epoch: 7, sample: 11, q: Array(repeating: 0, count: 14))
        XCTAssertEqual(Set(try XCTUnwrap(legacy.body).keys), ["epoch", "sample", "q"])
    }

    @MainActor func testIncompleteResetAllowsBothPresetsButBlocksVLAUntilConfirmed() async throws {
        let bridge = PoseBridge(.pending)
        let app = try await connected(bridge)
        defer { app.endSession() }
        XCTAssertTrue(app.canRequestPose)
        XCTAssertNotNil(app.launchIssue)
        for preset in [PosePreset.sides, .model] {
            app.requestPose(preset)
            app.confirmPose(preset)
            try await wait { app.snapshot?.moving == true }
            await bridge.finish("api_move_done")
            try await wait { app.snapshot?.completedPose != nil }
            XCTAssertEqual(app.launchIssue == nil, preset == .model)
        }
    }

    @MainActor func testPendingResetDetectedOnLastReadBlocksLaunch() async throws {
        let bridge = PoseBridge(.pendingAtCheck)
        let app = try await connected(bridge)
        defer { app.endSession() }
        XCTAssertNil(app.launchIssue)
        app.startN17()
        try await wait { app.vlaPhase != .checking }
        XCTAssertTrue(app.vlaIssue?.contains("未完成") == true)
        XCTAssertFalse(app.vlaBusy)
    }

    @MainActor func testExplicitConfirmationAndSeparateCompletions() async throws {
        for preset in PosePreset.allCases {
            let bridge = PoseBridge()
            let app = try await connected(bridge)
            defer { app.endSession() }
            app.confirmPose(preset)
            app.requestPose(preset)
            XCTAssertNotNil(app.launchIssue)
            app.confirmPose(preset == .model ? .sides : .model)
            app.cancelPoseConfirmation()
            app.confirmPose(preset)
            let initial = await bridge.checks
            XCTAssertEqual(initial, 0)
            app.requestPose(preset)
            app.confirmPose(preset)
            app.confirmPose(preset)
            try await wait { app.snapshot?.moving == true }
            XCTAssertFalse(app.canRequestPose)
            XCTAssertNil(app.snapshot?.completedPose)
            await bridge.finish("api_move_done")
            try await wait { app.snapshot?.completedPose != nil }
            let moves = await bridge.moves
            XCTAssertEqual(moves, [preset])
            let completion = try XCTUnwrap(app.snapshot?.completedPose)
            XCTAssertTrue(completion.contains(preset == .model ? "双手已复位" : "电机仍在持位"))
            XCTAssertTrue(app.canRequestPose)
        }
    }

    @MainActor func testStopOrChangedFeedbackCancelsTheMove() async throws {
        for scenario in [PoseBridge.Scenario.epoch, .runtime, .hold, .delay] {
            let bridge = PoseBridge(scenario)
            let app = try await connected(bridge)
            defer { app.endSession() }
            app.requestPose(.model)
            app.confirmPose(.model)
            if scenario == .delay {
                try await wait { await bridge.checks > 0 }
                app.stop()
                try await wait { app.snapshot?.locked == true }
            }
            try await wait { !app.poseMoving }
            let moves = await bridge.moves
            XCTAssertTrue(moves.isEmpty)
        }
    }

    @MainActor func testHandFailureAndLegacyServiceNeverFallBackToRawArms() async throws {
        for scenario in [PoseBridge.Scenario.missingHands, .oldService, .normal] {
            let bridge = PoseBridge(scenario)
            let app = try await connected(bridge)
            defer { app.endSession() }
            app.requestPose(.model)
            app.confirmPose(.model)
            if scenario == .normal {
                try await wait { app.snapshot?.moving == true }
                await bridge.finish("hand_reset_timeout")
            }
            try await wait { app.poseIssue != nil }
            let moves = await bridge.moves
            XCTAssertEqual(moves, [.model])
            XCTAssertNil(app.snapshot?.completedPose)
            XCTAssertTrue(app.poseIssue?.contains(scenario == .oldService ? "机载服务" : "手") == true)
        }
    }
}
