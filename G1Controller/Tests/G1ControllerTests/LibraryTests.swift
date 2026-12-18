import AppKit
import SwiftUI
import XCTest
@testable import G1Controller

/// All fixtures live in a new private temporary directory. There is no camera,
/// network, controller, Application Support or screen-content dependency.
final class LibraryTests: XCTestCase {
    private func workspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try TapeStore.directory(url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixture(_ name: String = "指尖接触", group: String = "未分组", offset: Double = 0) -> Tape {
        Tape(id: UUID(), name: name, group: group, notes: "观察两侧食指的变化",
             created: Date(timeIntervalSince1970: 1_797_286_500 + offset),
             duration: 0, simulated: true, source: "离线演示")
    }

    private func point(_ time: Double) -> TapePoint {
        let s = Snapshot.preview
        return TapePoint(t: time, joints: s.joints, rpy: s.rpy, handLeft: s.handLeft,
            handRight: s.handRight, touchLeft: [21, 35, nil, 8, 3], touchRight: [1, 5, 4, 2, 0],
            touchUnit: "%", touchSource: "simulation", mode: "hold", tick: 41,
            handAgeMs: 8, touchAgeMs: 22, feedbackAgeMs: 5, sample: 5, epoch: 7)
    }

    private func writeJSON(_ rows: [Any], to url: URL) throws {
        var data = Data()
        for row in rows {
            data.append(try JSONSerialization.data(withJSONObject: row))
            data.append(10)
        }
        try data.write(to: url)
    }

    func testRoundTripAndChannelGaps() throws {
        let root = try workspace()
        let writer = try TapeWriter(root: root, tape: fixture())
        try writer.push(TapePoint(t: 1.0))
        var p = point(0)
        p.touchRawLeft = [[92, 33], nil, nil, nil, nil]
        try writer.push(p)
        for id in LibraryCamera.allCases {
            try writer.push(id.rawValue, CameraTestCard.jpeg(id, tick: 8), 0.01)
        }
        let tape = try writer.finish(2, interrupted: false, dropped: 1)
        XCTAssertEqual(try TapeStore.list(root), [tape])
        XCTAssertEqual(tape.sampleCount, 2)
        XCTAssertEqual(tape.touchCount, 1)
        XCTAssertEqual(tape.handCount, 1)
        XCTAssertEqual(tape.jointCount, 1)
        XCTAssertEqual(tape.dropped, 1)
        XCTAssertEqual(tape.cameraCounts, ["front": 1, "left": 1, "right": 1])
        let data = try TapeStore.playback(writer.folder)
        XCTAssertEqual(data.recordedCameras, [.front, .left, .right])
        XCTAssertEqual(data.samples.map(\.t), [0, 1])
        let sample = try XCTUnwrap(data.sample(at: 0.28))
        XCTAssertEqual(sample.joints?.count, 29)
        XCTAssertNil(sample.touchLeft?[2])
        XCTAssertEqual(sample.touchRight?[4], 0)
        XCTAssertEqual(sample.touchRawLeft?[0], [92, 33])
        XCTAssertNil(data.sample(at: 0.281))
        XCTAssertNil(data.sample(at: 1)?.joints)
        XCTAssertNil(data.sample(at: 1)?.touchRight)
        for id in LibraryCamera.allCases {
            let url = try XCTUnwrap(data.frame(at: 0.33, camera: id.rawValue))
            XCTAssertEqual(url.lastPathComponent, "00000001.jpg")
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, id.rawValue)
            XCTAssertNil(data.frame(at: 0.35, camera: id.rawValue))
        }
        XCTAssertNil(data.frame(at: 0, camera: "../"))
    }

