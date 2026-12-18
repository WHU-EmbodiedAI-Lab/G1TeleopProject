import XCTest
@testable import G1Controller

final class CaptureTests:XCTestCase {
    @MainActor func testSensorsAloneRequireNoCameraAndRetainBothHands() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(root: root), app = Console(), cameras = CameraHub()
        app.demo()
        defer { app.endSession() }
        library.start(app, cameras, includeVideo: false)
        XCTAssertTrue(library.recordingSensorsOnly)
        XCTAssertFalse(cameras.recording)
        XCTAssertFalse(cameras.running)
        XCTAssertNil(cameras.onFrame)
        try await Task.sleep(for: .milliseconds(240))
        await library.finish()
        let item = try XCTUnwrap(library.tapes.first)
        XCTAssertFalse(item.interrupted)
        XCTAssertTrue(item.cameraCounts.isEmpty)
        XCTAssertGreaterThan(item.handCount, 0)
        let playback = try await library.playback(item.id)
        let sample = try XCTUnwrap(playback.samples.first)
        XCTAssertEqual(sample.handLeft, Snapshot.preview.handLeft)
        XCTAssertEqual(sample.handRight, Snapshot.preview.handRight)
        XCTAssertEqual(sample.joints?.count, 29)
        XCTAssertTrue(sample.hasTouch)
    }

    func testOnlyFreshHandAndTouchAreWritten() {
        var state=Snapshot.preview
        state.simulation=false
        state.touchSource="stark_get_touch_status.normal_force1"
        state.touchUnit="raw_count"
        state.touchLeft=[0,nil,14,22,nil]
        state.touchRight=nil
        state.touchRawLeft=state.touchLeft?.map { value in value.map { [$0] + Array(repeating: 0.0, count: 11) } }
        var point=state.point(at:0)
        XCTAssertTrue(point.hasTouch)
        XCTAssertEqual(point.touchLeft?[0],0)
        XCTAssertNil(point.touchLeft?[1])
        XCTAssertEqual(point.touchRawLeft?[2], [14] + Array(repeating: 0, count: 11))
        XCTAssertNil(point.touchRight)
        state.handAgeMs=250
        state.touchAgeMs=251
        point=state.point(at:1)
        XCTAssertNil(point.handLeft)
        XCTAssertNil(point.touchRawLeft)
        XCTAssertFalse(point.hasTouch)
        state.touchAgeMs=1
        state.touchSource=nil
        XCTAssertFalse(state.point(at:2).hasTouch)
    }
    @MainActor func testRealRecordPathUsingTestCardsAndLock() async throws {
        let root=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let archive=RecordingLibrary(root:root), app=Console(), cameras=CameraHub()
        app.demo()
        archive.start(app,cameras)
        defer { cameras.stop(); app.endSession() }
        for _ in 0..<50 {
            if cameras.frontLive { break }
            try await Task.sleep(for:.milliseconds(60))
        }
        XCTAssertTrue(archive.recording)
        XCTAssertTrue(cameras.frontLive)
        app.stop()
        XCTAssertEqual(app.snapshot?.mode,.stopped)
        try await Task.sleep(for:.milliseconds(260))
        await archive.finish()
        XCTAssertFalse(archive.recording)
        let tape=try XCTUnwrap(archive.tapes.first)
        XCTAssertTrue(tape.simulated)
        XCTAssertFalse(tape.interrupted)
        XCTAssertEqual(Set(tape.cameraCounts.keys), ["front"])
        XCTAssertFalse(archive.notice?.contains("缺失") == true)
        XCTAssertGreaterThan(tape.handCount, 1)
        XCTAssertGreaterThan(tape.touchCount,1)
        XCTAssertEqual(tape.touchCount,tape.jointCount)
        let playback=try await archive.playback(tape.id)
        XCTAssertEqual(playback.samples.last?.mode,"stopped")
        XCTAssertEqual(playback.samples.last?.touchSource,"simulation")
        XCTAssertEqual(playback.recordedCameras, [.front])
        let frame = try XCTUnwrap(playback.frames["front"]?.first)
        XCTAssertTrue(try Data(contentsOf: frame.url(in: playback.folder)).starts(with: [0xff, 0xd8]))
        for wrist in ["left", "right"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: playback.folder.appending(path: wrist).path))
        }
    }
    @MainActor func testLossEndsRecordingBeforeAnotherSourceCanStart() async throws {
        let root=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let archive=RecordingLibrary(root:root), app=Console(), cameras=CameraHub()
        app.demo()
        archive.start(app,cameras)
        try await Task.sleep(for:.milliseconds(240))
        app.endSession()
        for _ in 0..<100 {
            if !archive.recording { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertFalse(archive.recording)
        XCTAssertTrue(try XCTUnwrap(archive.tapes.first).interrupted)
        cameras.stop()
    }
}
