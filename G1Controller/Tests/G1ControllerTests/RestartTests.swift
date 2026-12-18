import XCTest
@testable import G1Controller

// Headset or operator restarts are observed through normal status reads only.
private actor RestartProbe: BridgeSession {
    private var state: Snapshot
    private(set) var routes = [String]()
    init() {
        var s = Snapshot.preview
        s.simulation = false
        s.active = false
        s.runtimeReady = false
        s.holdConfirmed = false
        s.restartPending = false
        s.runtimeId = 7
        state = s
    }
    nonisolated func close() {}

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
        return state
    }
}

final class RestartTests: XCTestCase {
    @MainActor private func waitUntil(_ check: () -> Bool) async throws {
        for _ in 0..<125 {
            if check() { return }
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
}
