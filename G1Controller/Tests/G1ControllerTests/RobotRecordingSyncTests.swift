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
                           source: kind == "manual" ? "vision" : "mac_estop", duration: 1,
                           frames: ["front": 1, "left": 1, "right": 1], samples: 1, complete: true)
    }

    private static func ready(_ item: RobotRecordingItem) -> [String: Any] {
        ["id": item.id.uuidString.lowercased(), "created": item.created, "kind": item.kind,
         "source": item.source, "frames": item.frames, "samples": item.samples,
         "complete": item.complete, "missing": [String](), "duration": item.duration, "dropped": 0]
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

    func testResumeTruncatesUncheckpointedBytesAndKeepsFinishedItemVisible() async throws {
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
        await again.finish(item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        // A receipt from an older app must not hide an item removed locally.
        let received = root.appending(path: "received")
        try TapeStore.directory(received)
        try Data().write(to: received.appending(path: item.id.uuidString))
        let reconnected = RobotRecordingCache(root: root)
        let rows = try await reconnected.catalog { _, _ in try Self.page([item]) }
        XCTAssertEqual(rows.map(\.id), [item.id])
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

    func testPaginationDeduplicatesAndSortsByDate() async throws {
        let cache = RobotRecordingCache(root: try workspace())
        let manual = fixture("manual"), stop = fixture()
        let rows = try await cache.catalog { action, body in
            XCTAssertEqual(action, "list")
            let request = try JSONDecoder().decode([String: Int].self, from: body)
            if request["page"] == 0 { return try Self.page([stop], more: true) }
            XCTAssertEqual(request["page"], 1)
            return try Self.page([manual, stop])
        }
        XCTAssertEqual(rows.map(\.id), [manual.id, stop.id])
        XCTAssertEqual(rows.first?.source, manual.source)
        XCTAssertEqual(rows.first?.duration, manual.duration)
    }

    @MainActor private static func fullBlock(_ item: RobotRecordingItem) throws -> Data {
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
        return try Self.block(item.id, parts, next: 6, done: true)
    }

    @MainActor private final class Remote {
        var listing: Data
        var blocks = [UUID: Data]()
        var lists = 0
        var reads = [UUID]()

        init(_ items: [RobotRecordingItem]) throws {
            listing = try RobotRecordingSyncTests.page(items)
        }

        func fetch(_ action: String, _ body: Data) throws -> Data {
            if action == "list" { lists += 1; return listing }
            XCTAssertEqual(action, "read")
            struct Request: Decodable { let id: UUID }
            let id = try JSONDecoder().decode(Request.self, from: body).id
            reads.append(id)
            guard let block = blocks[id] else { throw LinkError.refused("recording_not_found") }
            return block
        }
    }

    @MainActor func testOnlySelectedRowsDownloadAndExistingTapesStayListed() async throws {
        let root = try workspace(), stop = fixture(), manual = fixture("manual")
        let other = fixture("manual"), unselected = fixture()
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let remote = try Remote([stop, manual, other, unselected])
        for item in [manual, stop, other] { remote.blocks[item.id] = try Self.fullBlock(item) }
        sync.connect { try await remote.fetch($0, $1) }
        XCTAssertEqual(remote.lists, 0)
        await sync.refresh(archive: archive)?.value
        XCTAssertEqual(remote.lists, 1)
        XCTAssertEqual(sync.items.count, 4)
        XCTAssertTrue(sync.selection.isEmpty)
        await sync.download(archive: archive)?.value
        XCTAssertTrue(remote.reads.isEmpty)

        sync.selection = [manual.id]
        await sync.download(archive: archive)?.value
        XCTAssertEqual(remote.reads, [manual.id])
        XCTAssertEqual(archive.tapes.map(\.id), [manual.id])
        await sync.refresh(archive: archive)?.value
        XCTAssertTrue(sync.items.contains { $0.id == manual.id })

        sync.selection = [manual.id, stop.id, other.id]
        await sync.download(archive: archive)?.value
        XCTAssertEqual(remote.reads.count, 3)
        XCTAssertEqual(Set(remote.reads), [manual.id, stop.id, other.id])
        XCTAssertEqual(archive.tapes.count, 3)
        let tape = try XCTUnwrap(archive.tapes.first { $0.id == stop.id })
        XCTAssertEqual(tape.robot?.kind, .emergency)
        XCTAssertEqual(tape.cameraCounts, stop.frames)
        XCTAssertEqual(tape.jointCount, 1)
        XCTAssertFalse(sync.busy)
    }

    @MainActor func testFailureAndReconnectRequireAnotherExplicitDownload() async throws {
        let root = try workspace(), item = fixture()
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let remote = try Remote([item])
        let fetch: RobotRecordingFetch = { try await remote.fetch($0, $1) }
        sync.connect(fetch: fetch)
        await sync.refresh(archive: archive)?.value
        sync.selection = [item.id]
        await sync.download(archive: archive)?.value
        XCTAssertTrue(sync.failed)
        XCTAssertFalse(sync.busy)
        XCTAssertEqual(remote.reads, [item.id])
        XCTAssertTrue(archive.tapes.isEmpty)

        remote.blocks[item.id] = try Self.fullBlock(item)
        sync.selection = [item.id]
        await sync.refresh(archive: archive)?.value
        XCTAssertEqual(remote.reads, [item.id])
        sync.disconnect()
        XCTAssertTrue(sync.items.isEmpty)
        XCTAssertTrue(sync.selection.isEmpty)
        sync.connect(fetch: fetch)
        await sync.refresh(archive: archive)?.value
        XCTAssertTrue(sync.selection.isEmpty)
        XCTAssertEqual(remote.reads, [item.id])
        sync.selection = [item.id]
        await sync.download(archive: archive)?.value
        XCTAssertEqual(remote.reads, [item.id, item.id])
        XCTAssertTrue(archive.hasRobotRecording(item.id))
        XCTAssertFalse(sync.failed)
    }

    @MainActor func testPauseStopsQueueAndRefreshOnlyKeepsAvailableSelections() async throws {
        let root = try workspace(), first = fixture("manual"), second = fixture()
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let remote = try Remote([first, second])
        sync.connect { try await remote.fetch($0, $1) }
        await sync.refresh(archive: archive)?.value
        sync.selection = [first.id, second.id]
        // Pause on the main actor before the first queued request can run.
        let batch = try XCTUnwrap(sync.download(archive: archive))
        XCTAssertNil(sync.download(archive: archive))
        sync.pause()
        await batch.value
        XCTAssertFalse(sync.busy)
        XCTAssertEqual(sync.selection, [first.id, second.id])

        remote.listing = try Self.page([second, fixture()])
        await sync.refresh(archive: archive)?.value
        XCTAssertEqual(sync.selection, [second.id])
        XCTAssertTrue(remote.reads.isEmpty)
    }

    @MainActor func testTrashRequiresCurrentConfirmationAndPreservesOtherSelections() async throws {
        let root = try workspace(), manual = fixture("manual"), emergency = fixture()
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let remote = try Remote([manual, emergency])
        let fetch: RobotRecordingFetch = { try await remote.fetch($0, $1) }
        sync.connect(fetch: fetch)
        await sync.refresh(archive: archive)?.value
        sync.selection = [manual.id]
        let downloaded: Set<UUID> = [emergency.id]
        XCTAssertNil(sync.requestTrash([UUID()], downloaded: downloaded, runtime: 1))
        XCTAssertNil(sync.requestTrash(downloaded, downloaded: downloaded, runtime: nil))
        let stale = try XCTUnwrap(sync.requestTrash(downloaded, downloaded: downloaded, runtime: 1))
        sync.connect(fetch: fetch)
        await sync.refresh(archive: archive)?.value
        var moved = [UUID]()
        let move: @MainActor (UUID, Int) async throws -> Void = { id, runtime in
            XCTAssertEqual(runtime, 1)
            moved.append(id)
        }
        XCTAssertNil(sync.trash(stale, downloaded: downloaded, runtime: 1, move: move))
        sync.selection = [manual.id]
        let request = try XCTUnwrap(sync.requestTrash(downloaded, downloaded: downloaded, runtime: 1))
        XCTAssertNil(sync.trash(request, downloaded: downloaded, runtime: 2, move: move))
        XCTAssertNil(sync.trash(request, downloaded: [], runtime: 1, move: move))
        let operation = try XCTUnwrap(sync.trash(request, downloaded: downloaded, runtime: 1, move: move))
        XCTAssertNil(sync.download(archive: archive))
        XCTAssertNil(sync.refresh(archive: archive))
        await operation.value
        XCTAssertNil(sync.trash(request, downloaded: downloaded, runtime: 1, move: move))
        XCTAssertEqual(moved, [emergency.id])
        XCTAssertEqual(sync.items.map(\.id), [manual.id])
        XCTAssertEqual(sync.selection, [manual.id])
        XCTAssertFalse(sync.busy)
        XCTAssertTrue(remote.reads.isEmpty)
    }

    @MainActor func testTrashStopsOnFirstUnconfirmedMoveAndDoesNotReplay() async throws {
        let root = try workspace(), rows = [fixture("manual"), fixture(), fixture()]
        let archive = RecordingLibrary(root: root.appending(path: "library"))
        let sync = RobotRecordingSync(root: root.appending(path: "sync"))
        let remote = try Remote(rows)
        sync.connect { try await remote.fetch($0, $1) }
        await sync.refresh(archive: archive)?.value
        let ids = sync.items.map(\.id)
        sync.selection = Set(ids)
        let request = try XCTUnwrap(sync.requestTrash(Set(ids), downloaded: [], runtime: 1))
        var attempts = [UUID]()
        await sync.trash(request, downloaded: [], runtime: 1) { id, _ in
            attempts.append(id)
            if attempts.count == 2 { throw LinkError.refused("recording_busy") }
        }?.value
        XCTAssertEqual(attempts, Array(ids.prefix(2)))
        XCTAssertEqual(sync.items.map(\.id), Array(ids.dropFirst()))
        XCTAssertEqual(sync.selection, Set(ids.dropFirst()))
        XCTAssertTrue(sync.failed)
        XCTAssertFalse(sync.busy)
        XCTAssertNil(sync.requestTrash([ids[1]], downloaded: [], runtime: 1))
        XCTAssertTrue(remote.reads.isEmpty)
    }
}
