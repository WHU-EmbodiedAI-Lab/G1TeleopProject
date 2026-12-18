import Foundation

enum TapeError: LocalizedError {
    case invalid, empty, duplicate, space, tooLarge
    var errorDescription: String? {
        switch self {
        case .invalid: "录制格式无效或文件不完整。"
        case .empty: "没有找到可用的传感器数据。"
        case .duplicate: "已在资料库中。"
        case .space: "剩余磁盘空间不足。"
        case .tooLarge: "录制索引过大，请分段导入。"
        }
    }
}

extension TapePoint {
    var hasTouch: Bool {
        [touchLeft,touchRight].contains { $0?.contains(where: { $0 != nil }) == true }
    }
    var hasTouchStatus: Bool {
        [touchStatusLeft,touchStatusRight].contains { $0?.contains(where: { $0 != nil }) == true }
    }
    var touchFaultCount: Int {
        [touchStatusLeft,touchStatusRight].compactMap { $0 }.flatMap { $0.compactMap { $0 } }
            .filter { $0 & 0xff != 0 }.count
    }
    var touchTimeoutCount: Int {
        [touchStatusLeft,touchStatusRight].compactMap { $0 }.flatMap { $0.compactMap { $0 } }
            .filter { $0 & 0xff == 4 }.count
    }
    var touchReferenceCount: Int {
        [touchTimeoutLeft,touchTimeoutRight].compactMap { $0 }.reduce(0) { $0 + $1.compactMap { $0 }.count }
    }
    private func validTimeout(_ rows: [[Double]?]?, left: Bool) -> Bool {
        guard let rows else { return true }
        let words = left ? touchStatusLeft : touchStatusRight
        let raw = left ? touchRawLeft : touchRawRight
        let summary = left ? touchLeft : touchRight
        guard rows.count == 5, let words, words.count == 5, let raw, raw.count == 5,
              let summary, summary.count == 5, touchUnit == "raw_count",
              TactileSide.name(touchSource, left: left) == TactileSide.Source.capacitive.rawValue else { return false }
        for (index, row) in rows.enumerated() {
            guard let row else { continue }
            guard let word = words[index], word & 0xff == 4, raw[index] == nil, summary[index] == nil,
                  TactileSide.timeoutCounts(row) != nil else { return false }
        }
        return true
    }
    var valid: Bool {
        guard t >= 0, t < 1e8, joints == nil || joints?.count == 29, rpy == nil || rpy?.count == 3,
              handLeft == nil || handLeft?.count == 6, handRight == nil || handRight?.count == 6,
              touchLeft == nil || touchLeft?.count == 5, touchRight == nil || touchRight?.count == 5,
              validTimeout(touchTimeoutLeft, left: true), validTimeout(touchTimeoutRight, left: false),
              touchStatusLeft == nil || touchStatusLeft?.count == 5,
              touchStatusRight == nil || touchStatusRight?.count == 5 else { return false }
        return true
    }
}

extension Tape {
    mutating func count(_ point:TapePoint) {
        sampleCount += 1
        if point.joints != nil { jointCount += 1 }
        if point.handLeft != nil || point.handRight != nil { handCount += 1 }
        if point.hasTouch { touchCount += 1 }
        if point.touchReferenceCount > 0 { touchReferenceCount = (touchReferenceCount ?? 0) + 1 }
        if point.hasTouchStatus { touchStatusCount = (touchStatusCount ?? 0) + 1 }
        duration = max(duration, point.t)
    }
    mutating func count(_ frame:TapeFrame) {
        cameraCounts[frame.camera,default:0] += 1
        duration = max(duration, frame.t)
    }
}

/// Includes wrist streams for imports and recordings from older versions.
enum LibraryCamera: String, CaseIterable, Identifiable, Sendable {
    case front, left, right
    var id: String { rawValue }
}

extension TapePlayback {
    var recordedCameras: [LibraryCamera] {
        LibraryCamera.allCases.filter { frames[$0.rawValue]?.isEmpty == false }
    }
}

