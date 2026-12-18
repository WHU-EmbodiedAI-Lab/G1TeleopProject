// Compile this harness together with the original, unmodified Mac transport sources.
// No SSH, GUI automation or robot connection. Credentials arrive only on stdin.
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ failure: String) { description = failure }
}

private func require(_ condition: Bool, _ label: String) throws {
    if !condition { throw CheckFailure(label) }
}

private func refusal(_ request: MacRequest, on link: RobotLink, code: String) async throws {
    do {
        _ = try await link.send(request)
        throw CheckFailure("Unexpected request acceptance, wanted \(code)")
    } catch LinkError.refused(let observed) {
        try require(observed == code, "Unexpected rejection \(observed)")
    }
}

@main
struct MacNetwork {
    static func main() async {
        do { try await checkWire() }
        catch {
            FileHandle.standardError.write(Data("Mac network test failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func checkWire() async throws {
        guard CommandLine.arguments.count == 2, let port = UInt16(CommandLine.arguments[1]), port > 0,
              let mac = readLine(), let api = readLine(), mac != api else { throw CheckFailure("Missing fixture") }
        let meter = TrafficMeter()
        let link = RobotLink(port: port, token: mac, meter: meter)
        let other = RobotLink(port: port, token: api)
        defer { link.close(); other.close() }

        let initial = try await link.send(.status)
        #if HAS_MAC_STOP_ONLY
        try require(initial.simulation && initial.macStopOnly == true && initial.supervisionRequired == false,
                    "Refusing an incompatible endpoint")
        try require(initial.independentVision && !initial.macOnline && !initial.locked && initial.ready,
                    "Expected independent standby")
        #else
        try require(initial.simulation && initial.supervisionRequired == true, "Refusing a non-fixture endpoint")
        try require(initial.mode == .hold && !initial.macOnline && !initial.locked && initial.ready,
                    "Initial standby state")
        #endif
        try require(initial.epoch > 0 && initial.sample > 0, "Status sequence")
        #if HAS_RUNTIME
        try require(initial.validRuntime != nil, "Runtime identity")
        #endif
        try require(initial.q?.count == 14 && initial.dq?.count == 14 && initial.joints?.count == 29 &&
                    initial.rpy?.count == 3 && initial.handLeft?.count == 6 && initial.handRight?.count == 6,
                    "Invalid feedback dimensions")
        try require(initial.feedbackAgeMs != nil && initial.battery == 50, "Feedback age or synthetic battery")
        try require(initial.active == false && initial.runtimeReady == false && !initial.holdConfirmed, "Unexpected actuation")

        #if !HAS_MAC_STOP_ONLY
        let first = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let second = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let grant = try await link.send(.supervise(epoch: initial.epoch, supervisor: first))
        try require(grant.macOnline && grant.permitsSelection(.vision), "Supervisor grant")
        #if HAS_RUNTIME
        try require(grant.validRuntime == initial.validRuntime, "Supervisor runtime identity")
        #endif
        try require(!grant.permitsSelection(.api), "API must not activate a cold controller")
        try await refusal(.supervise(epoch: grant.epoch, supervisor: second), on: link, code: "supervision_busy")
        try await refusal(.heartbeat(supervisor: second), on: link, code: "not_supervisor")
        try await refusal(.mode(.api, epoch: grant.epoch, supervisor: first), on: link, code: "mode_unavailable")
        #if HAS_RESTART
        try await refusal(.restart(epoch: grant.epoch, supervisor: first), on: link, code: "restart_unavailable")
        #endif
        #endif

        let observation = try await other.send(.status)
        try require(observation.simulation && observation.handLeft == nil && observation.handRight == nil,
                    "Unexpected API telemetry")
        do {
            _ = try await other.send(.stop)
            throw CheckFailure("API credential obtained a Mac-only action")
        } catch LinkError.denied {}
        #if HAS_MAC_STOP_ONLY
        let renewed = try await link.send(.status)
        try require(!renewed.macOnline && renewed.epoch == initial.epoch && renewed.independentVision,
                    "Monitoring affected the controller")
        let stopped = try await link.send(.stop)
        try require(stopped.locked && stopped.mode == .stopped && stopped.reason == "mac_stop" &&
                    !stopped.macOnline && stopped.epoch != initial.epoch, "Priority stop")
        link.close()
        try await Task.sleep(nanoseconds: 1_420_000_000)
        let reconnect = RobotLink(port: port, token: mac)
        defer { reconnect.close() }
        let offline = try await reconnect.send(.status)
        try require(!offline.macOnline && offline.locked && offline.reason == "mac_stop" &&
                    offline.epoch == stopped.epoch, "Reconnection cleared or replaced the stop")
        print("Swift RobotLink passed independent standby, telemetry, priority stop and reconnect.")
        #else
        let renewed = try await link.send(.heartbeat(supervisor: first))
        try require(renewed.macOnline && renewed.epoch == grant.epoch, "Heartbeat did not renew same session")

        let vision = try await link.send(.mode(.vision, epoch: renewed.epoch, supervisor: first))
        try require(vision.mode == .vision && !vision.visionFollowing && vision.permitsSelection(.hold), "Vision selection")
        try await refusal(.mode(.hold, epoch: renewed.epoch, supervisor: first), on: link, code: "stale_epoch")
        let hold = try await link.send(.mode(.hold, epoch: vision.epoch, supervisor: first))
        try require(hold.mode == .hold && hold.active == false && !hold.apiOnline, "Hold selection")

        let stopped = try await link.send(.stop)
        try require(stopped.locked && stopped.mode == .stopped && stopped.reason == "mac_stop" &&
                    stopped.canReset == true, "Priority stop")
        let reset = try await link.send(.reset(epoch: stopped.epoch, supervisor: first))
        try require(reset.mode == .hold && !reset.locked && reset.reason == "mac_reset", "Reset")
        link.close()
        // No further first-session heartbeat. Reads alone must not retain the lease.
        try await Task.sleep(nanoseconds: 1_420_000_000)
        let reconnect = RobotLink(port: port, token: mac)
        defer { reconnect.close() }
        let offline = try await reconnect.send(.status)
        try require(offline.simulation && !offline.macOnline && offline.locked && offline.reason == "mac_timeout",
                    "Disconnect did not expire the supervised lease")
        try await refusal(.heartbeat(supervisor: first), on: reconnect, code: "not_supervisor")
        let rejoined = try await reconnect.send(.supervise(epoch: offline.epoch, supervisor: second))
        try require(rejoined.locked && rejoined.macOnline, "Reconnection cleared the lock")
        #if HAS_RUNTIME
        try require(rejoined.validRuntime == initial.validRuntime, "Reconnection changed runtime")
        #endif
        let final = try await reconnect.send(.reset(epoch: rejoined.epoch, supervisor: second))
        try require(final.mode == .hold && !final.locked && final.active == false, "Reconnected reset")
        #if HAS_RELEASE
        try require(final.canReleaseSupervision == true, "Supervisor release unavailable in standby")
        let released = try await reconnect.send(.release(epoch: final.epoch, supervisor: second))
        try require(!released.macOnline && !released.locked && released.mode == .hold, "Supervisor release")
        #endif
        print("Swift RobotLink passed standby, supervisor, selection, priority stop/reset, disconnect and reconnect.")
        #endif
        guard let bytes = meter.snapshot().flow([.api]).total else { throw CheckFailure("Missing API counters") }
        try require(bytes.toG1 > 0 && bytes.fromG1 > 0, "Missing API bytes")
        print("Swift TrafficMeter observed \(bytes.toG1) incoming and \(bytes.fromG1) outgoing API bytes.")
    }
}
