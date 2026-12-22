import Darwin
import Foundation
import Combine

// Only the list/read endpoints are exposed here. The server announces a
// recording after its files close. Downloads never touch control authority.
typealias RobotRecordingFetch = @Sendable (String, Data) async throws -> Data

struct RobotRecordingItem: Decodable, Identifiable, Sendable {
    let id: UUID
    let kind: String
    let created: Double
    let source: String
    let duration: Double
    let frames: [String: Int]
    let samples: Int
    let complete: Bool
    var episodeKind: RobotEpisode.Kind? { RobotEpisode.Kind(rawValue: kind) }
    var emergency: Bool { episodeKind == .emergency }
    var label: String { episodeKind?.label ?? "未知录制" }
    var origin: String { RobotEpisode.origin(for: source) }
    var hasData: Bool { samples > 0 || fileCount > 3 }
    var fileCount: Int { 3 + frames.values.reduce(0, +) }

    func validate() throws {
        guard episodeKind != nil, episodeKind != .live || source == "mac_live", (0..<1e11).contains(created),
              (0..<1e8).contains(duration), source.count <= 128,
              samples >= 0, samples <= 100_000_000,
              frames.count == TapeStore.cameras.count,
              TapeStore.cameras.allSatisfy({ (0..<100_000_000).contains(frames[$0] ?? -1) }) else {
            throw TapeError.invalid
        }
    }

    // Construct the file name from a checked numeric cursor, never from a
    // remote path. Each camera has its own contiguous zero-based sequence.
    func path(at file: Int) throws -> String {
        guard file >= 0 && file < fileCount else { throw TapeError.invalid }
        if file < 3 { return ["ready.json", "sensors.jsonl", "images.jsonl"][file] }
        var index = file - 3
        for (channel, name) in TapeStore.cameras.enumerated() {
            let count = frames[name] ?? 0
            if index < count { return String(format: "colors/%06d_color_%d.jpg", index, channel) }
            index -= count
        }
        throw TapeError.invalid
    }
}

private struct RecordingPage: Decodable {
    let items: [RobotRecordingItem]
    let more: Bool
}

private struct RecordingBlock: Decodable {
    struct Part: Decodable {
        let file, size, offset: Int
        let path: String
        let data: Data
    }
    let id: UUID
    let parts: [Part]
    let next_file, next_offset: Int
    let done: Bool
}

struct RecordingCursor: Codable, Sendable {
    var file = 0
    var offset = 0
    var size = 0
    var bytes = 0
}

