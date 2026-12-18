import XCTest
@testable import G1Controller

final class TactileReadingsTests: XCTestCase {
    private let capacitive = "stark_get_touch_status.normal_force1"
    private let pressure = "PressureDetailedItem.peak9"
    private let capRow: [Double] = [0, 1, 2, 3, 4, 5, 6, 7, 65535, 1_234_567, 0, 4_294_967_295]
    private let pressureRow: [Double] = [1, 2, 3, 4, 5, 18, 3, 2, 1]

    private func mixed() -> TapePoint {
        var point = TapePoint(t: 0.2)
        point.touchLeft = [0, nil, nil, nil, nil]
        point.touchRight = [nil, 18, nil, nil, nil]
        point.touchSource = "left=" + capacitive + ", right=" + pressure
        point.touchUnit = "raw_count"
        point.touchRawLeft = [capRow, nil, nil, nil, nil]
        point.touchRawRight = [nil, pressureRow, nil, nil, nil]
        point.touchLeftAgeMs = 22
        point.touchRightAgeMs = 143
        point.touchAgeMs = 143
        point.touchLeftNs = 9_007_199_254_740_993
        point.touchRightNs = 9_007_199_133_740_993
        return point
    }

    private func capacitiveSnapshot() -> Snapshot {
        var state = Snapshot.preview
        state.simulation = false
        state.touchSource = capacitive
        state.touchUnit = "raw_count"
        state.touchLeftNs = 12_345_670
        state.touchRightNs = 12_345_678
        state.touchLeftAgeMs = 11
        state.touchRightAgeMs = 10
        state.touchLeft = Array(repeating: 0, count: 5)
        state.touchRight = state.touchLeft
        state.touchRawLeft = Array(repeating: capRow, count: 5)
        state.touchRawRight = state.touchRawLeft
        return state
    }

    func testOnlyLowByteFourCanExposeReferenceChannels() {
        var point = mixed()
        point.touchLeft = Array(repeating: nil, count: 5)
        point.touchRawLeft = Array(repeating: nil, count: 5)
        point.touchTimeoutLeft = [capRow, nil, nil, nil, nil]
        for bits in UInt16(0)...255 {
            let word: UInt16 = 0xab00 | bits
            point.touchStatusLeft = [word, nil, nil, nil, nil]
            let view = TactileSide(point, left: true, simulated: false, context: .live)
            XCTAssertEqual(view.references[0]?.channels.last, bits == 4 ? UInt32.max : nil)
            XCTAssertEqual(view.statuses[0]?.faulty, bits != 0 && bits != 4)
            XCTAssertEqual(view.sustained, bits == 4 ? [0] : [])
            XCTAssertEqual(view.count, 0)
            XCTAssertNil(view.channels[0])
            if bits == 4 {
                XCTAssertEqual(view.references[0]?.summary, 0)
                XCTAssertEqual(view.state, .referenceOnly)
                XCTAssertTrue(view.statuses[0]?.label.contains("0xAB04") == true)
                XCTAssertTrue(view.statuses[0]?.label.contains("持续触发") == true)
            }
        }
    }

    func testTimeoutActivityAndInputBounds() throws {
        var row = Array(repeating: 0.0, count: 12)
        row[7] = 180
        XCTAssertFalse(try XCTUnwrap(TactileReference(row)).hasSignal)
        row[3] = 4
        XCTAssertTrue(try XCTUnwrap(TactileReference(row)).hasSignal)
        row[3] = 0
        row[11] = Double(UInt32.max)
        XCTAssertTrue(try XCTUnwrap(TactileReference(row)).hasSignal)
        XCTAssertEqual(TactileSide.timeoutCounts(row)?.last, UInt32.max)
        row[11] += 1
        XCTAssertNil(TactileSide.timeoutCounts(row))
        for bad in [Double.nan, .infinity, -1, 0.1, 65536] {
            row = Array(repeating: 0.0, count: 12)
            row[0] = bad
            XCTAssertNil(TactileSide.timeoutCounts(row))
        }
        XCTAssertNil(TactileSide.timeoutCounts([]))
        XCTAssertNil(TactileSide.timeoutCounts(pressureRow))
    }