/// Root paths are private to this account. No arbitrary file names from a manifest.
enum TapeStore {
    static let cameras = LibraryCamera.allCases.map(\.rawValue)
    static let root = URL.applicationSupportDirectory.appending(path:"com.mesakas.G1Controller/Recordings",directoryHint:.isDirectory)
    static func directory(_ url:URL) throws {
        try FileManager.default.createDirectory(at:url, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        try checkFolder(url)
    }
    static func checkFolder(_ url:URL) throws {
        let v = try url.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
        guard v.isSymbolicLink != true && v.isDirectory == true else { throw TapeError.invalid }
    }
    static func ensureSpace(_ url:URL) throws {
        if let bytes = try url.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity, bytes < 268_435_456 {
            throw TapeError.space
        }
    }
    static func data(_ url:URL,maxBytes:Int = 1_048_576) throws -> Data {
        let v = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard v.isRegularFile == true, v.isSymbolicLink != true else { throw TapeError.invalid }
        guard let size = v.fileSize, size <= maxBytes else { throw TapeError.tooLarge }
        return try Data(contentsOf:url,options:.mappedIfSafe)
    }
    static func read<T:Decodable>(_ type:T.Type, _ url:URL) throws -> T {
        try JSONDecoder().decode(type,from:data(url))
    }
    static func save<T:Encodable>(_ value:T, _ url:URL) throws {
        try JSONEncoder().encode(value).write(to:url,options:.atomic)
    }
    static func parse<T:Decodable>(_ type:T.Type, _ url:URL, recover:Bool = false, consume:(T)throws->Void) throws {
        let bytes = try data(url,maxBytes:512*1024*1024)
        let decoder = JSONDecoder()
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of:10) ?? bytes.endIndex
            if end > start {
                guard end-start <= 2*1024*1024 else { throw TapeError.tooLarge }
                let item:T
                do { item = try decoder.decode(type,from:bytes[start..<end]) }
                catch { if recover && end == bytes.endIndex { return }; throw error }
                try consume(item)
            }
            start = end+1
        }
    }
    static func playback(_ folder:URL,recover:Bool = false) throws -> TapePlayback {
        try checkFolder(folder)
        var samples = [TapePoint](), frames = [String:[TapeFrame]]()
        try parse(TapePoint.self,folder.appending(path:"samples.jsonl"),recover:recover) { item in
            guard item.valid else { throw TapeError.invalid }
            samples.append(item)
        }
        try parse(TapeFrame.self,folder.appending(path:"frames.jsonl"),recover:recover) { frame in
            guard cameras.contains(frame.camera), frame.index > 0, frame.index < 100_000_000,
                  (0..<1e8).contains(frame.t) else { throw TapeError.invalid }
            if frames[frame.camera] == nil { try checkFolder(frame.url(in: folder).deletingLastPathComponent()) }
            frames[frame.camera,default:[]].append(frame)
        }
        guard !samples.isEmpty || !frames.isEmpty else { throw TapeError.empty }
        return TapePlayback(folder:folder,samples:samples.sorted { $0.t < $1.t },
                            frames:frames.mapValues { $0.sorted { $0.t < $1.t } })
    }
    static func list(_ root:URL) throws -> [Tape] {
        try directory(root)
        let folders = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        return folders.compactMap { folder -> Tape? in
            guard let id=UUID(uuidString:folder.lastPathComponent), (try? checkFolder(folder)) != nil,
                  var tape=try? read(Tape.self,folder.appending(path:"tape.json")), tape.id==id else { return nil }
            if tape.interrupted && tape.sampleCount == 0 && tape.cameraCounts.isEmpty,
               let pass=try? playback(folder,recover:true) {
                for item in pass.samples { tape.count(item) }
                for stream in pass.frames.values { for frame in stream { tape.count(frame) } }
                try? save(tape,folder.appending(path:"tape.json"))
            }
            return tape
        }.sorted { $0.created > $1.created }
    }
}

/// Used by one serial writer, or by a detached importer with exclusive ownership.
final class TapeWriter {
    private(set) var tape:Tape
    let folder:URL
    private let samples:FileHandle, frames:FileHandle
    private let encoder = JSONEncoder()
    private var budget = 0
    init(root:URL, tape:Tape, staging:Bool = false) throws {
        self.tape = tape
        self.tape.interrupted = true
        folder = root.appending(path:staging ? ".import-" + UUID().uuidString : tape.id.uuidString)
        try TapeStore.directory(root)
        try TapeStore.ensureSpace(root)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let dest=folder
        func handle(_ name:String) throws -> FileHandle {
            let file=dest.appending(path:name)
            try Data().write(to:file,options:.withoutOverwriting)
            return try FileHandle(forWritingTo:file)
        }
        do {
            samples = try handle("samples.jsonl")
            frames = try handle("frames.jsonl")
            try TapeStore.save(self.tape,dest.appending(path:"tape.json"))
        } catch { try? FileManager.default.removeItem(at:dest); throw error }
    }
    private func append<T:Encodable>(_ item:T, _ file:FileHandle) throws {
        var encoded = try encoder.encode(item)
        encoded.append(10)
        try file.write(contentsOf:encoded)
        budget += encoded.count
        if budget >= 16*1024*1024 { try TapeStore.ensureSpace(folder); budget = 0 }
    }
    func push(_ point:TapePoint) throws {
        guard point.valid else { throw TapeError.invalid }
        try append(point,samples)
        tape.count(point)
    }
    func push(_ camera:String,_ jpeg:Data,_ t:Double) throws {
        guard TapeStore.cameras.contains(camera), jpeg.starts(with:[0xff,0xd8]),
              jpeg.count <= 16*1024*1024, (0..<1e8).contains(t) else { throw TapeError.invalid }
        let frame = TapeFrame(t:t,camera:camera,index:(tape.cameraCounts[camera] ?? 0)+1,
                              robotOriginal:tape.robot == nil ? nil : true)
        if frame.index == 1 { try TapeStore.directory(frame.url(in: folder).deletingLastPathComponent()) }
        try jpeg.write(to:frame.url(in:folder),options:.withoutOverwriting)
        budget += jpeg.count
        try append(frame,frames)
        tape.count(frame)
    }
    func finish(_ duration:Double, interrupted:Bool, dropped:Int = 0) throws -> Tape {
        try samples.synchronize()
        try frames.synchronize()
        try samples.close()
        try frames.close()
        tape.duration = max(duration,tape.duration)
        tape.interrupted = interrupted
        tape.dropped = dropped
        try TapeStore.save(tape,folder.appending(path:"tape.json"))
        return tape
    }
}
