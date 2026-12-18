import XCTest
@testable import G1Controller

final class ReferenceCaptureTests: XCTestCase {
    func testTimeoutRecoveryAndFaultRemainDistinctAcrossTape() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tape = Tape(id: UUID(), name: "test", group: "", notes: "", created: .now,
                        duration: 0, simulated: false, source: "test")
        let writer = try TapeWriter(root: root, tape: tape)
        var state = Snapshot.preview
        state.simulation = false
        state.touchSource = "stark_get_touch_status.normal_force1"
        state.touchUnit = "raw_count"
        state.touchRight = nil
        state.touchLeft = Array(repeating: nil, count: 5)
        state.touchRawLeft = Array(repeating: nil, count: 5)
        state.touchStatusLeft = [0xfe04, nil, nil, nil, nil]
        let row: [Double] = [0, 0, 0, 0, 0, 0, 65535, 0, 0, 32456, 0, 0]
        state.touchTimeoutLeft = [row, nil, nil, nil, nil]
        let first = state.point(at: 0)
        XCTAssertFalse(first.hasTouch)
        XCTAssertEqual(first.touchReferenceCount, 1)
        XCTAssertEqual(first.touchTimeoutCount, 1)
        try writer.push(first)
        state.touchTimeoutLeft?[0]?[9] = 70_000
        let next = state.point(at: 0.12)
        XCTAssertTrue(next.shouldRecord(after: first))
        try writer.push(next)
        state.touchStatusLeft?[0] = 0xff05
        let fault = state.point(at: 0.24)
        XCTAssertNil(fault.touchTimeoutLeft)
        XCTAssertFalse(fault.hasTouch)
        XCTAssertEqual(fault.touchTimeoutCount, 0)
        try writer.push(fault)
        state.touchStatusLeft?[0] = 0
        state.touchRawLeft?[0] = row
        state.touchLeft?[0] = 0
        let restored = state.point(at: 0.36)
        XCTAssertNil(restored.touchTimeoutLeft)
        XCTAssertTrue(restored.hasTouch)
        try writer.push(restored)
        let recorded = try writer.finish(0.4, interrupted: false)
        XCTAssertEqual(recorded.touchCount, 1)
        XCTAssertEqual(recorded.touchStatusCount, 4)
        XCTAssertEqual(recorded.touchReferenceCount, 2)
        let playback = try TapeStore.playback(writer.folder)
        XCTAssertEqual(playback.samples.map(\.touchReferenceCount), [1, 1, 0, 0])
        XCTAssertEqual(playback.samples[1].touchTimeoutLeft?[0]?[9], 70_000)
        XCTAssertEqual(playback.samples.last?.touchLeft?[0], 0)
        var invalid = first
        invalid.touchStatusLeft?[0] = 0
        XCTAssertFalse(invalid.valid)
        invalid = first
        invalid.touchTimeoutLeft?[0]?[0] = -1
        XCTAssertFalse(invalid.valid)
        invalid = first
        invalid.touchLeft?[0] = 0
        XCTAssertFalse(invalid.valid)
    }
}
