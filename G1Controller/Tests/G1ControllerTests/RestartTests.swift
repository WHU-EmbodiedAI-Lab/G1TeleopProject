import XCTest
@testable import G1Controller

// Simulate both externally initiated restarts and an explicit operator action.
private actor RestartProbe: BridgeSession {
    private var state: Snapshot
    private(set) var routes = [String]()
    enum Reply { case accepted, lost, delayed, rejected }
    private let reply: Reply
    private var delayed: CheckedContinuation<Snapshot, Never>?
    private var ack: Snapshot?
    private(set) var tickets: [Int] = []
    private var offline = false

    init(reply: Reply = .accepted, configure: (inout Snapshot) -> Void = { _ in }) {
        self.reply = reply
        var s = Snapshot.preview
        s.simulation = false
        s.active = false
        s.runtimeReady = false
        s.holdConfirmed = false
        s.restartPending = false
        s.runtimeId = 7
        s.serviceRestartMs = 5401
        s.activationPending = false
        s.baseMoving = false
        s.moving = false
        configure(&s)
        state = s
    }
    nonisolated func close() {}

    func update(_ modify: (inout Snapshot) -> Void) { modify(&state) }
    func setOffline(_ offline: Bool) { self.offline = offline }
    func deliverLateReply() {
        if let ack { delayed?.resume(returning: ack) }
        delayed = nil
    }

    func pending() {
        state.epoch += 1
        state.locked = true
        state.mode = .stopped
        state.reason = "restart_pending"
        state.restartPending = true
    }

    func replace(maintenance: Bool) {
        state.runtimeId = 8
        state.epoch += 1
        state.mode = maintenance ? .stopped : .vision
        state.locked = maintenance
        state.reason = maintenance ? "maintenance_lock" : "startup"
        state.restartPending = false
    }

    func send(_ action: MacRequest) async throws -> Snapshot {
        routes.append(action.route)
        switch action {
        case .serviceRestart(let runtime, let epoch, let ticket):
            tickets.append(ticket)
            XCTAssertEqual(runtime, state.validRuntime)
            XCTAssertEqual(epoch, state.epoch)
            guard reply != .rejected else { throw LinkError.refused("stale_epoch") }
            pending()
            switch reply {
            case .accepted, .rejected: return state
            case .lost: throw URLError(.networkConnectionLost)
            case .delayed:
                ack = state
                return await withCheckedContinuation { delayed = $0 }
            }
        case .stop:
            state.locked = true
            state.mode = .stopped
            state.epoch += 1
            state.reason = "mac_stop"
        case .status:
            if offline { throw URLError(.cannotConnectToHost) }
        default:
            XCTFail("Unexpected request \(action.route)")
        }
        return state
    }
}