    func testOldOrContradictorySampleDoesNotManufactureReference() {
        var point = mixed()
        point.touchLeft = Array(repeating: nil, count: 5)
        point.touchRawLeft = Array(repeating: nil, count: 5)
        point.touchStatusLeft = [4, nil, nil, nil, nil]
        func side(_ p: TapePoint) -> TactileSide {
            TactileSide(p, left: true, simulated: false, context: .playback(recorded: true))
        }
        XCTAssertEqual(side(point).state, .statusOnly)
        XCTAssertEqual(side(point).referenceCount, 0)
        XCTAssertNil(side(point).values[0])
        point.touchTimeoutLeft = [capRow, nil, nil, nil, nil]
        XCTAssertEqual(side(point).referenceCount, 1)
        point.touchLeft?[0] = 0
        XCTAssertEqual(side(point).referenceCount, 0)
        XCTAssertEqual(side(point).count, 0)
        point.touchLeft?[0] = nil
        point.touchLeftAgeMs = 250
        XCTAssertEqual(side(point).state, .expired)
        XCTAssertEqual(side(point).referenceCount, 0)
        point.touchLeftAgeMs = 10
        point.touchStatusLeft = nil
        XCTAssertEqual(side(point).referenceCount, 0)
    }

    func testTimeoutChangesReachPlaybackWithoutCreatingValidTouch() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var state = capacitiveSnapshot()
        state.touchLeft = Array(repeating: nil, count: 5)
        state.touchRawLeft = Array(repeating: nil, count: 5)
        state.touchRight = state.touchLeft
        state.touchRawRight = state.touchRawLeft
        state.touchStatusLeft = [0x1004, 0x1105, nil, nil, nil]
        state.touchStatusRight = [nil, 0x7f04, nil, nil, nil]
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(state)) as? [String: Any])
        let null = NSNull()
        body["touch_timeout_left"] = [capRow as Any, capRow, null, null, null]
        body["touch_timeout_right"] = [null as Any, capRow, null, null, null]
        var decoded = try Snapshot.decode(JSONSerialization.data(withJSONObject: body))
        let first = decoded.point(at: 0)
        XCTAssertFalse(first.hasTouch)
        XCTAssertEqual(first.touchTimeoutCount, 2)
        XCTAssertEqual(first.touchReferenceCount, 2)
        XCTAssertNil(first.touchTimeoutLeft?[1])
        XCTAssertEqual(first.touchTimeoutRight?[1], capRow)
        XCTAssertEqual(first.touchTimeoutLeft?[0], capRow)
        decoded.touchTimeoutLeft?[0]?[0] = 492
        let second = decoded.point(at: 0.1)
        XCTAssertTrue(second.shouldRecord(after: first))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tape = Tape(id: UUID(), name: "持续触发", group: "未分组", notes: "", created: Date(),
                        duration: 0, simulated: false, source: "本机测试")
        let writer = try TapeWriter(root: folder, tape: tape)
        try writer.push(first)
        try writer.push(second)
        let saved = try writer.finish(0.1, interrupted: false)
        XCTAssertEqual(saved.touchCount, 0)
        let playback = try TapeStore.playback(writer.folder)
        let sample = try XCTUnwrap(playback.sample(at: 0.1))
        let left = TactileSide(sample, left: true, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(left.references[0]?.summary, 492)
        XCTAssertEqual(left.references[0]?.channels.last, UInt32.max)
        XCTAssertEqual(left.faults, [1])
        XCTAssertEqual(left.sustained, [0])
        XCTAssertNil(left.values[0])
        XCTAssertNil(left.channels[0])
    }

    func testPacketByteAndCombinedFaultFlags() {
        for packet in UInt16(0)...255 {
            let ok = TactileStatus(word: packet << 8)
            XCTAssertFalse(ok.faulty)
            XCTAssertEqual(ok.packet, packet)
            XCTAssertEqual(ok.reason, "正常")
        }
        let bad = TactileStatus(word: 0xab07)
        XCTAssertEqual(bad.packet, 171)
        XCTAssertEqual(bad.flags, 7)
        XCTAssertTrue(bad.label.contains("0xAB07"))
        XCTAssertTrue(bad.reason.contains("原始值异常"))
        XCTAssertTrue(bad.reason.contains("原始数据未更新"))
        XCTAssertTrue(bad.reason.contains("单通道持续触发超过 10 秒"))
        XCTAssertTrue(TactileStatus(word: 0x5580).reason.contains("0x80"))
    }

    func testBothStatusArraysAndInvalidFingerMasking() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(capacitiveSnapshot())) as? [String: Any])
        let left: [UInt16?] = [0xff00, 0x0301, 0x1102, 0x0c04, nil]
        let right: [UInt16?] = [0x0007, 0x0000, 0x0100, 0x0200, 0x0300]
        body["touch_status_left"] = left
        body["touch_status_right"] = right
        let state = try Snapshot.decode(JSONSerialization.data(withJSONObject: body))
        let point = state.point(at: 0)
        XCTAssertEqual(point.touchStatusLeft, left)
        XCTAssertEqual(point.touchStatusRight, right)
        XCTAssertEqual(point.touchLeft, [0, nil, nil, nil, nil])
        XCTAssertEqual(point.touchRight, [nil, 0, 0, 0, 0])
        XCTAssertNil(point.touchRawLeft?[3])
        XCTAssertNil(point.touchRawRight?[0])
        XCTAssertEqual(point.touchFaultCount, 4)
        let lhs = TactileSide(point, left: true, simulated: false, context: .live)
        let rhs = TactileSide(point, left: false, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(lhs.faults, [1, 2])
        XCTAssertEqual(lhs.sustained, [3])
        XCTAssertNil(lhs.references[3])
        XCTAssertEqual(rhs.faults, [0])
        XCTAssertEqual(lhs.values[0], "0")
        XCTAssertEqual(rhs.statuses[0]?.flags, 7)
        var changed = point
        changed.touchStatusLeft?[1] = 0x0302
        XCTAssertTrue(changed.shouldRecord(after: point))
        var stale = point
        stale.touchLeftAgeMs = 250
        XCTAssertTrue(TactileSide(stale, left: true, simulated: false, context: .playback(recorded: true)).faults.isEmpty)
        XCTAssertNil(state.point(at: 0.25, elapsedMs: 239).touchStatusLeft)
        XCTAssertEqual(state.point(at: 0.25, elapsedMs: 239).touchStatusRight, right)
    }

    func testAllFaultyRetainsStatusAndTimestampAcrossImport() throws {
        var state = capacitiveSnapshot()
        let words: [UInt16?] = [0x1201, 0x3402, 0x5604, 0x7803, 0xffff]
        state.touchStatusLeft = words
        state.touchLeft = Array(repeating: nil, count: 5)
        state.touchRawLeft = Array(repeating: nil, count: 5)
        state.touchRight = nil
        state.touchRawRight = nil
        let point = state.point(at: 0)
        XCTAssertTrue(point.hasTouchStatus)
        XCTAssertFalse(point.hasTouch)
        XCTAssertEqual(point.touchLeftNs, state.touchLeftNs)
        XCTAssertEqual(point.touchLeft, state.touchLeft)
        XCTAssertEqual(point.touchRawLeft, state.touchRawLeft)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tape = Tape(id: UUID(), name: "异常状态", group: "未分组", notes: "", created: Date(),
                        duration: 0, simulated: false, source: "本机测试")
        let writer = try TapeWriter(root: folder.appending(path: "source"), tape: tape)
        try writer.push(point)
        _ = try writer.finish(0.1, interrupted: false)
        let root = folder.appending(path: "import")
        let imported = try TapeImport.ingest(writer.folder, root: root, existing: [])
        XCTAssertEqual(imported.touchCount, 0)
        XCTAssertEqual(imported.touchStatusCount, 1)
        let timeline = try TapeStore.playback(root.appending(path: imported.id.uuidString))
        let sample = try XCTUnwrap(timeline.sample(at: 0))
        XCTAssertEqual(sample.touchStatusLeft, words)
        XCTAssertEqual(sample.touchLeftNs, point.touchLeftNs)
        let side = TactileSide(sample, left: true, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(side.count, 0)
        XCTAssertEqual(side.state, .statusOnly)
        XCTAssertEqual(side.faults, [0, 1, 3, 4])
        XCTAssertEqual(side.sustained, [2])
        XCTAssertEqual(side.referenceCount, 0)
        XCTAssertTrue(side.channels.allSatisfy { $0 == nil })
    }

    func testMalformedStatusShapeIsIsolatedFromLegacyHand() {
        var state = capacitiveSnapshot()
        state.touchStatusLeft = [0, 0]
        let point = state.point(at: 0)
        XCTAssertNil(point.touchLeft)
        XCTAssertNil(point.touchStatusLeft)
        XCTAssertEqual(point.touchRight, [0, 0, 0, 0, 0])
        XCTAssertNil(point.touchStatusRight)
        var malformed = point
        malformed.touchStatusRight = [1]
        XCTAssertFalse(malformed.valid)
    }

    func testMixedSourcesAndExactIntegersSurviveRecording() throws {
        let point = mixed()
        let replay = try JSONDecoder().decode(TapePoint.self, from: JSONEncoder().encode(point))
        for context in [TactileContext.live, .playback(recorded: true)] {
            let left = TactileSide(replay, left: true, simulated: false, context: context)
            let right = TactileSide(replay, left: false, simulated: false, context: context)
            XCTAssertEqual(left.source, .capacitive)
            XCTAssertEqual(right.source, .pressure)
            XCTAssertEqual(left.sourceName, capacitive)
            XCTAssertEqual(right.sourceName, pressure)
            XCTAssertEqual(left.values, ["0", nil, nil, nil, nil])
            XCTAssertEqual(right.values, [nil, "18", nil, nil, nil])
            XCTAssertEqual(left.channels[0]?.last, UInt32.max)
            XCTAssertEqual(right.channels[1]?.max(), 18)
            XCTAssertEqual(left.source.groups.flatMap { $0.indices }, Array(0..<12))
            XCTAssertEqual(right.source.groups.flatMap { $0.indices }, Array(0..<9))
            XCTAssertEqual(left.age, 22)
            XCTAssertEqual(right.age, 143)
            XCTAssertFalse(left.aggregateAge)
            XCTAssertEqual(left.stamp, 9_007_199_254_740_993)
        }
    }

    func testExpiryClearsOnlyAffectedSideAndAllItsChannels() {
        var point = mixed()
        point.touchLeftAgeMs = 250
        point.touchRightAgeMs = 249.999
        point.touchAgeMs = 250
        for context in [TactileContext.live, .playback(recorded: true)] {
            let left = TactileSide(point, left: true, simulated: false, context: context)
            let right = TactileSide(point, left: false, simulated: false, context: context)
            XCTAssertEqual(left.state, .expired)
            XCTAssertEqual(left.count, 0)
            XCTAssertTrue(left.channels.allSatisfy { $0 == nil })
            XCTAssertEqual(right.count, 1)
            XCTAssertEqual(right.state, .available)
        }
    }

    func testBridgeFieldsThroughWriterImportAndPlayback() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(Snapshot.preview)) as? [String: Any])
        let point = mixed()
        body["simulation"] = false
        body["touch_unit"] = point.touchUnit
        body["touch_source"] = point.touchSource
        body["touch_left"] = point.touchLeft
        body["touch_right"] = point.touchRight
        body["touch_raw_left"] = point.touchRawLeft
        body["touch_raw_right"] = point.touchRawRight
        body["touch_left_ns"] = point.touchLeftNs
        body["touch_right_ns"] = point.touchRightNs
        body["touch_left_age_ms"] = point.touchLeftAgeMs
        body["touch_right_age_ms"] = point.touchRightAgeMs
        body["touch_age_ms"] = point.touchAgeMs
        let state = try Snapshot.decode(JSONSerialization.data(withJSONObject: body))
        let tape = Tape(id: UUID(), name: "合成触觉", group: "未分组", notes: "", created: Date(),
                        duration: 0, simulated: false, source: "本机测试")
        let writer = try TapeWriter(root: folder.appending(path: "source"), tape: tape)
        let first = state.point(at: 0, elapsedMs: 4)
        let second = state.point(at: 0.11, elapsedMs: 107)
        XCTAssertTrue(second.shouldRecord(after: first))
        try writer.push(first)
        try writer.push(second)
        _ = try writer.finish(0.11, interrupted: false)
        let root = folder.appending(path: "import")
        let imported = try TapeImport.ingest(writer.folder, root: root, existing: [])
        XCTAssertEqual(imported.touchCount, 2)
        let timeline = try TapeStore.playback(root.appending(path: imported.id.uuidString))
        let one = try XCTUnwrap(timeline.sample(at: 0))
        let two = try XCTUnwrap(timeline.sample(at: 0.11))
        XCTAssertEqual(one.touchLeftNs, point.touchLeftNs)
        XCTAssertEqual(one.touchRightNs, point.touchRightNs)
        XCTAssertEqual(one.touchLeftAgeMs, 26)
        XCTAssertEqual(one.touchRightAgeMs, 147)
        XCTAssertEqual(one.touchRawRight, point.touchRawRight)
        XCTAssertEqual(two.touchRawLeft, point.touchRawLeft)
        XCTAssertNil(two.touchRight)
        XCTAssertNil(two.touchRawRight)
        let view = TactileSide(two, left: true, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(view.values[0], "0")
        XCTAssertEqual(view.channels[0]?.last, UInt32.max)
    }

    func testCorruptOrMismatchedFingerIsIsolated() {
        var point = mixed()
        point.touchLeft?[2] = 0
        point.touchRawLeft?[2] = capRow
        point.touchRawLeft?[0]?[9] = 4_294_967_296
        point.touchRight?[1] = 17
        let left = TactileSide(point, left: true, simulated: false, context: .live)
        let right = TactileSide(point, left: false, simulated: false, context: .live)
        XCTAssertNil(left.values[0])
        XCTAssertTrue(left.invalidFingers.contains(0))
        XCTAssertEqual(left.values[2], "0")
        XCTAssertEqual(right.state, .invalid)
        XCTAssertNil(right.channels[1])
        XCTAssertNil(TactileSide.Source.capacitive.counts(pressureRow, summary: 1))
        for value in [-1.0, 0.25, 65536, .infinity, .nan] {
            var row = capRow
            row[3] = value
            XCTAssertNil(TactileSide.Source.capacitive.counts(row, summary: 0))
        }
    }

    func testLegacySummariesAndMissingFieldsStayDistinct() throws {
        let data = Data(#"{"t":1,"touchLeft":[0,2,null,null,null]}"#.utf8)
        var old = try JSONDecoder().decode(TapePoint.self, from: data)
        let live = TactileSide(old, left: true, simulated: false, context: .live)
        XCTAssertEqual(live.count, 0)
        let replay = TactileSide(old, left: true, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(replay.source, .legacy)
        XCTAssertNil(replay.age)
        XCTAssertEqual(replay.values[0], "0")
        XCTAssertTrue(replay.channels.allSatisfy { $0 == nil })
        old.touchSource = capacitive
        old.touchUnit = "raw_count"
        old.touchAgeMs = 40
        let aggregate = TactileSide(old, left: true, simulated: false, context: .playback(recorded: true))
        XCTAssertTrue(aggregate.aggregateAge)
        XCTAssertTrue(aggregate.ageLabel.contains("合并"))
        XCTAssertEqual(aggregate.values[1], "2")
        XCTAssertNil(aggregate.channels[1])
        let missing = TactileSide(old, left: false, simulated: false, context: .playback(recorded: true))
        XCTAssertEqual(missing.state, .absent)
        XCTAssertNil(missing.age)
    }

    func testSimulationIsNotADeviceAndUnknownSourcesDoNotPassLive() {
        var point = mixed()
        point.touchSource = "simulation"
        point.touchUnit = "%"
        let preview = TactileSide(point, left: true, simulated: true, context: .live)
        XCTAssertEqual(preview.values[0], "0.0%")
        XCTAssertNil(preview.channels[0])
        XCTAssertEqual(TactileSide(point, left: true, simulated: false, context: .live).state, .invalid)
        point.touchSource = "other"
        point.touchUnit = "raw_count"
        XCTAssertEqual(TactileSide(point, left: true, simulated: false, context: .live).state, .invalid)
        XCTAssertNil(TactileSide.name("left=x,left=y", left: true))
        XCTAssertNil(TactileSide.name("right=x", left: true))
    }
}
