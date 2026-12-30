import AppKit
import XCTest
@testable import G1Controller

/// A PC2-shaped fixture, independent of a robot, a camera or a real library.
final class RobotTapeTests: XCTestCase {
    private func workspace() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try TapeStore.directory(path)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path
    }

    private func episode(_ path: URL, kind: String = "emergency", partial: Bool = false) throws -> URL {
        let folder = path.appending(path: "source")
        try TapeStore.directory(folder.appending(path: "colors"))
        let header: [String: Any] = [
            "kind": kind, "source": "vision", "id": UUID().uuidString.lowercased(),
            "duration": 0.15, "created": 1_797_286_500, "samples": 1, "dropped": 0,
            "frames": ["front": 1, "left": 2, "right": partial ? 0 : 1],
            "complete": !partial, "missing": partial ? ["right"] : [], "aligned": 1
        ]
        try JSONSerialization.data(withJSONObject: header).write(to: folder.appending(path: "ready.json"))
        let hand = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]
        let telemetry: [String: Any] = [
            "t": 0.1, "joints": Array(repeating: 0.9, count: 29),
            "handLeft": hand, "handRight": hand, "handRightDQ": hand,
            "touchLeft": [0, 1, 2, 3, 4], "touchRight": [9, 8, 7, 6, 5],
            "extra": ["motor": ["temperature": 37]]
        ]
        let sample: [String: Any] = ["t": 0.1, "telemetry": telemetry, "actions": ["target": hand]]
        try JSONSerialization.data(withJSONObject: sample).write(to: folder.appending(path: "sensors.jsonl"))
        var index = Data()
        for (i, camera) in LibraryCamera.allCases.enumerated() {
            if partial && camera == .right { continue }
            for tick in 0...(camera == .left ? 1 : 0) {
                let image = "colors/00000\(tick)_color_\(i).jpg"
                let row: [String: Any] = [
                    "camera": camera.rawValue, "path": image, "t": tick == 0 ? 0.0 : 0.15
                ]
                // This fixture mutates literal path components in the JSONL below.
                index.append(try JSONSerialization.data(withJSONObject: row, options: .withoutEscapingSlashes))
                index.append(10)
                try CameraTestCard.jpeg(camera, tick: tick).write(to: folder.appending(path: image))
            }
        }
        try index.write(to: folder.appending(path: "images.jsonl"))
        return folder
    }

    @MainActor func testEmergencyOriginSurvivesConcurrentSyncEditsAndReimport() async throws {
        let root = try workspace()
        let library = root.appending(path: "library")
        let source = try episode(root)
        let archive = RecordingLibrary(root: library)
        async let a = archive.ingestRobot(source)
        async let b = archive.ingestRobot(source)
        let (first, second) = try await (a, b)
        XCTAssertEqual(first, second)
        XCTAssertEqual(archive.tapes, [first])
        XCTAssertTrue(archive.hasRobotRecording(first.id))
        XCTAssertTrue(first.isEmergency)
        XCTAssertTrue(first.usesCameraCalibration)
        XCTAssertEqual(first.cameraCounts, ["front": 1, "left": 2, "right": 1])
        XCTAssertEqual(first.handCount, 1)
        XCTAssertEqual(first.touchCount, 1)
        let playback = try await archive.playback(first.id)
        XCTAssertEqual(playback.recordedCameras, [.front, .left, .right])
        let point = try XCTUnwrap(playback.sample(at: 0.1))
        XCTAssertEqual(point.joints?.count, 29)
        XCTAssertEqual(point.handLeft?.count, 6)
        XCTAssertEqual(point.handRightDQ?.last, 0.6)
        XCTAssertEqual(point.touchRight?[0], 9)
        let raw = try XCTUnwrap(playback.frame(at: 0.15, camera: "left"))
        XCTAssertEqual(raw.lastPathComponent, "000001_color_1.jpg")
        let retained = library.appending(path: first.id.uuidString)
        for file in ["ready.json", "sensors.jsonl", "images.jsonl", "colors/" + raw.lastPathComponent] {
            XCTAssertEqual(try Data(contentsOf: source.appending(path: file)),
                           try Data(contentsOf: retained.appending(path: file)))
        }
        archive.update(first.id, name: "改名", group: "测试", notes: "")
        let reopened = RecordingLibrary(root: library)
        let edited = try await reopened.ingestRobot(source)
        XCTAssertEqual(edited.name, "改名")
        XCTAssertTrue(edited.isEmergency)
        XCTAssertEqual(reopened.tapes, [edited])
        let copy = try TapeImport.ingest(retained, root: root.appending(path: "other"), existing: [])
        XCTAssertEqual(copy, edited)
    }

    @MainActor func testTrashLocalCopyPreservesSourceAndAllowsRedownload() async throws {
        let root = try workspace()
        let local = root.appending(path: "library")
        let source = try episode(root)
        let bin = root.appending(path: "trash")
        let archive = RecordingLibrary(root: local) { folder in
            try FileManager.default.moveItem(at: folder, to: bin)
        }
        let tape = try await archive.ingestRobot(source)
        await archive.moveToTrash(tape, nextSelection: nil)
        XCTAssertNil(archive.selection)
        XCTAssertTrue(archive.robotRecordingIDs.isEmpty)
        XCTAssertTrue(try TapeStore.list(local).isEmpty)
        XCTAssertEqual(try TapeStore.read(Tape.self, bin.appending(path: "tape.json")), tape)
        let downloaded = try await archive.ingestRobot(source)
        XCTAssertEqual(downloaded.id, tape.id)
        XCTAssertTrue(archive.hasRobotRecording(tape.id))
    }

    @MainActor func testFailedTrashKeepsSelectionAndFiles() async throws {
        let root = try workspace()
        let local = root.appending(path: "library")
        let source = try episode(root)
        let archive = RecordingLibrary(root: local) { _ in throw TapeError.invalid }
        let tape = try await archive.ingestRobot(source)
        await archive.moveToTrash(tape, nextSelection: nil)
        XCTAssertEqual(archive.selection, tape.id)
        XCTAssertEqual(archive.tapes, [tape])
        XCTAssertEqual(try TapeStore.list(local), [tape])
        XCTAssertNil(archive.trashing)
        XCTAssertNotNil(archive.notice)
    }

    func testManualRecordingDoesNotInventMissingCameras() throws {
        let root = try workspace()
        let source = try episode(root, kind: "manual", partial: true)
        let tape = try TapeImport.ingest(source, root: root, existing: [])
        XCTAssertFalse(tape.isEmergency)
        XCTAssertEqual(tape.robot?.origin, "Vision Pro")
        XCTAssertEqual(tape.robot?.complete, false)
        XCTAssertEqual(tape.robot?.missing, ["right"])
        let data = try TapeStore.playback(root.appending(path: tape.id.uuidString))
        XCTAssertEqual(data.recordedCameras, [.front, .left])
        XCTAssertNil(data.frame(at: 0, camera: "right"))
    }

    func testInvalidFilesLeaveNoLibraryEntry() throws {
        let root = try workspace()
        let source = try episode(root)
        let library = root.appending(path: "library")
        let index = source.appending(path: "images.jsonl")
        let text = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(text.contains("colors/"))
        for invalid in [text.replacingOccurrences(of: "colors/", with: "../"), text + text, ""] {
            try Data(invalid.utf8).write(to: index)
            XCTAssertThrowsError(try TapeImport.ingest(source, root: library, existing: []))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
        }
        try Data(text.utf8).write(to: index)
        let image = source.appending(path: "colors/000000_color_0.jpg")
        try FileManager.default.removeItem(at: image)
        try FileManager.default.createSymbolicLink(at: image,
            withDestinationURL: source.appending(path: "colors/000000_color_1.jpg"))
        XCTAssertThrowsError(try TapeImport.ingest(source, root: library, existing: []))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
    }

    @MainActor func testPlaybackRectifiesFromRawImageOnlyOnce() throws {
        let url = try workspace().appending(path: "frame.jpg")
        let bytes = try CameraTestCard.jpeg(.left, tick: 0)
        try bytes.write(to: url)
        let file = FrontCalibrationStore.local(for: .left).bundled.appending(path: USBCamera.left.fileName)
        let optics = try CameraOptics.decode(Data(contentsOf: file), camera: .left)
        let map = try CameraRectification(optics)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let raw = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let expected = try map.render(raw)
        let actual = try XCTUnwrap(LibraryPicture.decode(url, rectifier: map))
        XCTAssertEqual(actual.dataProvider?.data as Data?, expected.dataProvider?.data as Data?)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}
