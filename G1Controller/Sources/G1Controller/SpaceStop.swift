import AppKit
import Carbon.HIToolbox

/// One recognizer per connection. The second down edge is the trigger.
struct SpaceStop {
    enum Action { case pass, consume, stop }
    static let interval: TimeInterval = 0.5
    private var firstDown: TimeInterval?
    private var spaceDown = false
    private var consumeRelease = false

    mutating func handle(_ event: NSEvent, editing: Bool) -> Action {
        guard event.type == .keyDown || event.type == .keyUp else {
            firstDown = nil  // pointer click or modifier change
            return .pass
        }
        guard event.keyCode == kVK_Space else {
            if event.type == .keyDown { firstDown = nil }
            return .pass
        }
        if event.type == .keyUp {
            spaceDown = false
            defer { consumeRelease = false }
            return consumeRelease ? .consume : .pass
        }
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift, .function]) else {
            firstDown = nil
            return .pass
        }
        // Never let a held space or duplicate down arm or trigger a stop.
        if event.isARepeat || spaceDown { return consumeRelease ? .consume : .pass }
        spaceDown = true
        if let start = firstDown, event.timestamp > start, event.timestamp - start <= Self.interval {
            firstDown = nil
            consumeRelease = true
            return .stop
        }
        firstDown = event.timestamp
        // Keep normal typing, but don't activate a focused control (e.g. unlock)
        // while the operator is starting a double press.
        consumeRelease = !editing
        return editing ? .pass : .consume
    }
}