    func testRejectInvalidSamplesAndPaths() throws {
        let root = try workspace()
        let writer = try TapeWriter(root: root, tape: fixture())
        XCTAssertThrowsError(try writer.push(TapePoint(t: -0.01)))
        XCTAssertThrowsError(try writer.push(TapePoint(t: 0, joints: [1])))
        XCTAssertThrowsError(try writer.push(TapePoint(t: 0, handLeft: [1])))
        XCTAssertThrowsError(try writer.push(TapePoint(t: 0, touchRight: [nil])))
        XCTAssertThrowsError(try writer.push("front", Data([0, 1, 2]), 0))
        XCTAssertThrowsError(try writer.push("../", Data([0xff, 0xd8]), 0))
        try writer.push(point(0))
        let tape = try writer.finish(1, interrupted: false)
        let index = writer.folder.appendingPathComponent("frames.jsonl")
        try writeJSON([["t": 0, "camera": "../", "index": 1]], to: index)
        XCTAssertThrowsError(try TapeStore.playback(writer.folder))
        try writeJSON([["t": 0, "camera": "front", "index": 0]], to: index)
        XCTAssertThrowsError(try TapeStore.playback(writer.folder))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: writer.folder)
        XCTAssertThrowsError(try TapeStore.playback(alias))
        XCTAssertEqual(try TapeStore.list(root).map(\.id), [tape.id])
    }

    func testRecoverySkipsOnlyAnIncompleteLastLine() throws {
        let root = try workspace()
        let writer = try TapeWriter(root: root, tape: fixture())
        let incomplete = writer.tape
        try writer.push(point(0.2))
        _ = try writer.finish(0.2, interrupted: true)
        try TapeStore.save(incomplete, writer.folder.appendingPathComponent("tape.json"))
        let file = writer.folder.appendingPathComponent("samples.jsonl")
        let original = try Data(contentsOf: file)
        try (original + Data("{".utf8)).write(to: file)
        XCTAssertThrowsError(try TapeStore.playback(writer.folder))
        XCTAssertEqual(try TapeStore.playback(writer.folder, recover: true).samples.count, 1)
        let recovered = try XCTUnwrap(TapeStore.list(root).first)
        XCTAssertTrue(recovered.interrupted)
        XCTAssertEqual(recovered.sampleCount, 1)
        XCTAssertEqual(recovered.duration, 0.2)
        try (Data("{\n".utf8) + original).write(to: file)
        XCTAssertThrowsError(try TapeStore.playback(writer.folder, recover: true))
    }

    func testNativeImportMakesAnIndependentCopyAndRejectsDuplicate() throws {
        let root = try workspace()
        let writer = try TapeWriter(root: root.appendingPathComponent("source"), tape: fixture())
        try writer.push(point(0.12))
        let jpeg = try CameraTestCard.jpeg(.left, tick: 2)
        try writer.push("left", jpeg, 0.13)
        let source = try writer.finish(1.3, interrupted: false)
        let destination = root.appendingPathComponent("destination")
        let copied = try TapeImport.ingest(writer.folder, root: destination, existing: [])
        XCTAssertEqual(copied, source)
        XCTAssertThrowsError(try TapeImport.ingest(writer.folder, root: destination, existing: [copied]))
        try FileManager.default.removeItem(at: writer.folder)
        let data = try TapeStore.playback(destination.appendingPathComponent(copied.id.uuidString))
        let image = try XCTUnwrap(data.frame(at: 0.12, camera: "left"))
        XCTAssertEqual(try Data(contentsOf: image), jpeg)
        XCTAssertEqual(data.sample(at: 0.13)?.touchLeft?[1], 35)
    }

    func testPairedImportKeepsOffsetsAndMissingChannels() throws {
        let temp = try workspace()
        let destination = temp.appendingPathComponent("library")
        let source = temp.appendingPathComponent("touch-synthetic")
        let pair = source.appendingPathComponent("pair-0001")
        try TapeStore.directory(pair)
        let q = Snapshot.neutral
        let body: [String: Any] = ["t": 3.0, "source": "body", "q": q, "tick": 34]
        let left: [String: Any] = ["t": 3.03, "source": "left", "q": [0.1, 0.2, 0, 0, 0, 0]]
        let stale: [String: Any] = ["t": 2.5, "source": "right", "q": [1, 1, 1, 1, 1, 1]]
        try writeJSON([[stale, body, left]], to: source.appendingPathComponent("feedback.jsonl"))
        try writeJSON([["t": 3.0, "epoch": 1_797_286_500, "q": q, "offset_ms": ["front": 45.0]]],
                      to: pair.appendingPathComponent("state.json"))
        try CameraTestCard.jpeg(.front, tick: 0).write(to: pair.appendingPathComponent("front.jpg"))
        let tape = try TapeImport.ingest(source, root: destination, existing: [])
        XCTAssertEqual(tape.group, "桌面标定")
        XCTAssertEqual(tape.cameraCounts, ["front": 1])
        XCTAssertEqual(tape.touchCount, 0)
        XCTAssertThrowsError(try TapeImport.ingest(source, root: destination, existing: [tape]))
        let data = try TapeStore.playback(destination.appendingPathComponent(tape.id.uuidString))
        XCTAssertEqual(try XCTUnwrap(data.frames["front"]?.first?.t), 0.045, accuracy: 0.0001)
        let sample = try XCTUnwrap(data.sample(at: 0.035))
        XCTAssertEqual(sample.joints, q)
        XCTAssertEqual(sample.handLeft?[0], 0.1)
        XCTAssertEqual(try XCTUnwrap(sample.handAgeMs), 30, accuracy: 0.001)
        XCTAssertNil(sample.handRight)
        XCTAssertNil(sample.touchLeft)
    }

    func testIndexedImportDoesNotInventCamerasOrTouch() throws {
        let temp = try workspace()
        let source = temp.appendingPathComponent("sdk-test")
        let destination = temp.appendingPathComponent("library")
        let body = source.appendingPathComponent("robot/body")
        try TapeStore.directory(body)
        let motors = Snapshot.neutral.map { ["q": $0, "dq": 0.02] }
        try writeJSON([["robot_monotonic_ns": 4_500_000_000, "robot_unix_ns": 1_797_286_500_000_000_000,
                        "motors": motors, "tick": 45]], to: body.appendingPathComponent("index.jsonl"))
        let tape = try TapeImport.ingest(source, root: destination, existing: [])
        let data = try TapeStore.playback(destination.appendingPathComponent(tape.id.uuidString))
        XCTAssertEqual(data.sample(at: 0)?.dq, [Double](repeating: 0.02, count: 29))
        XCTAssertNil(data.sample(at: 0)?.touchLeft)
        XCTAssertTrue(data.frames.isEmpty)
    }

    @MainActor func testMetadataPersistsAcrossReload() async throws {
        let root = try workspace()
        let writer = try TapeWriter(root: root, tape: fixture())
        try writer.push(point(0.1))
        let tape = try writer.finish(0.1, interrupted: false)
        let library = RecordingLibrary(root: root)
        library.addGroup("标定")
        library.addGroup("待整理")
        library.update(tape.id, name: "左腕复查", group: "标定", notes: "第一行\n第二行")
        library.renameGroup("标定", to: "触觉标定")
        let relaunched = RecordingLibrary(root: root)
        XCTAssertTrue(relaunched.groups.contains("触觉标定"))
        XCTAssertTrue(relaunched.groups.contains("待整理"))
        XCTAssertFalse(relaunched.groups.contains("标定"))
        let entry = try XCTUnwrap(relaunched.tapes.first)
        XCTAssertEqual(entry.id, tape.id)
        XCTAssertEqual(entry.name, "左腕复查")
        XCTAssertEqual(entry.notes, "第一行\n第二行")
        XCTAssertEqual(entry.group, "触觉标定")
        let data = try await relaunched.playback(tape.id)
        XCTAssertEqual(data.samples.first?.sample, 5)
    }

    @MainActor func testBothArmsAndHandsRoundTripWithoutMirroring() async throws {
        let writer = try TapeWriter(root: workspace(), tape: fixture())
        var state = Snapshot.preview
        let left = [0.0, 0.01, 0.02, 0.03, 0.04, 0.05]
        let right = [1.0, 0.91, 0.92, 0.93, 0.94, 0.95]
        var joints = Snapshot.neutral
        let originalRight = Array(joints[22...28])
        state.handLeft = left
        state.handRight = right
        try writer.push(state.point(at: 0))
        for i in 0..<7 { joints[15 + i] = Double(i + 1) * 0.04 }
        state.joints = joints
        state.q = Array(joints[15...28])
        state.sample += 1
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoded = try Snapshot.decode(encoder.encode(state))
        try writer.push(decoded.point(at: 0.5))
        let tape = try writer.finish(0.5, interrupted: false)
        XCTAssertEqual(tape.handCount, 2)
        let data = try TapeStore.playback(writer.folder)
        let player = LibraryPlayhead(data: data, duration: tape.duration, sourceRates: [:])
        player.seek(to: 0.5)
        let point = try XCTUnwrap(player.sample)
        let recorded = try XCTUnwrap(point.joints)
        XCTAssertEqual(LibraryAxisPair.arms.map(\.left), Array(15...21))
        XCTAssertEqual(LibraryAxisPair.arms.map(\.right), Array(22...28))
        XCTAssertEqual(LibraryAxisPair.arms.map { recorded[$0.left] }, Array(joints[15...21]))
        XCTAssertEqual(LibraryAxisPair.arms.map { recorded[$0.right] }, originalRight)
        XCTAssertEqual(RecordedHandPositions(point).left, left)
        XCTAssertEqual(RecordedHandPositions(point).right, right)
        XCTAssertEqual(point.touchLeft, state.touchLeft)
        XCTAssertEqual(point.touchRight, state.touchRight)
    }

    func testHandChangesAndLossDoNotWaitForNewBodySample() {
        var state = Snapshot.preview
        let start = state.point(at: 0)
        state.handAgeMs = 20
        XCTAssertFalse(state.point(at: 0.02).shouldRecord(after: start))
        state.handLeft?[1] = 0.99
        let leftMove = state.point(at: 0.04)
        XCTAssertEqual(start.sample, leftMove.sample)
        XCTAssertTrue(leftMove.shouldRecord(after: start))
        XCTAssertEqual(leftMove.handRight, start.handRight)
        state.handRight = nil
        let rightLost = state.point(at: 0.06)
        XCTAssertTrue(rightLost.shouldRecord(after: leftMove))
        XCTAssertNil(RecordedHandPositions(rightLost).right)
        XCTAssertEqual(RecordedHandPositions(rightLost).left?[1], 0.99)
        XCTAssertTrue(RecordedHandPositions(rightLost).label(recorded: true).contains("右手无数据"))
        state.handAgeMs = 250
        let stale = state.point(at: 0.08)
        XCTAssertTrue(stale.shouldRecord(after: rightLost))
        XCTAssertNil(stale.handLeft)
        XCTAssertNil(stale.handRight)
        XCTAssertEqual(RecordedHandPositions(stale).label(recorded: true), "此时无有效电机采样")
        XCTAssertEqual(RecordedHandPositions(nil).label(recorded: false), "未录制电机位置")
        state.touchRight?[2] = 0
        XCTAssertTrue(state.point(at: 0.1).shouldRecord(after: stale))
        state.handAgeMs = 0
        state.handRight = Array(repeating: 0, count: 6)
        state.handLeft = nil
        let recovered = RecordedHandPositions(state.point(at: 0.11))
        XCTAssertNil(recovered.left)
        XCTAssertEqual(recovered.right, Array(repeating: 0, count: 6))
        XCTAssertTrue(recovered.label(recorded: true).contains("左手无数据"))
    }

    func testRepeatedHandTimestampsDoNotHideLaterMotorSamples() throws {
        let root = try workspace()
        let source = root.appending(path: "paired")
        let output = root.appending(path: "library")
        try TapeStore.directory(source)
        let old: [String: Any] = ["t": 1.0, "source": "left", "q": Array(repeating: 0, count: 6)]
        let left: [String: Any] = ["t": 2.01, "source": "left", "q": [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]]
        let right: [String: Any] = ["t": 1.97, "source": "right", "q": [0.6, 0.5, 0.4, 0.3, 0.2, 0.1]]
        let body: [String: Any] = ["t": 2.0, "source": "body", "q": Snapshot.neutral]
        try writeJSON([[old, old, right, body, left]], to: source.appending(path: "feedback.jsonl"))
        let tape = try TapeImport.ingest(source, root: output, existing: [])
        let data = try TapeStore.playback(output.appending(path: tape.id.uuidString))
        let hands = RecordedHandPositions(data.sample(at: 0))
        XCTAssertEqual(hands.left, left["q"] as? [Double])
        XCTAssertEqual(hands.right, right["q"] as? [Double])
        XCTAssertEqual(tape.handCount, 1)
    }

    func testTimeFormatting() {
        XCTAssertEqual(LibraryTime.string(0), "00:00")
        XCTAssertEqual(LibraryTime.string(60.005, precise: true), "01:00.005")
        XCTAssertEqual(LibraryTime.string(3661), "1:01:01")
        XCTAssertEqual(LibraryTime.string(.nan), "—")
    }

    func testOpeningCursorAndSteppingPreserveSensorLeadIn() throws {
        let folder = try workspace()
        let timeline = TapePlayback(folder: folder, samples: [point(0), point(0.5), point(1.08)], frames: [
            "front": [TapeFrame(t: 0.12, camera: "front", index: 1), TapeFrame(t: 1, camera: "front", index: 2)],
            "left": [TapeFrame(t: 1.06, camera: "left", index: 1)],
            "right": [TapeFrame(t: 1.08, camera: "right", index: 1)]
        ])
        XCTAssertEqual(timeline.firstImageTime, 1.08)
        XCTAssertEqual(timeline.adjacent(to: 1.08, next: false), 1.06)
        XCTAssertEqual(timeline.adjacent(to: 1.06, next: true), 1.08)
        XCTAssertNil(timeline.adjacent(to: 1.08, next: true))
        XCTAssertEqual(timeline.adjacent(to: 0.12, next: false), 0)
        XCTAssertNil(timeline.adjacent(to: 0, next: false))
        XCTAssertNotNil(timeline.sample(at: 0))
        let sensors = TapePlayback(folder: folder, samples: [point(0)], frames: [:])
        XCTAssertEqual(sensors.firstImageTime, 0)
    }

    @MainActor func testLibraryPreview() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["G1_LIBRARY_PREVIEW_OUTPUT"] else {
            throw XCTSkip("Set G1_LIBRARY_PREVIEW_OUTPUT to render the synthetic library fixture.")
        }
        let root = try workspace()
        let items = [
            fixture("可乐瓶抓放 · 第 3 次", group: "桌面抓放"),
            fixture("可乐瓶抓放 · 第 2 次", group: "桌面抓放", offset: -140),
            fixture("左手接近瓶身", group: "桌面抓放", offset: -225),
            fixture("腕部视野校验", group: "相机标定", offset: -350)
        ]
        for (n, tape) in items.enumerated() {
            let writer = try TapeWriter(root: root, tape: tape)
            try writer.push(point(0))
            try writer.push(point(2.25))
            try writer.push(point(2.3))
            let cameras = n == 0 && env["G1_LIBRARY_PREVIEW_LEGACY"] != "1" ? [LibraryCamera.front] : LibraryCamera.allCases
            for (i, id) in cameras.enumerated() {
                let t = 2.225 + Double(i) * 0.013
                try writer.push(id.rawValue, CameraTestCard.jpeg(id, tick: 10 + 23 * n + i * 14), t)
            }
            _ = try writer.finish(12.5 + Double(n), interrupted: false)
        }
        let archive = RecordingLibrary(root: root)
        archive.selection = items.first?.id
        let width = Double(env["G1_LIBRARY_PREVIEW_WIDTH"] ?? "") ?? 920
        let height = Double(env["G1_LIBRARY_PREVIEW_HEIGHT"] ?? "") ?? 670
        _ = NSApplication.shared
        let view = LibraryPanel().environmentObject(archive)
            .frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: env["G1_LIBRARY_PREVIEW_DARK"] == "1" ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(650))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let file = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try file.write(to: URL(fileURLWithPath: out), options: .atomic)
    }
}
