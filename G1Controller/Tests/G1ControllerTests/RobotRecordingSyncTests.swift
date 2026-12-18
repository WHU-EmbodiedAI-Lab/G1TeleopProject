import XCTest
@testable import G1Controller

final class RobotRecordingSyncTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try TapeStore.directory(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func fixture(_ kind: String = "emergency") -> RobotRecordingItem {
        RobotRecordingItem(id: UUID(), kind: kind, created: kind == "manual" ? 1798000100 : 1798000000,
                           frames: ["front": 1, "left": 1, "right": 1], samples: 1, complete: true)
    }

    private static func ready(_ item: RobotRecordingItem) -> [String: Any] {
        ["id": item.id.uuidString.lowercased(), "created": item.created, "kind": item.kind,
         "source": "mac", "frames": item.frames, "samples": item.samples,
         "complete": item.complete, "missing": [String](), "duration": 1, "dropped": 0]
    }

    private static func page(_ rows: [RobotRecordingItem], more: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["items": rows.map(ready), "more": more])
    }

    private static func part(_ file: Int, _ path: String, _ data: Data, offset: Int = 0,
                             size: Int? = nil) -> [String: Any] {
        ["file": file, "path": path, "data": data.base64EncodedString(),
         "offset": offset, "size": size ?? data.count]
    }

    private static func block(_ id: UUID, _ parts: [[String: Any]], next: Int, offset: Int = 0,
                              done: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "parts": parts,
            "next_file": next, "next_offset": offset, "done": done])
    }

    func testResumeTruncatesUncheckpointedBytesAndRecordsReceipt() async throws {
        let root = try workspace(), item = fixture()
        let cache = RobotRecordingCache(root: root)
        let start = try await cache.prepare(item)
        let a = try Self.block(item.id, [Self.part(0, "ready.json", Data([1, 2]), size: 4)], next: 0, offset: 2)
        _ = try await cache.advance(item, from: start) { _, _ in a }
        let file = root.appending(path: item.id.uuidString + "/ready.json")
        try Data([1, 2, 9, 9, 9]).write(to: file)
        let again = RobotRecordingCache(root: root)
        let checkpoint = try await again.prepare(item)
        XCTAssertEqual(checkpoint.file, 0)
        XCTAssertEqual(checkpoint.offset, 2)
        let b = try Self.block(item.id, [Self.part(0, "ready.json", Data([3, 4]), offset: 2, size: 4)], next: 1)
        let cursor = try await again.advance(item, from: checkpoint) { action, body in
            XCTAssertEqual(action, "read")
            let request = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            XCTAssertEqual(request?["offset"] as? Int, 2)
            return b
        }
        XCTAssertEqual(cursor.file, 1)
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3, 4]))
        try await again.acknowledge(item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let reconnected = RobotRecordingCache(root: root)
        let rows = try await reconnected.catalog { _, _ in try Self.page([item]) }
        XCTAssertTrue(rows.isEmpty)
    }

    func testRejectsTamperingWithoutAdvancingCheckpoint() async throws {
        let root = try workspace(), item = fixture()
        let cache = RobotRecordingCache(root: root)
        let cursor = try await cache.prepare(item)
        let bytes = Data([0, 1, 2])
        let normal = Self.part(0, "ready.json", bytes)
        for block in try [
            Self.block(UUID(), [normal], next: 1),
            Self.block(item.id, [], next: 0),
            Self.block(item.id, [Self.part(0, "../outside", bytes)], next: 1),
            Self.block(item.id, [Self.part(1, "sensors.jsonl", bytes)], next: 2),
            Self.block(item.id, [Self.part(0, "ready.json", bytes, offset: 1)], next: 1),
            Self.block(item.id, [normal], next: 1, done: true),
            Self.block(item.id, [normal], next: 2)
        ] {
            do {
                _ = try await cache.advance(item, from: cursor) { _, _ in block }
                XCTFail("Accepted invalid cursor or path")
            } catch {}
        }
        let restored = try await cache.prepare(item)
        XCTAssertEqual(restored.file, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "outside").path))
        let file = root.appending(path: item.id.uuidString + "/ready.json")
        try FileManager.default.removeItem(at: file)
        let original = root.appending(path: "original")
        try Data([42]).write(to: original)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: original)
        let good = try Self.block(item.id, [normal], next: 1)
        do {
            _ = try await cache.advance(item, from: cursor) { _, _ in good }
            XCTFail("Followed a symlink")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: original), Data([42]))
    }

    func testPaginationAndEmergencyPriority() async throws {
        let cache = RobotRecordingCache(root: try workspace())
        let manual = fixture("manual"), stop = fixture()
        let rows = try await cache.catalog { action, body in
            XCTAssertEqual(action, "list")
            let request = try JSONDecoder().decode([String: Int].self, from: body)
            if request["page"] == 0 { return try Self.page([manual], more: true) }
            XCTAssertEqual(request["page"], 1)
            return try Self.page([manual, stop])
        }
        XCTAssertEqual(rows.map(\.id), [stop.id, manual.id])
    }

    @MainActor func testAutomaticSyncPopulatesEmergencyRecordingAndAllCameras() async throws {
        let root = try workspace(), item = fixture()
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let sample = try JSONEncoder().encode(TapePoint(t: 0, joints: Snapshot.neutral))
        var parts = [
            Self.part(0, "ready.json", try JSONSerialization.data(withJSONObject: Self.ready(item))),
            Self.part(1, "sensors.jsonl", Data(#"{"t":0,"telemetry":"#.utf8) + sample + Data("}".utf8))
        ]
        var images = Data()
        for (i, camera) in LibraryCamera.allCases.enumerated() {
            let path = try item.path(at: i + 3)
            images.append(try JSONSerialization.data(withJSONObject: ["camera": camera.rawValue, "path": path, "t": 0]))
            images.append(10)
            parts.append(Self.part(i + 3, path, try CameraTestCard.jpeg(camera, tick: 0)))
        }
        parts.insert(Self.part(2, "images.jsonl", images), at: 2)
        let listing = try Self.page([item])
        let block = try Self.block(item.id, parts, next: 6, done: true)
        let task = Task {
            await sync.run(archive: archive) { action, _ in action == "list" ? listing : block }
        }
        for _ in 0..<100 {
            if sync.failed || (!sync.busy && archive.hasRobotRecording(item.id)) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let status = sync.status
        task.cancel()
        await task.value
        XCTAssertTrue(status?.contains("急停保存") == true, status ?? "No status")
        XCTAssertEqual(archive.tapes.count, 1)
        let tape = try XCTUnwrap(archive.tapes.first)
        XCTAssertEqual(tape.robot?.kind, .emergency)
        XCTAssertEqual(tape.cameraCounts, item.frames)
        XCTAssertEqual(tape.jointCount, 1)
        XCTAssertFalse(sync.busy)
    }
}
