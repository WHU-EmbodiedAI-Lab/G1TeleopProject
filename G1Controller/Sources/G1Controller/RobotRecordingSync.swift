import Darwin
import SwiftUI

// Only the list/read endpoints are exposed here. The server announces a
// recording after its files close. Downloads never touch control authority.
typealias RobotRecordingFetch = @Sendable (String, Data) async throws -> Data

struct RobotRecordingItem: Decodable, Sendable {
    let id: UUID
    let kind: String
    let created: Double
    let frames: [String: Int]
    let samples: Int
    let complete: Bool
    var emergency: Bool { kind == "emergency" }
    var label: String { emergency ? "急停保存" : "机载录制" }
    var fileCount: Int { 3 + frames.values.reduce(0, +) }

    func validate() throws {
        guard ["manual", "emergency"].contains(kind), created.isFinite,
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
    private var receipts: Set<UUID>?
    private var reserveCheck = 0

    init(root: URL) { self.root = root }

    private var received: URL { root.appending(path: "received") }
    private func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString) }

    private func loadReceipts() throws {
        if receipts != nil { return }
        try TapeStore.directory(root)
        try TapeStore.directory(received)
        let names = try FileManager.default.contentsOfDirectory(atPath: received.path)
        receipts = Set(names.compactMap(UUID.init(uuidString:)))
    }

    func catalog(_ fetch: RobotRecordingFetch) async throws -> [RobotRecordingItem] {
        try loadReceipts()
        var seen = Set<UUID>()
        var pending = [RobotRecordingItem]()
        var page = 0
        while true {
            try Task.checkCancellation()
            let data = try await fetch("list", JSONEncoder().encode(["page": page]))
            guard data.count <= 1_048_576 else { throw TapeError.tooLarge }
            let response = try JSONDecoder().decode(RecordingPage.self, from: data)
            guard response.items.count <= 40, !response.more || !response.items.isEmpty else { throw TapeError.invalid }
            for item in response.items {
                try item.validate()
                guard seen.insert(item.id).inserted, receipts?.contains(item.id) != true else { continue }
                pending.append(item)
            }
            if !response.more { break }
            page += 1
            guard page < 2500 else { throw TapeError.tooLarge }
            try await Task.sleep(for: .milliseconds(20))
        }
        return pending.sorted {
            $0.emergency == $1.emergency ? $0.created > $1.created : $0.emergency
        }
    }

    func acknowledge(_ id: UUID) throws {
        try loadReceipts()
        try TapeStore.checkFolder(received)
        // A receipt outlives a deleted library entry. Reconnecting must not
        // restore a recording the operator intentionally removed.
        try Data().write(to: received.appending(path: id.uuidString), options: .atomic)
        receipts?.insert(id)
        try? FileManager.default.removeItem(at: folder(id))
    }

    func prepare(_ item: RobotRecordingItem) throws -> RecordingCursor {
        try item.validate()
        try loadReceipts()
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
              manifest.samples == item.samples, manifest.complete == item.complete else { throw TapeError.invalid }
        return dir
    }
}

@MainActor final class RobotRecordingSync: ObservableObject {
    @Published private(set) var status: String?
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    private let cache: RobotRecordingCache
    private var connection: UUID?

    init(root: URL = TapeStore.root.deletingLastPathComponent().appending(path: "RobotSync")) {
        cache = RobotRecordingCache(root: root)
    }

    func run(link: RobotLink, archive: RecordingLibrary) async {
        await run(archive: archive) { action, body in
            try await link.recordingData(action, body: body)
        }
    }

    func run(archive: RecordingLibrary, fetch: @escaping RobotRecordingFetch) async {
        let session = UUID()
        connection = session
        status = nil
        failed = false
        busy = false
        defer {
            if connection == session {
                connection = nil
                busy = false
                if Task.isCancelled { status = nil }
            }
        }
        func check() throws {
            try Task.checkCancellation()
            if connection != session { throw CancellationError() }
        }
        var retryAfter = [UUID: ContinuousClock.Instant]()
        while connection == session && !Task.isCancelled {
            var current: RobotRecordingItem?
            do {
                let items = try await cache.catalog(fetch)
                try check()
                var selected: RobotRecordingItem?
                for item in items {
                    if archive.hasRobotRecording(item.id) {
                        try await cache.acknowledge(item.id)
                    } else if (retryAfter[item.id] ?? .now) <= .now {
                        selected = item
                        break
                    }
                }
                try check()
                guard let item = selected else {
                    busy = false
                    if items.isEmpty && failed { failed = false; status = nil }
                    try await Task.sleep(for: .seconds(4))
                    continue
                }
                current = item
                failed = false
                busy = true
                status = "PC2 已保存 · " + item.label + "正在同步"
                var cursor = try await cache.prepare(item)
                // Rescan periodically so a newly saved emergency can preempt a
                // long manual transfer without losing its checkpoint.
                let refresh = ContinuousClock.now.advanced(by: .seconds(4))
                var nextUpdate = ContinuousClock.now
                while cursor.file < item.fileCount {
                    try check()
                    cursor = try await cache.advance(item, from: cursor, fetch: fetch)
                    try check()
                    if ContinuousClock.now >= nextUpdate {
                        let frames = max(0, cursor.file - 3), total = item.fileCount - 3
                        let bytes = ByteCountFormatter.string(fromByteCount: Int64(cursor.bytes), countStyle: .file)
                        status = "\(item.label)同步中 · \(frames)/\(total) 帧 · \(bytes)"
                        nextUpdate = .now.advanced(by: .milliseconds(250))
                    }
                    // Never pipeline downloads. Give control/status requests
                    // headroom in the shared SSH tunnel between every block.
                    try await Task.sleep(for: .milliseconds(24))
                    if ContinuousClock.now >= refresh { break }
                }
                guard cursor.file == item.fileCount else { continue }
                let folder = try await cache.verifiedFolder(item)
                try check()
                status = item.label + "已下载，正在导入资料库"
                while archive.importing {
                    try await Task.sleep(for: .milliseconds(300))
                    try check()
                }
                let imported = try await archive.ingestRobot(folder)
                try await cache.acknowledge(item.id)
                try check()
                retryAfter.removeValue(forKey: item.id)
                busy = false
                let warning = imported.robot?.referenceLabels.isEmpty == false ? " · 触觉异常，原始包已保存" : ""
                status = item.label + "已同步到资料库" + (item.complete ? warning : " · 部分数据缺失")
            } catch {
                if connection != session || Task.isCancelled { return }
                busy = false
                failed = true
                if case LinkError.refused(let code) = error, code == "not_found" && current == nil {
                    status = "机载服务暂不支持录制同步，请更新 PC2。"
                    return
                }
                if let current { retryAfter[current.id] = .now.advanced(by: .seconds(30)) }
                let label = current?.label ?? "录制列表"
                let detail: String
                if let error = error as? TapeError { detail = error.localizedDescription }
                else if error is DecodingError { detail = "机载数据格式不匹配。" }
                else { detail = "请检查连接或剩余磁盘空间。" }
                status = label + "同步中断，将自动重试。" + detail
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

struct RobotRecordingSyncStatus: View {
    @ObservedObject var sync: RobotRecordingSync
    var body: some View {
        if let status = sync.status {
            HStack(spacing: 8) {
                if sync.busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: sync.failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(sync.failed ? Color.orange : Color.green)
                }
                Text(status).font(.callout).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
    }
}
