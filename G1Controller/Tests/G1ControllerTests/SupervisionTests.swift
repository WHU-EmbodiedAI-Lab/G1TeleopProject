import XCTest
@testable import G1Controller

// Only synthetic, in-memory responses. Probe every request, including recording.
private actor MonitorProbe: BridgeSession {
    private var state: Snapshot
    private(set) var routes = [String]()
    private var slowFirstRead: Bool
    enum StopScenario { case delivered, lostRequest, lostReply, resumed, replaced }
    private var firstStop: StopScenario
    private var statusFailures = 0

    init(slowFirstRead: Bool = false, firstStop: StopScenario = .delivered,
         modify: (inout Snapshot) -> Void = { _ in }) {
        var s = Snapshot.preview
        s.simulation = false
        s.runtimeId = 101
        modify(&s)
        self.state = s
        self.slowFirstRead = slowFirstRead
        self.firstStop = firstStop
    }
    nonisolated func close() {}
    func failReads(_ count: Int) { statusFailures = count }
    func resume() {
        state.epoch += 1
        state.reason = "vision_resume"
        state.mode = .vision
        state.locked = false
    }
    func send(_ action: MacRequest) async throws -> Snapshot {
        routes.append(action.route)
        switch action {
        case .status, .sample:
            XCTAssertNil(action.body)
            if statusFailures > 0 {
                statusFailures -= 1
                throw URLError(.timedOut)
            }
            if slowFirstRead {
                slowFirstRead = false
                let previous = state
                try await Task.sleep(for:.milliseconds(340))
                return previous
            }
        case .stop:
            XCTAssertTrue(action.body?.isEmpty == true)
            let scenario = firstStop
            firstStop = .delivered
            if scenario == .lostRequest { throw URLError(.timedOut) }
            state.mode = .stopped
            state.locked = true
            state.reason = "mac_stop"
            state.epoch += 1
            state.visionFollowing = false
            state.apiOnline = false
            state.returning = false
            state.holdConfirmed = false
            if scenario == .resumed || scenario == .replaced { resume() }
            if scenario == .replaced {
                state.runtimeId = 102
                state.reason = "startup"
            }
            if scenario != .delivered { throw URLError(.timedOut) }
        case .serviceRestart:
            XCTFail("Monitoring and stop delivery must never restart automatically")
            throw LinkError.invalid
        case .resume:
            XCTFail("Monitoring and stop delivery must never resume automatically")
            throw LinkError.invalid
        case .activate:
            XCTAssertTrue(action.body?.isEmpty == true)
            state.runtimeReady = true
            state.holdConfirmed = true
        case .apiTarget:
            XCTAssertNotNil(action.body)
        case .apiMove:
            XCTAssertNotNil(action.body)
        }
        return state
    }
}

final class MonitoringTests: XCTestCase {
    @MainActor private func waitUntil(_ check: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await check() { return }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTFail("Expected monitor state was not reached")
    }

    func testOnlyTwoEndpoints() {
        for action in [MacRequest.status, .sample] {
            XCTAssertEqual(action.route, "status")
            XCTAssertNil(action.body)
        }
        XCTAssertEqual(MacRequest.stop.route, "mac/stop")
        XCTAssertTrue(MacRequest.stop.body?.isEmpty == true)
    }

    @MainActor func testWrongServiceRejectedWithoutTakingOver() async throws {
        let c = Console(), probe = MonitorProbe { $0.simulation = true }
        c.beginSession(probe)
        try await waitUntil { !c.monitoring }
        XCTAssertTrue(c.issue?.contains("类型") == true)
        let routes = await probe.routes
        XCTAssertEqual(routes, ["status"])
    }

    @MainActor func testIndependentVisionUnaffectedByConnectionAndRecording() async throws {
        for (follow, returning) in [(false, false), (true, false), (false, true)] {
            let c = Console(), probe = MonitorProbe {
                $0.visionFollowing = follow
                $0.returning = returning
                $0.holdConfirmed = false
            }
            c.beginSession(probe)
            try await waitUntil { c.online }
            XCTAssertEqual(c.roleTitle, "已连接")
            XCTAssertTrue(c.roleHint.contains("独立"))
            let sample = try await c.readForRecording()
            XCTAssertEqual(sample.epoch, Snapshot.preview.epoch)
            XCTAssertEqual(sample.visionFollowing, follow)
            XCTAssertEqual(sample.isReturning, returning)
            XCTAssertFalse(sample.macOnline)
            XCTAssertFalse(c.requiresExitConfirmation)
            try await waitUntil { await probe.routes.count >= 3 }
            c.disconnect()
            XCTAssertFalse(c.showDisconnect || c.monitoring)
            let routes = await probe.routes
            XCTAssertTrue(routes.allSatisfy { $0 == "status" })
        }
    }

