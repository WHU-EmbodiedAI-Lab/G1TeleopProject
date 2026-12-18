// Offline only. Suspended tasks identify old and new connections. Never call
// connect(), resume(), send() or receive() in this test.
import Foundation

@main
struct VuerReconnectCheck {
    static func flushCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor static func main() async {
        let client = VuerClient()
        var states = [VuerClient.ConnectionState]()
        client.onState = { states.append($0) }
        let address = URL(string: "wss://offline.invalid/")!
        let oldSession = URLSession(configuration: .ephemeral)
        let newSession = URLSession(configuration: .ephemeral)
        let old = oldSession.webSocketTask(with: address)
        let new = newSession.webSocketTask(with: address)
        precondition(old.state == .suspended && new.state == .suspended)
        client.attach(oldSession, task: old)
        let oldRevision = client.connectionRevision
        // The old open and close are queued before replacement but arrive later.
        client.urlSession(oldSession, webSocketTask: old, didOpenWithProtocol: nil)
        client.urlSession(oldSession, webSocketTask: old, didCloseWith: .goingAway, reason: nil)
        client.disconnect()
        client.attach(newSession, task: new)
        precondition(client.connectionRevision != oldRevision)
        client.urlSession(oldSession, webSocketTask: new, didOpenWithProtocol: nil)
        client.urlSession(newSession, webSocketTask: old, didOpenWithProtocol: nil)
        await flushCallbacks()
        precondition(client.state == .connecting && states == [.connecting, .idle, .connecting])
        client.finishProbe(for: old, error: nil)
        client.expireHandshake(for: old)
        precondition(client.state == .connecting)
        client.finishProbe(for: new, error: nil)
        client.expireHandshake(for: new)
        precondition(client.state == .connected && client.messagesReceived == 0)
        client.fail("late send failure", for: old)
        client.fail("late receive failure", for: old)
        client.countMessage(from: old)
        precondition(client.messagesReceived == 0)
        client.countMessage(from: new)
        client.urlSession(oldSession, webSocketTask: old, didCloseWith: .normalClosure, reason: nil)
        client.urlSession(newSession, webSocketTask: old, didCloseWith: .normalClosure, reason: nil)
        await flushCallbacks()
        precondition(client.state == .connected && states.count == 4)
        precondition(client.messagesReceived == 1)
        client.urlSession(newSession, webSocketTask: new, didCloseWith: .goingAway, reason: nil)
        client.urlSession(newSession, webSocketTask: new, didOpenWithProtocol: nil)
        await flushCallbacks()
        guard case .failed = client.state else { preconditionFailure("late open revived a closed task") }
        client.fail("secondary error", for: new)
        precondition(states.count == 5)
        client.disconnect()
        client.fail("after disconnect", for: new)
        await flushCallbacks()
        precondition(client.state == .idle && states.count == 6)
        let stall = URLSession(configuration: .ephemeral)
        let hanging = stall.webSocketTask(with: address)
        client.attach(stall, task: hanging)
        client.expireHandshake(for: hanging)
        client.finishProbe(for: hanging, error: nil)
        guard case let .failed(reason) = client.state, reason.contains("超时") else {
            preconditionFailure("a late pong revived a timed-out connection")
        }
        client.disconnect()
        let rejected = URLSession(configuration: .ephemeral)
        let occupied = rejected.webSocketTask(with: address)
        client.attach(rejected, task: occupied)
        client.finishProbe(for: occupied, error: URLError(.networkConnectionLost))
        client.finishProbe(for: occupied, error: nil)
        guard case let .failed(message) = client.state, message.contains("占用") else {
            preconditionFailure("an occupied channel must not be marked connected")
        }
        client.disconnect()
        print("Reconnect isolation passed")
    }
}
