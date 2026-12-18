import XCTest
import CoreGraphics
@testable import G1Controller

/// A controllable decoder lets tests permute seeks and slow camera completions
/// deterministically, without opening any devices or reading the user's tapes.
private actor FrameProbe {
    let block: String?
    private(set) var requests: [String] = []
    private var barrier: CheckedContinuation<Void, Never>?
    var waiting: Bool { barrier != nil }

    init(block: String? = nil) { self.block = block }

    func request(_ url: URL) async -> CGImage? {
        let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
        requests.append(name)
        if name == block { await withCheckedContinuation { barrier = $0 } }
        return nil
    }

    func release() {
        barrier?.resume()
        barrier = nil
    }
}

private final class PlaybackTime {
    var now = 0.0
}

final class LibraryPlaybackTests: XCTestCase {
    private func fixture(_ times: [Double], cameras: [String] = TapeStore.cameras) -> TapePlayback {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let frames = Dictionary(uniqueKeysWithValues: cameras.map { name in
            (name, times.enumerated().map { TapeFrame(t: $1, camera: name, index: $0 + 1) })
        })
        let points = times.enumerated().map { index, t in
            TapePoint(t: t, joints: Array(repeating: t, count: 29), touchLeft: [t, nil, t, t, t],
                      touchUnit: "raw_count", tick: index + 1)
        }
        return TapePlayback(folder: folder, samples: points, frames: frames)
    }