    @MainActor func testLegacyControllerOrOtherMacDoesNotBlockTelemetryAndStop() async throws {
        for occupied in [true, false] {
            let c = Console(), probe = MonitorProbe {
                $0.macStopOnly = nil
                $0.visionIndependent = nil
                $0.supervisionRequired = occupied ? true : nil
                $0.macOnline = occupied
                $0.mode = occupied ? .api : .hold
                $0.apiOnline = occupied
            }
            c.beginSession(probe)
            try await waitUntil { c.online }
            XCTAssertFalse(c.requiresExitConfirmation)
            XCTAssertEqual(c.snapshot?.apiOnline, occupied)
            c.stop()
            try await waitUntil { c.snapshot?.locked == true && !c.awaitingStop }
            XCTAssertEqual(c.snapshot?.reason, "mac_stop")
            XCTAssertEqual(c.armActivity, "等待持位反馈")
            c.disconnect()
            let changes = await probe.routes.filter { $0 != "status" }
            XCTAssertEqual(changes, ["mac/stop"])
        }
    }

    @MainActor func testReconnectNeverClearsStop() async throws {
        let c = Console(), probe = MonitorProbe()
        c.beginSession(probe)
        try await waitUntil { c.online }
        c.stop()
        try await waitUntil { c.snapshot?.locked == true }
        let stopped = c.snapshot
        c.disconnect()
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.online }
        XCTAssertEqual(c.snapshot, stopped)
        let changes = await probe.routes.filter { $0 != "status" }
        XCTAssertEqual(changes, ["mac/stop"])
    }

    @MainActor func testLostStopRequestRetriesUntilConfirmedAndDismissesPendingDisconnect() async throws {
        let c = Console(), probe = MonitorProbe(firstStop: .lostRequest) {
            $0.returning = true
            $0.holdConfirmed = false
        }
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.online }
        c.stop()
        c.stop()
        XCTAssertTrue(c.requiresExitConfirmation)
        c.disconnect()
        XCTAssertTrue(c.showDisconnect)
        try await waitUntil { !c.online && c.awaitingStop }
        XCTAssertTrue(c.monitoring)
        try await waitUntil { c.snapshot?.locked == true && !c.awaitingStop }
        XCTAssertFalse(c.requiresExitConfirmation || c.showDisconnect)
        XCTAssertEqual(c.snapshot?.isReturning, false)
        let changes = await probe.routes.filter { $0 != "status" }
        XCTAssertEqual(changes, ["mac/stop", "mac/stop"])
    }

    @MainActor func testLostReceiptIsReadBackBeforeAnyRetry() async throws {
        for scenario in [MonitorProbe.StopScenario.lostReply, .resumed, .replaced] {
            let c = Console(), probe = MonitorProbe(firstStop: scenario)
            c.beginSession(probe)
            try await waitUntil { c.online }
            c.stop()
            try await waitUntil { c.online && !c.awaitingStop }
            XCTAssertEqual(c.snapshot?.locked, scenario == .lostReply)
            if scenario == .lostReply {
                XCTAssertNil(c.issue)
            } else {
                XCTAssertTrue(c.issue?.contains("原急停未确认") == true)
            }
            c.disconnect()
            let writes = await probe.routes.filter { $0 != "status" }
            XCTAssertEqual(writes, ["mac/stop"])
        }
    }

    @MainActor func testManualRecoveryAfterConfirmedStopContinuesStatusReads() async throws {
        let c = Console(), probe = MonitorProbe()
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.online }
        c.stop()
        try await waitUntil { c.snapshot?.locked == true && !c.awaitingStop }
        await probe.resume()
        try await waitUntil { c.snapshot?.reason == "vision_resume" }
        XCTAssertFalse(c.awaitingStop || c.requiresExitConfirmation)
        XCTAssertEqual(c.snapshot?.mode, .vision)
        XCTAssertEqual(c.snapshot?.visionFollowing, false)
        XCTAssertTrue(c.events.contains { $0.text.contains("Vision Pro 已恢复待命") })
        XCTAssertTrue(c.online)
        XCTAssertNil(c.issue)
        let writes = await probe.routes.filter { $0 != "status" }
        XCTAssertEqual(writes, ["mac/stop"])
    }

    @MainActor func testStopAvailableThroughTelemetryInterruption() async throws {
        let c = Console(), probe = MonitorProbe()
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.online }
        await probe.failReads(1)
        try await waitUntil { !c.online && c.monitoring }
        XCTAssertEqual(c.roleTitle, "连接中断")
        c.stop()
        try await waitUntil { c.snapshot?.locked == true }
        XCTAssertNil(c.issue)
        XCTAssertEqual(c.snapshot?.reason, "mac_stop")
    }

    @MainActor func testDelayedInitialStatusCannotOverwriteStop() async throws {
        let c = Console(), probe = MonitorProbe(slowFirstRead:true) {
            $0.visionFollowing = true
        }
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { await probe.routes == ["status"] }
        XCTAssertFalse(c.online)
        c.stop()
        try await waitUntil { c.snapshot?.locked == true }
        try await Task.sleep(for:.milliseconds(420))
        XCTAssertEqual(c.snapshot?.mode, .stopped)
        XCTAssertEqual(c.snapshot?.visionFollowing, false)
        XCTAssertFalse(c.events.contains { $0.text.contains("Vision Pro（") })
        let changes = await probe.routes.filter { $0 != "status" }
        XCTAssertEqual(changes, ["mac/stop"])
    }
}