// All disk operations and BASE64 decoding stay off the UI thread. An atomic
// cursor is written *after* each batch. A write interrupted before checkpointing
// can therefore be replayed from the previous cursor, truncating its suffix.
actor RobotRecordingCache {
    private let root: URL
    private var reserveCheck = 0

    init(root: URL) { self.root = root }

    private func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString) }

    func catalog(_ fetch: RobotRecordingFetch) async throws -> [RobotRecordingItem] {
        var seen = Set<UUID>()
        var rows = [RobotRecordingItem]()
        var page = 0
        while true {
            try Task.checkCancellation()
            let data = try await fetch("list", JSONEncoder().encode(["page": page]))
            guard data.count <= 1_048_576 else { throw TapeError.tooLarge }
            let response = try JSONDecoder().decode(RecordingPage.self, from: data)
            guard response.items.count <= 40, !response.more || !response.items.isEmpty else { throw TapeError.invalid }
            for item in response.items {
                try item.validate()
                guard seen.insert(item.id).inserted else { continue }
                rows.append(item)
            }
            if !response.more { break }
            page += 1
            guard page < 2500 else { throw TapeError.tooLarge }
            try await Task.sleep(for: .milliseconds(20))
        }
        return rows.sorted { $0.created > $1.created }
    }

    // The actual local library determines which recordings are present.
    // Old automatic-sync receipts must not hide PC2 entries.
    func finish(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    func prepare(_ item: RobotRecordingItem) throws -> RecordingCursor {
        try item.validate()
        try TapeStore.directory(root)
        let dir = folder(item.id)
        try TapeStore.directory(dir)
        try TapeStore.directory(dir.appending(path: "colors"))
        try TapeStore.ensureSpace(dir)
        let state = dir.appending(path: "cursor.json")
        if !FileManager.default.fileExists(atPath: state.path) { return RecordingCursor() }
        let cursor = try TapeStore.read(RecordingCursor.self, state)
        guard (0...item.fileCount).contains(cursor.file), cursor.offset >= 0,
              cursor.bytes >= cursor.offset, cursor.bytes <= (1 << 56),
              (cursor.offset == 0 && cursor.size == 0) ||
                (cursor.file < item.fileCount && cursor.size > cursor.offset && cursor.size <= 512 * 1024 * 1024)
        else { throw TapeError.invalid }
        return cursor
    }

    private func write(_ part: RecordingBlock.Part, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_size >= part.offset else {
            throw TapeError.invalid
        }
        if info.st_size > part.offset { try handle.truncate(atOffset: UInt64(part.offset)) }
        try handle.seek(toOffset: UInt64(part.offset))
        try handle.write(contentsOf: part.data)
        try handle.close()
    }

    func advance(_ item: RobotRecordingItem, from cursor: RecordingCursor,
                 fetch: RobotRecordingFetch) async throws -> RecordingCursor {
        struct Request: Encodable { let id: UUID; let file, offset: Int }
        try Task.checkCancellation()
        let request = Request(id: item.id, file: cursor.file, offset: cursor.offset)
        let data = try await fetch("read", JSONEncoder().encode(request))
        try Task.checkCancellation()
        guard data.count <= 1_048_576 else { throw TapeError.tooLarge }
        let response = try JSONDecoder().decode(RecordingBlock.self, from: data)
        guard response.id == item.id, (1...64).contains(response.parts.count),
              response.parts.reduce(0, { $0 + $1.data.count }) <= 512 * 1024 else { throw TapeError.invalid }
        let dir = folder(item.id)
        try TapeStore.checkFolder(dir)
        try TapeStore.checkFolder(dir.appending(path: "colors"))
        var next = cursor
        for part in response.parts {
            let path = try item.path(at: next.file)
            let limit = next.file == 0 ? 1_048_576 : (next.file < 3 ? 512 : 16) * 1_048_576
            guard part.file == next.file, part.path == path, part.offset == next.offset,
                  (0...limit).contains(part.size), part.size >= next.offset + part.data.count,
                  next.offset == 0 || part.size == next.size,
                  !part.data.isEmpty || (part.size == 0 && (part.file == 1 || part.file == 2)) else {
                throw TapeError.invalid
            }
            try write(part, to: dir.appending(path: path))
            next.bytes += part.data.count
            next.offset += part.data.count
            next.size = part.size
            if next.offset == part.size {
                next.file += 1
                next.offset = 0
                next.size = 0
            }
        }
        guard next.file == response.next_file, next.offset == response.next_offset,
              response.done == (next.file == item.fileCount) else { throw TapeError.invalid }
        reserveCheck += next.bytes - cursor.bytes
        if reserveCheck >= 16 * 1024 * 1024 {
            try TapeStore.ensureSpace(dir)
            reserveCheck = 0
        }
        try TapeStore.save(next, dir.appending(path: "cursor.json"))
        return next
    }

    func verifiedFolder(_ item: RobotRecordingItem) throws -> URL {
        let dir = folder(item.id)
        try TapeStore.checkFolder(dir)
        let manifest = try TapeStore.read(RobotRecordingItem.self, dir.appending(path: "ready.json"))
        guard manifest.id == item.id, manifest.kind == item.kind, manifest.frames == item.frames,
              manifest.created == item.created, manifest.source == item.source, manifest.duration == item.duration,
              manifest.samples == item.samples, manifest.complete == item.complete else { throw TapeError.invalid }
        return dir
    }
}

// Browsing is metadata-only. A user action freezes a batch of IDs from the
// current session, and only that batch can issue file requests.
@MainActor final class RobotRecordingSync: ObservableObject {
    // Capture exactly the PC2 rows and download state shown in the confirmation.
    // The SSH operation accepts UUIDs only, never a filename from the catalog.
    struct TrashRequest {
        let items: [RobotRecordingItem]
        let downloaded: Set<UUID>
        let runtime: Int
        fileprivate let revision: UUID
    }

