import AppKit
import Carbon.HIToolbox
import XCTest
@testable import G1Controller

func stopKey(_ type: NSEvent.EventType, _ time: TimeInterval, code: Int = kVK_Space,
             flags: NSEvent.ModifierFlags = [], repeating: Bool = false) -> NSEvent {
    NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: time,
                     windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                     isARepeat: repeating, keyCode: UInt16(code))!
}

final class SpaceStopTests: XCTestCase {
    func testSecondDownStopsImmediatelyAndConsumesRelease() {
        var keys = SpaceStop()
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 1), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyUp, 1.1), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 1.5), editing: false), .stop)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 1.55, repeating: true), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyUp, 1.6), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 1.65), editing: false), .consume)
    }

    func testTimeoutRepeatAndMissingRelease() {
        var keys = SpaceStop()
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 4), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 4.1, repeating: true), editing: false), .consume)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 4.2), editing: false), .consume)
        _ = keys.handle(stopKey(.keyUp, 4.3), editing: false)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 4.51), editing: false), .consume)
        _ = keys.handle(stopKey(.keyUp, 4.6), editing: false)
        XCTAssertEqual(keys.handle(stopKey(.keyDown, 4.7), editing: false), .stop)
    }

    func testModifiersOtherKeysAndPointerCancel() {
        let mouse = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 1.2, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
        for other in [mouse, stopKey(.keyDown, 1.2, code: kVK_ANSI_A),
                      stopKey(.keyDown, 1.2, flags: .command), stopKey(.keyDown, 1.2, flags: .control),
                      stopKey(.keyDown, 1.2, flags: .option), stopKey(.keyDown, 1.2, flags: .shift),
                      stopKey(.keyDown, 1.2, flags: .function)] {
            var keys = SpaceStop()
            _ = keys.handle(stopKey(.keyDown, 1), editing: false)
            _ = keys.handle(stopKey(.keyUp, 1.1), editing: false)
            XCTAssertEqual(keys.handle(other, editing: false), .pass)
            XCTAssertEqual(keys.handle(stopKey(.keyDown, 1.3), editing: false), .consume)
        }
    }

    @MainActor func testEditingStopAndRepeatedStop() async {
        let c = Console()
        XCTAssertNotNil(c.handleStopKey(stopKey(.keyDown, 1), editing: false))
        c.demo()
        XCTAssertNotNil(c.handleStopKey(stopKey(.keyDown, 1.1), editing: true))
        XCTAssertNotNil(c.handleStopKey(stopKey(.keyUp, 1.2), editing: true))
        XCTAssertEqual(c.snapshot?.mode, .vision)
        XCTAssertNil(c.handleStopKey(stopKey(.keyDown, 1.3), editing: true))
        XCTAssertEqual(c.snapshot?.mode, .stopped)
        _ = c.handleStopKey(stopKey(.keyUp, 1.4), editing: true)
        _ = c.handleStopKey(stopKey(.keyDown, 1.5), editing: false)
        _ = c.handleStopKey(stopKey(.keyUp, 1.6), editing: false)
        _ = c.handleStopKey(stopKey(.keyDown, 1.7), editing: false)
        XCTAssertEqual(c.snapshot?.mode, .stopped)
        c.endSession()
    }

    @MainActor func testFocusAndSessionBoundaries() async {
        let c = Console()
        c.demo()
        for i in 1...3 {
            _ = c.handleStopKey(stopKey(.keyDown, Double(i)/10), editing: false)
            _ = c.handleStopKey(stopKey(.keyUp, Double(i)/10 + 0.05), editing: false)
            XCTAssertEqual(c.snapshot?.locked, false)
            if i == 1 { c.cancelSpaceStop() }
            if i == 2 { c.endSession(); c.demo() }
        }
        c.endSession()
    }

    @MainActor func testDisconnectedTypingDoesNotCarryIntoSession() async {
        let c = Console()
        XCTAssertNotNil(c.handleStopKey(stopKey(.keyDown, 1), editing:true))
        XCTAssertNotNil(c.handleStopKey(stopKey(.keyUp, 1.05), editing:true))
        c.demo()
        defer { c.endSession() }
        _ = c.handleStopKey(stopKey(.keyDown, 1.2), editing:false)
        _ = c.handleStopKey(stopKey(.keyUp, 1.25), editing:false)
        XCTAssertFalse(c.snapshot?.locked == true)
        _ = c.handleStopKey(stopKey(.keyDown, 1.3), editing:false)
        XCTAssertTrue(c.snapshot?.locked == true)
        XCTAssertEqual(c.snapshot?.reason, "mac_stop")
    }
}