    @MainActor private func waitFor(_ condition: () async -> Bool,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            if ContinuousClock.now >= limit {
                XCTFail("Playback did not settle", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func testSourceRatesUsePositiveIntervalsAndExcludeMissingData() throws {
        let data = fixture([0, 0.19, 0.19, 0.39, 0.59, 2.59], cameras: ["front"])
        XCTAssertEqual(try XCTUnwrap(data.sourceRates["front"]), 5, accuracy: 0.0001)
        XCTAssertNil(data.sourceRates["right"])
        XCTAssertTrue(fixture([1, 1]).sourceRates.isEmpty)
        XCTAssertTrue(fixture([]).sourceRates.isEmpty)
        XCTAssertEqual(LibraryTime.rate(5.02), "5 fps")
        XCTAssertEqual(LibraryTime.rate(12.51), "12.5 fps")
    }

    @MainActor func testSensorOnlyClockDragAndPlaybackRate() async {
        let data = fixture([0, 0.2, 0.5, 1.5, 2], cameras: [])
        let time = PlaybackTime()
        let player = LibraryPlayhead(data: data, duration: 2, sourceRates: [:], clock: { time.now })
        player.seek(to: 0)
        player.play()
        time.now = 0.2
        player.tick()
        XCTAssertEqual(player.sample?.tick, 2)
        player.changeSpeed(to: 2)
        time.now = 0.35
        player.tick()
        XCTAssertEqual(player.cursor, 0.5, accuracy: 0.0001)
        player.drag(to: 1)
        XCTAssertFalse(player.playing)
        XCTAssertNil(player.sample)
        time.now = 4
        player.endDrag(at: 1.5)
        XCTAssertTrue(player.playing)
        XCTAssertEqual(player.sample?.touchLeft?.first, .some(1.5))
        time.now = 6
        player.tick()
        XCTAssertEqual(player.cursor, 2)
        XCTAssertFalse(player.playing)
        player.play()
        XCTAssertEqual(player.cursor, 0)
        player.pause()
        player.drag(to: 0.1)
        player.endDrag(at: 0.5)
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.cursor, 0.5)
        player.seek(to: .nan)
        XCTAssertEqual(player.cursor, 0.5)
        player.seek(to: -4)
        XCTAssertEqual(player.cursor, 0)
    }

    @MainActor func testSlowWristAndRapidScrubCommitOnlyTheLastGroup() async throws {
        let data = fixture([0, 1, 2, 3])
        let probe = FrameProbe(block: "left/00000002.jpg")
        let player = LibraryPlayhead(data: data, duration: 4, sourceRates: data.sourceRates,
                                     decode: { await probe.request($0) })
        player.seek(to: 0)
        try await waitFor { player.presented }
        player.drag(to: 1)
        try await waitFor { await probe.waiting }
        for _ in 0..<100 { player.drag(to: 2) }
        player.endDrag(at: 3)
        XCTAssertEqual(player.position, 3)
        XCTAssertEqual(player.cursor, 0)
        XCTAssertEqual(player.sample?.tick, 1)
        XCTAssertEqual(player.pictures.values.map { $0.frame.index }, [1, 1, 1])
        await probe.release()
        try await waitFor { player.seeking == nil }
        XCTAssertEqual(player.cursor, 3)
        XCTAssertEqual(player.sample?.joints?.first, 3)
        XCTAssertEqual(player.sample?.touchLeft?[0], 3)
        XCTAssertEqual(player.pictures.values.map { $0.frame.index }, [4, 4, 4])
        let calls = await probe.requests
        XCTAssertFalse(calls.contains { $0.hasSuffix("00000003.jpg") })
        XCTAssertEqual(calls.count, 9)
        player.seek(to: 3.8)
        XCTAssertTrue(player.pictures.isEmpty)
        XCTAssertNil(player.sample)
    }

    @MainActor func testPrefetchedPlaybackDoesNotRedecodeRepeatedFrames() async throws {
        let data = fixture([0, 0.2, 0.4])
        let probe = FrameProbe()
        let time = PlaybackTime()
        let player = LibraryPlayhead(data: data, duration: 1, sourceRates: data.sourceRates,
                                     clock: { time.now }, decode: { await probe.request($0) })
        player.seek(to: 0)
        try await waitFor { player.presented }
        player.play()
        try await waitFor { await probe.requests.count == 6 }
        for n in 1...12 {
            time.now = Double(n) / 30
            player.tick()
            try await waitFor { player.cursor == time.now }
            for camera in TapeStore.cameras {
                XCTAssertEqual(player.pictures[camera]?.frame.index, data.frameSample(at: time.now, camera: camera)?.index)
            }
            XCTAssertEqual(player.sample?.tick, data.sample(at: time.now)?.tick)
        }
        player.pause()
        player.seek(to: 0)
        XCTAssertNil(player.seeking)
        let calls = await probe.requests
        XCTAssertEqual(calls.count, 9)
        XCTAssertEqual(Set(calls).count, 9)
    }

    @MainActor func testPauseFreezesPresentationDuringSlowPlaybackDecode() async throws {
        let data = fixture([0, 1], cameras: ["left"])
        let time = PlaybackTime()
        let probe = FrameProbe(block: "left/00000002.jpg")
        let player = LibraryPlayhead(data: data, duration: 2, sourceRates: data.sourceRates,
                                     clock: { time.now }, decode: { await probe.request($0) })
        player.seek(to: 0)
        try await waitFor { player.presented }
        player.play()
        time.now = 1
        player.tick()
        try await waitFor { await probe.waiting }
        player.pause()
        await probe.release()
        time.now = 5
        player.tick()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(player.cursor, 0)
        XCTAssertEqual(player.pictures["left"]?.frame.index, 1)
        XCTAssertEqual(player.sample?.tick, 1)
    }

    @MainActor func testRealDecodeMissingFileAndCacheBound() async throws {
        let data = fixture([0])
        try TapeStore.directory(data.folder)
        defer { try? FileManager.default.removeItem(at: data.folder) }
        for camera in LibraryCamera.allCases {
            let url = try XCTUnwrap(data.frame(at: 0, camera: camera.rawValue))
            try TapeStore.directory(url.deletingLastPathComponent())
            if camera == .front { try CameraTestCard.jpeg(camera, tick: 4).write(to: url) }
            if camera == .left { try Data([0xff, 0xd8, 0]).write(to: url) }
        }
        let player = LibraryPlayhead(data: data, duration: 1, sourceRates: data.sourceRates)
        player.seek(to: 0)
        try await waitFor { player.presented }
        let front = try XCTUnwrap(player.pictures["front"]?.image)
        XCTAssertEqual(front.width, 848)
        XCTAssertNil(player.pictures["left"]?.image)
        XCTAssertNil(player.pictures["right"]?.image)
        XCTAssertEqual(player.pictures.count, 3)
        XCTAssertEqual(player.sample?.tick, 1)
        var cache = LibraryPictureCache()
        for i in 0..<100 {
            let frame = TapeFrame(t: Double(i), camera: "front", index: i + 1)
            cache.insert(LibraryPicture(frame: frame, image: front))
        }
        XCTAssertLessThanOrEqual(cache.count, 30)
        XCTAssertLessThanOrEqual(cache.bytes, 48 * 1024 * 1024)
        XCTAssertFalse(cache.contains(TapeFrame(t: 0, camera: "front", index: 1)))
        XCTAssertTrue(cache.contains(TapeFrame(t: 99, camera: "front", index: 100)))
    }
}