    @Published private(set) var items = [RobotRecordingItem]()
    @Published var selection = Set<UUID>()
    @Published private(set) var loading = false
    @Published private(set) var trashing = false
    @Published private(set) var activeID: UUID?
    @Published private(set) var status: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var listError: String?
    @Published private(set) var failures = [UUID: String]()
    var connected: Bool { fetch != nil }
    var busy: Bool { loading || activeID != nil || trashing }
    var failed: Bool { listError != nil || !failures.isEmpty }

    private let cache: RobotRecordingCache
    @Published private var fetch: RobotRecordingFetch?
    private var operation: Task<Void, Never>?
    private var session = UUID()
    private(set) var revision = UUID()

    init(root: URL = TapeStore.root.deletingLastPathComponent().appending(path: "RobotSync")) {
        cache = RobotRecordingCache(root: root)
    }

    func connect(fetch: @escaping RobotRecordingFetch) {
        disconnect()
        self.fetch = fetch
    }

    func disconnect() {
        session = UUID()
        revision = UUID()
        operation?.cancel()
        operation = nil
        fetch = nil
        loading = false
        trashing = false
        activeID = nil
        items = []
        selection = []
        failures = [:]
        listError = nil
        status = nil
        progress = 0
    }

    @discardableResult
    func refresh(archive: RecordingLibrary) -> Task<Void, Never>? {
        guard let fetch, !busy else { return nil }
        let generation = session
        revision = UUID()
        loading = true
        listError = nil
        status = nil
        operation = Task {
            do {
                let rows = try await cache.catalog(fetch)
                guard generation == session else { return }
                let available = Set(rows.filter(\.hasData).map(\.id)).subtracting(archive.robotRecordingIDs)
                selection.formIntersection(available)
                failures = failures.filter { available.contains($0.key) }
                items = rows
            } catch {
                guard generation == session else { return }
                listError = Self.message(error)
            }
            loading = false
            operation = nil
        }
        return operation
    }

    func requestTrash(_ ids: Set<UUID>, downloaded: Set<UUID>, runtime: Int?) -> TrashRequest? {
        guard let runtime, connected, !busy, listError == nil, !ids.isEmpty else { return nil }
        let batch = items.filter { ids.contains($0.id) }
        guard batch.count == ids.count else { return nil }
        return TrashRequest(items: batch, downloaded: downloaded.intersection(ids),
                            runtime: runtime, revision: revision)
    }

    @discardableResult
    func trash(_ request: TrashRequest, downloaded: Set<UUID>, runtime: Int?,
               move: @escaping @MainActor (UUID, Int) async throws -> Void) -> Task<Void, Never>? {
        guard connected, !busy, listError == nil, revision == request.revision,
              runtime == request.runtime,
              downloaded.intersection(request.items.map(\.id)) == request.downloaded else { return nil }
        let generation = session
        // Consume the confirmation even if a reply is lost. Never retry a move.
        revision = UUID()
        trashing = true
        status = "正在移到机器人废纸篓…"
        operation = Task {
            let count = request.items.count
            for (index, item) in request.items.enumerated() {
                guard generation == session else { return }
                status = "正在移到机器人废纸篓 · \(index + 1)/\(count)"
                do {
                    try Task.checkCancellation()
                    try await move(item.id, request.runtime)
                    guard generation == session else { return }
                    items.removeAll { $0.id == item.id }
                    selection.remove(item.id)
                    failures[item.id] = nil
                } catch {
                    guard generation == session else { return }
                    let issue = error is LinkError ? Self.message(error) :
                        ((error as? LocalizedError)?.errorDescription ?? "未收到机载删除确认。")
                    listError = issue + "请刷新清单核对。"
                    status = "已确认移入 \(index) 条。第 \(index + 1) 条未确认，已停止删除。"
                    break
                }
            }
            if listError == nil {
                status = "已将 \(count) 条录制移到机器人废纸篓。本机资料库未改动。"
            }
            trashing = false
            operation = nil
        }
        return operation
    }