final class RestartTests: XCTestCase {
    @MainActor private func waitUntil(_ check: () async -> Bool) async throws {
        for _ in 0..<125 {
            if await check() { return }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTFail("Expected service state was not reached")
    }

    @MainActor func testRestartIsObservedWithoutChangingNewRuntime() async throws {
        for maintenance in [true, false] {
            let c = Console(), probe = RestartProbe()
            c.beginSession(probe)
            try await waitUntil { c.snapshot?.validRuntime == 7 }
            XCTAssertFalse(c.restartInProgress)
            await probe.pending()
            try await waitUntil { c.restartInProgress }
            XCTAssertFalse(c.requiresExitConfirmation)
            await probe.replace(maintenance:maintenance)
            try await waitUntil { c.snapshot?.validRuntime == 8 }
            XCTAssertFalse(c.restartInProgress)
            XCTAssertEqual(c.snapshot?.locked, maintenance)
            XCTAssertEqual(c.snapshot?.mode, maintenance ? .stopped : .vision)
            XCTAssertTrue(c.events.contains { $0.text.contains("已重启") })
            XCTAssertFalse(c.events.contains { $0.text.contains("解除锁定") })
            c.disconnect()
            let routes = await probe.routes
            XCTAssertTrue(routes.allSatisfy { $0 == "status" })
        }
    }

    func testServiceRestartWireFormat() throws {
        let action = MacRequest.serviceRestart(runtime: 12, epoch: 3, ticket: 943223)
        XCTAssertEqual(action.route, "mac/service-restart")
        let body = try XCTUnwrap(action.body)
        XCTAssertEqual(Set(body.keys), ["runtime_id", "epoch", "service_restart_ms", "confirmed"])
        XCTAssertEqual(body["runtime_id"] as? Int, 12)
        XCTAssertEqual(body["epoch"] as? Int, 3)
        XCTAssertEqual(body["service_restart_ms"] as? Int, 943223)
        XCTAssertEqual(body["confirmed"] as? Bool, true)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var state = Snapshot.preview
        state.serviceRestartMs = 943223
        state.baseMoving = true
        let decoded = try Snapshot.decode(encoder.encode(state))
        XCTAssertEqual(decoded.serviceRestartMs, 943223)
        XCTAssertEqual(decoded.baseMoving, true)
    }

    @MainActor func testAllModesAllowExplicitRestartWithoutMotorReadinessOrIdleRecorder() async throws {
        for mode in Mode.allCases {
            let c = Console(), probe = RestartProbe { s in
                s.mode = mode
                s.active = true
                s.ready = false
                s.sample = 0
                s.locked = mode == .stopped
                s.fatal = s.locked
                s.reason = s.locked ? "vision_stop_emergency" : "running"
                s.visionFollowing = mode == .vision
                s.apiOnline = mode == .api
                s.moving = s.apiOnline
                s.baseMoving = mode == .manual
                s.returning = mode == .hold
                s.recorder = OnboardRecorder(recording: true, flushing: true, samples: 42,
                    cameraFrames: [:], dropped: 0, bufferSeconds: 4, bufferDropped: 0,
                    emergencyFlushing: true, error: "", emergencyError: "", converting: true)
            }
            c.beginSession(probe)
            defer { c.endSession() }
            try await waitUntil { c.canRequestServiceRestart }
            c.requestServiceRestart()
            let prompt = try XCTUnwrap(c.restartConfirmation)
            await probe.update { $0.serviceRestartMs = 5500 }
            try await waitUntil { c.snapshot?.serviceRestartMs == 5500 }
            XCTAssertEqual(c.restartConfirmation, prompt)
            await c.confirmServiceRestart(prompt)
            await c.confirmServiceRestart(prompt)
            c.requestServiceRestart()
            XCTAssertNil(c.restartConfirmation)
            XCTAssertTrue(c.restartInProgress)
            XCTAssertTrue(c.restartNotice?.contains("已受理") == true)
            let tickets = await probe.tickets
            XCTAssertEqual(tickets, [5500])
        }
    }

    @MainActor func testCannotReplayConfirmationAfterChangeCancellationOrReconnect() async throws {
        let c = Console(), probe = RestartProbe()
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        let initial = try XCTUnwrap(c.restartConfirmation)
        await probe.update { $0.epoch += 1 }
        try await waitUntil { c.restartConfirmation == nil }
        await c.confirmServiceRestart(initial)
        c.requestServiceRestart()
        let changed = try XCTUnwrap(c.restartConfirmation)
        await probe.replace(maintenance: false)
        try await waitUntil { c.restartConfirmation == nil }
        await c.confirmServiceRestart(changed)
        c.requestServiceRestart()
        let cancelled = try XCTUnwrap(c.restartConfirmation)
        c.cancelServiceRestart()
        c.requestServiceRestart()
        await c.confirmServiceRestart(cancelled)
        let old = try XCTUnwrap(c.restartConfirmation)
        c.endSession()
        c.beginSession(probe)
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        await c.confirmServiceRestart(old)
        XCTAssertNotNil(c.restartConfirmation)
        c.stop()
        XCTAssertNil(c.restartConfirmation)
        try await waitUntil { !c.awaitingStop }
        let routes = await probe.routes
        XCTAssertEqual(routes.filter { $0 != "status" }, ["mac/stop"])
    }

    @MainActor func testMissingTicketLegacyAndSimulatedServicesCannotSubmit() async throws {
        let c = Console()
        defer { c.endSession() }
        for ticket in [nil, 0, -1] as [Int?] {
            let probe = RestartProbe { $0.serviceRestartMs = ticket }
            c.beginSession(probe)
            try await waitUntil { c.online }
            c.requestServiceRestart()
            XCTAssertNil(c.restartConfirmation)
            if ticket == nil { XCTAssertTrue(c.restartNotice?.contains("更新 PC2") == true) }
            c.endSession()
            let routes = await probe.routes
            XCTAssertTrue(routes.allSatisfy { $0 == "status" })
        }
        let simulated = RestartProbe { $0.simulation = true }
        c.beginSession(simulated, expectDemo: true)
        try await waitUntil { c.online }
        c.requestServiceRestart()
        XCTAssertNil(c.restartConfirmation)
        XCTAssertFalse(c.canRequestServiceRestart)
    }

    @MainActor func testLostReceiptAndOutageRecoverOnlyFromNewLockedRuntime() async throws {
        let c = Console(), probe = RestartProbe(reply: .lost)
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        await c.confirmServiceRestart(try XCTUnwrap(c.restartConfirmation))
        XCTAssertTrue(c.restartNotice?.contains("回执") == true)
        await probe.setOffline(true)
        try await waitUntil { !c.online }
        XCTAssertTrue(c.restartInProgress)
        await probe.replace(maintenance: true)
        await probe.setOffline(false)
        try await waitUntil { !c.restartInProgress }
        XCTAssertTrue(c.restartNotice?.contains("维护锁仍然生效") == true)
        let routes = await probe.routes
        XCTAssertEqual(routes.filter { $0 != "status" }, ["mac/service-restart"])
    }

    @MainActor func testEmergencyStopBypassesDelayedReceiptAndNewRuntimeWins() async throws {
        let c = Console(), probe = RestartProbe(reply: .delayed)
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        let prompt = try XCTUnwrap(c.restartConfirmation)
        let submit = Task { await c.confirmServiceRestart(prompt) }
        try await waitUntil { await probe.tickets.count == 1 }
        c.stop()
        try await waitUntil { c.snapshot?.reason == "mac_stop" && !c.awaitingStop }
        await probe.replace(maintenance: true)
        await probe.update { $0.active = true }
        try await waitUntil { c.snapshot?.runtimeId == 8 }
        await probe.deliverLateReply()
        await submit.value
        XCTAssertFalse(c.restartInProgress)
        XCTAssertEqual(c.snapshot?.runtimeId, 8)
        XCTAssertTrue(c.restartNotice?.contains("未确认锁定及停止状态") == true)
        let routes = await probe.routes
        XCTAssertEqual(routes.filter { $0 != "status" }, ["mac/service-restart", "mac/stop"])
    }

    @MainActor func testSoftwareStopStaysLatchedAndDoesNotReportStaleLockAfterManualResume() async throws {
        let c = Console(), probe = RestartProbe()
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        await c.confirmServiceRestart(try XCTUnwrap(c.restartConfirmation))
        await probe.update {
            $0.runtimeId = 9
            $0.epoch += 1
            $0.reason = "mac_stop"
            $0.restartPending = false
        }
        try await waitUntil { !c.restartInProgress }
        XCTAssertTrue(c.restartNotice?.contains("已重启并锁定") == true)
        XCTAssertEqual(c.snapshot?.reason, "mac_stop")
        await probe.update {
            $0.epoch += 1
            $0.mode = .vision
            $0.reason = "vision_resume"
            $0.locked = false
        }
        try await waitUntil { c.restartNotice == nil }
        let routes = await probe.routes
        XCTAssertEqual(routes.filter { $0 != "status" }, ["mac/service-restart"])
    }

    @MainActor func testExplicitRefusalEndsAttemptWithoutRetry() async throws {
        let c = Console(), probe = RestartProbe(reply: .rejected)
        c.beginSession(probe)
        defer { c.endSession() }
        try await waitUntil { c.canRequestServiceRestart }
        c.requestServiceRestart()
        let prompt = try XCTUnwrap(c.restartConfirmation)
        await c.confirmServiceRestart(prompt)
        XCTAssertTrue(c.restartNotice?.contains("未受理") == true)
        XCTAssertTrue(c.canRequestServiceRestart)
        await c.confirmServiceRestart(prompt)
        let tickets = await probe.tickets
        XCTAssertEqual(tickets.count, 1)
    }
}
