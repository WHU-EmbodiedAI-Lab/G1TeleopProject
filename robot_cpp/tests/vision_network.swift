// Executed by vision_network.py with temporary loopback credentials only.
// All encoders, clients and the grant state machine come from G1TeleopAVP.
import Foundation
import ImageIO

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}
private func check(_ valid: Bool, _ message: String) throws {
    if !valid { throw Failure(message) }
}
private func pose(_ x: Float, _ y: Float, _ z: Float) -> [Float] {
    [1,0,0,0, 0,1,0,0, 0,0,1,0, x,y,z,1]
}
private func hand(_ side: Float) -> [Float] {
    (0..<25).flatMap { i -> [Float] in
        let length: Float = i == 0 ? 0 : Float(i%5+1) * 0.025
        return pose(side*(0.22+length*Float(i/5-2)*0.16),1.25+length*0.15,-0.35-length)
    }
}

@main struct VisionLoopback {
    @MainActor final class Counts {
        var front = 0
        var status = ""
        var tracking = true
        var headOnly = false
    }
    @MainActor static func main() async {
        do { try await run() } catch {
            print("Swift Vision loopback failed: \(error)")
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        guard args.count==5, let launcher=Int(args[1]), let vuer=Int(args[2]),
              let token=readLine(), let pin=readLine() else { throw Failure("missing loopback configuration") }
        let host="127.0.0.1"
        let independent=args[3]=="independent"
        let home=args[4]=="home"
        let status=RobotClient(host: host,port: launcher)
        let client=VuerClient()
        let counts=Counts()
        client.connect(host: host,port: vuer)
        defer { client.disconnect() }
        let onFrame: USBCameraStream.FrameHandler = { frame in
            if frame.width == 848 && frame.height == 480 { counts.front += 1 }
        }
        let preview=Task {
            #if HAS_NAMED_USB_API
            await USBCameraStream.run(host: host,camera: "front",fps: 15,token: token,pin: pin,
                                      onFrame: onFrame) { counts.status=$0 }
            #else
            await USBCameraStream.run(host: host,token: token,pin: pin,
                                      onFrame: onFrame) { counts.status=$0.label }
            #endif
        }
        defer { preview.cancel() }
        try check(await status.health(), "HTTP health")
        let now = { ProcessInfo.processInfo.systemUptime }
        var gate=VisionGate()
        func observe() async throws -> RobotSnapshot {
            let before=now()
            guard let s = await status.state(power: VisionPower(level: 0.52,plug: .charging)) else {
                throw Failure("cannot decode /state")
            }
            gate.observe(s.hb,age: s.hbAge,running: s.proc=="running" && s.teleopPort,
                         following: s.following,ready: s.ready,recording: s.recording,
                         startedAt: before,now: now())
            return s
        }
        var snapshot = try await observe()
        #if HAS_HANDOFF
        for _ in 0..<20 {
            if snapshot.hb?.CAN_RESUME == true { break }
            try await Task.sleep(for: .milliseconds(30))
            snapshot = try await observe()
        }
        let panel = RobotPanelStatus(snapshot, startedAt: now(), now: now())
        guard let ticket = StandbyResume(snapshot, panel: panel, revision: 1, now: now()) else {
            throw Failure("Expected a cold Mac stop with an explicit resume action")
        }
        try check(!gate.armed && !gate.available(now()), "Emergency stop did not block preparation")
        try check(await status.resume(ticket, pressed: ticket.identity)?.ok == true, "Explicit resume failed")
        snapshot = try await observe()
        let resumed = RobotPanelStatus(snapshot, startedAt: now(), now: now())
        try check(ticket.completed(snapshot, panel: resumed, revision: 1, now: now()) && !gate.armed,
                  "Resume did not return to unarmed standby")
        try check(await status.resume(ticket, pressed: ticket.identity)?.ok != true, "Replay accepted")
        print("Explicit standby resume passed without automatic following.")
        #endif
        try check(snapshot.hb?.CONTROL_PHASE=="vision" && snapshot.hb?.MAC_ONLINE == !independent,
                  "fixture failed to grant Vision authority")
        for _ in 0..<120 {
            if client.state == .connected && counts.front >= 4 { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        try check(client.state == .connected, "tracking unavailable, transport state \(client.state)")
        try check(client.messagesReceived == 0, "unexpected Vuer downlink before tracking")
        #if HAS_POSE_CONFIRMATION
        let poseSent = await client.send(VuerProtocol.cameraMove(timestampMS: Int64(now() * 1000),
                                                               matrix: pose(0, 1.5, 0)))
        let delivered = await client.confirmPoseDelivery()
        try check(poseSent && delivered, "camera frame was not acknowledged on its tracking socket")
        #endif
        try check(counts.front >= 4, "expected 848x480 front preview, received \(counts.front) frames, \(counts.status)")
        snapshot = try await observe()
        try check(gate.prepare(now: now(),generation: 1),"VisionGate did not admit prepare")
        let left=hand(-1), right=hand(1)
        #if HAS_COMPACT_HANDS
        try check(client.compactHands, "compact hands negotiation missing")
        #endif
        let writer=Task {
            while !Task.isCancelled {
                if !counts.tracking {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
                }
                #if HEAD_HOME
                if counts.headOnly {
                    if let ticket = gate.returnHead, gate.permitsReturnHead(now: now(), connection: client.connectionRevision) {
                        guard await client.send(VuerProtocol.cameraMove(timestampMS: Int64(now() * 1000),
                            matrix: pose(0,1.5,0), returnSession: (ticket.runtime, ticket.epoch))) else { return }
                    }
                    try? await Task.sleep(for: .milliseconds(35))
                    continue
                }
                #endif
                let ms=Int64(Date().timeIntervalSince1970*1000)
                guard await client.send(VuerProtocol.cameraMove(timestampMS: ms,matrix: pose(0,1.5,0))) else { return }
                if counts.headOnly { continue }
                #if HAS_COMPACT_HANDS
                guard await client.send(VuerProtocol.handMove(timestampMS: ms,left: left,right: right,
                    leftState: HandState(),rightState: HandState(),compactHands: client.compactHands)) else { return }
                #else
                guard await client.send(VuerProtocol.handMove(timestampMS: ms,left: left,right: right,
                    leftState: HandState(),rightState: HandState())) else { return }
                #endif
                try? await Task.sleep(for: .milliseconds(18))
            }
        }
        defer { writer.cancel() }
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(25))
            snapshot = try await observe()
            if gate.startable(now()) { break }
        }
        guard let cmd=gate.requestOnce(now: now(),hands: true,generation: 1) else {
            throw Failure("no new sample or fresh hand tracking")
        }
        try check(await status.command(cmd)?.ok==true,"start declined by fixture")
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(30))
            snapshot = try await observe()
            #if HAS_RUNTIME_READY
            if gate.stage == .active && snapshot.hb?.RUNTIME_READY==true { break }
            #else
            // Older clients check the following flag and the acknowledged epoch.
            if gate.stage == .active && snapshot.following { break }
            #endif
        }
        try check(gate.stage == .active && snapshot.following,"missing exact follow acknowledgement")
        if independent {
            // The fixture rejects a legacy Mac takeover mid-follow.
            let deadline=now()+1.8
            while now()<deadline {
                try await Task.sleep(for: .milliseconds(50))
                snapshot=try await observe()
                try check(snapshot.hb?.MAC_ONLINE == false && gate.stage == .active && snapshot.following,
                          "Mac request interrupted independent tracking")
            }
            print("Independent tracking remained active across a blocked Mac takeover.")
        }
        // Close the preview for longer than the tracking timeout. Start recording
        // afterwards so no frames can come from an outstanding preview request.
        preview.cancel()
        await preview.value
        let previewCount=counts.front
        let sentBefore=client.messagesSent
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(30))
            snapshot=try await observe()
            try check(gate.stage == .active && snapshot.following && snapshot.hb?.TRACKING_FRESH == true,
                      "tracking interrupted by USB disconnect")
        }
        try check(counts.front == previewCount && client.messagesSent > sentBefore+10,
                  "expected continuing tracking traffic after preview stopped")
        print("Tracking continued after closing the USB preview. Sent \(client.messagesSent-sentBefore) more events.")
        try check(await status.post("/record/start")?.ok==true,"record start")
        try await Task.sleep(for: .milliseconds(350))
        snapshot=try await observe()
        try check(snapshot.recording && snapshot.following,"record/follow state")
        try check(await status.post("/record/stop")?.ok==true,"record stop")
        if home {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(30))
                snapshot=try await observe()
                if gate.canReturn(now()) { break }
            }
            guard let request=gate.requestReturnOnce(now: now(),hands: true,generation: 1) else {
                throw Failure("missing permission to return home, gate \(gate.stage), ready \(snapshot.ready)")
            }
            #if HEAD_HOME
            try check(gate.beginReturnUpload(now: now(), connection: client.connectionRevision) && gate.returnHead != nil,
                      "return head tracking not negotiated")
            counts.headOnly = true
            #endif
            try check(await status.command(request)?.ok==true,"return declined")
            #if INTERRUPT_HOME
            snapshot = try await observe()
            try check(gate.stage == .returning, "return did not start")
            #if HEAD_HOME
            try await Task.sleep(for: .milliseconds(360))
            snapshot = try await observe()
            try check(gate.stage == .returning, "return stopped with live headset")
            #endif
            counts.tracking = false
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(30))
                snapshot = try await observe()
                if gate.returnState == "interrupted" && snapshot.hb?.HOLD_CONFIRMED == true { break }
            }
            try check(!gate.armed && gate.returnState == "interrupted" && snapshot.hb?.LOCKED == false &&
                      snapshot.hb?.HOLD_CONFIRMED == true && !snapshot.following, "expected recoverable hold")
            try check(await status.command(request)?.ok != true, "previous return request replayed")
            try check(gate.prepare(now: now(), generation: 2), "re-preparation denied")
            counts.headOnly = false
            counts.tracking = true
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(30))
                snapshot = try await observe()
                try check(snapshot.hb?.RETURNING == false && !snapshot.following, "unexpected auto-resume")
                if gate.canReturn(now()) { break }
            }
            guard let retry=gate.requestReturnOnce(now: now(), hands: true, generation: 2) else {
                throw Failure("cannot request a fresh return")
            }
            #if HEAD_HOME
            try check(gate.beginReturnUpload(now: now(), connection: client.connectionRevision) && gate.returnHead != nil,
                      "fresh return head stream not authorized")
            counts.headOnly = true
            #endif
            try check(await status.command(retry)?.ok == true, "fresh request declined")
            print("Tracking timeout, held cancellation, replay rejection and fresh explicit return passed.")
            #endif
            var acknowledged=false
            let deadline=now()+24.0
            while now()<deadline {
                try await Task.sleep(for: .milliseconds(50))
                snapshot=try await observe()
                try check(snapshot.hb?.CONTROL_PHASE=="vision" && !snapshot.following,"unexpected mode during return")
                if gate.stage == .returning { acknowledged=true }
                if snapshot.hb?.RETURNING==false && snapshot.hb?.HOLD_CONFIRMED==true { break }
            }
            try check(acknowledged && snapshot.hb?.RETURNING==false && snapshot.hb?.HOLD_CONFIRMED==true,
                      "missing return acknowledgement or final hold")
            print("Explicit return and confirmed hold passed.")
        } else {
            try check(await status.command(.pause)?.ok==true,"pause")
            #if HAS_HANDOFF
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(30))
                snapshot = try await observe()
                if snapshot.hb?.CONTROL_PHASE == "api" { break }
            }
            try check(snapshot.hb?.apiTakeover == true && gate.prepare(now: now(), generation: 2),
                      "Headset cannot prepare while an API client is active")
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(30))
                snapshot = try await observe()
                try check(snapshot.hb?.CONTROL_PHASE == "api", "Tracking alone preempted the API")
            }
            guard let takeover = gate.requestOnce(now: now(), hands: true, generation: 2) else {
                throw Failure("Headset could not request takeover")
            }
            try check(await status.command(takeover)?.ok == true, "Headset takeover rejected")
            snapshot = try await observe()
            try check(gate.stage == .active && snapshot.following, "Missing takeover acknowledgement")
            try await Task.sleep(for: .milliseconds(100))
            try check(await status.command(.pause)?.ok == true, "Explicit second pause failed")
            print("Automatic API admission, preparation and explicit Vision preemption passed.")
            #endif
        }
        writer.cancel()
        snapshot=try await observe()
        try check(!snapshot.following && !snapshot.recording && snapshot.hb?.CONTROL_PHASE=="vision",
                  "pause must preserve Vision grant")
        try check(client.messagesReceived == 0, "Vuer must be tracking-only, got \(client.messagesReceived) messages")
        let action = home ? "return" : "pause"
        print("Original Swift client passed on loopback. Front USB \(counts.front), Vuer sends \(client.messagesSent), no Vuer downlink, follow / record / \(action) OK.")
    }
}