    @discardableResult
    func download(archive: RecordingLibrary) -> Task<Void, Never>? {
        guard let fetch, !busy, listError == nil else { return nil }
        let wanted = selection.subtracting(archive.robotRecordingIDs)
        let batch = items.filter { wanted.contains($0.id) && $0.hasData }
        selection = Set(batch.map(\.id))
        guard let first = batch.first else { return nil }
        let generation = session
        activeID = first.id
        progress = 0
        failures = [:]
        status = "正在准备下载 \(batch.count) 条录制…"
        operation = Task {
            var saved = 0, warnings = 0
            for (index, item) in batch.enumerated() {
                guard generation == session, !Task.isCancelled else { break }
                activeID = item.id
                progress = 0
                let position = "\(index + 1)/\(batch.count) · \(item.label)"
                status = "\(position) · 正在准备…"
                do {
                    if !archive.hasRobotRecording(item.id) {
                        let tape = try await receive(item, position: position, archive: archive, fetch: fetch)
                        saved += 1
                        if !item.complete || tape.robot?.referenceLabels.isEmpty == false { warnings += 1 }
                    }
                    guard generation == session else { return }
                    selection.remove(item.id)
                } catch {
                    guard generation == session, !Task.isCancelled else { break }
                    failures[item.id] = Self.message(error)
                    // A full disk or lost transport affects the entire queue.
                    if case TapeError.space = error { break }
                    if case LinkError.denied = error { break }
                    if error is URLError { break }
                }
            }
            guard generation == session else { return }
            activeID = nil
            operation = nil
            if Task.isCancelled && !selection.isEmpty {
                status = "已暂停，保留下载进度。点击「下载所选」继续。"
            } else if !failures.isEmpty {
                status = "已下载 \(saved) 条，\(failures.count) 条失败。"
                    + (selection.count > failures.count ? "其余下载已暂停。" : "")
                    + (failures.values.first ?? "")
            } else {
                status = "已下载 \(saved) 条录制，可在「本机」回放。"
                    + (warnings > 0 ? "\(warnings) 条存在数据缺失或触觉异常，请查看详情。" : "")
            }
        }
        return operation
    }

    func pause() {
        guard activeID != nil else { return }
        operation?.cancel()
    }

    private func receive(_ item: RobotRecordingItem, position: String,
                         archive: RecordingLibrary, fetch: RobotRecordingFetch) async throws -> Tape {
        var cursor = try await cache.prepare(item)
        var nextUpdate = ContinuousClock.now
        while cursor.file < item.fileCount {
            try Task.checkCancellation()
            cursor = try await cache.advance(item, from: cursor, fetch: fetch)
            try Task.checkCancellation()
            if ContinuousClock.now >= nextUpdate {
                let bytes = ByteCountFormatter.string(fromByteCount: Int64(cursor.bytes), countStyle: .file)
                progress = Double(cursor.file) / Double(item.fileCount)
                status = "\(position) · \(max(0, cursor.file - 3))/\(item.fileCount - 3) 帧 · \(bytes)"
                nextUpdate = .now.advanced(by: .milliseconds(250))
            }
            // Give control and status requests headroom on the shared SSH tunnel.
            try await Task.sleep(for: .milliseconds(24))
        }
        let folder = try await cache.verifiedFolder(item)
        try Task.checkCancellation()
        progress = 1
        status = "\(position) · 正在保存到本机…"
        while archive.importing {
            try await Task.sleep(for: .milliseconds(300))
            try Task.checkCancellation()
        }
        // Once the local import starts, finish that atomic write even if the
        // operator pauses the remaining network transfers.
        let tape = try await archive.ingestRobot(folder)
        await cache.finish(item.id)
        return tape
    }

    private static func message(_ error: Error) -> String {
        switch error {
        case LinkError.refused("not_found"): "请更新 PC2 以使用机载录制。"
        case LinkError.refused("recording_busy"): "PC2 正忙，请稍后重试。"
        case LinkError.refused("recording_not_found"), LinkError.refused("recording_changed"):
            "机载录制已变更，请刷新清单。"
        case LinkError.refused("recording_unavailable"): "无法读取机载文件。"
        case is TapeError, is LinkError: error.localizedDescription
        case is DecodingError: "机载数据格式不匹配。"
        default: "请检查 PC2 连接和本机剩余空间。"
        }
    }
}
