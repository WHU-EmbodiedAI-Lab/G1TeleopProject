import Foundation

/// Immutable PC2 manifest. The UUID is shared with the local tape, so reconnects
/// and manual re-imports cannot produce additional copies of a finished take.
struct RobotEpisode: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case manual, emergency, live

        var label: String {
            switch self {
            case .manual: "机载录制"
            case .emergency: "急停保存"
            case .live: "30sLive保存"
            }
        }

        var symbol: String {
            switch self {
            case .manual: "record.circle"
            case .emergency: "exclamationmark.octagon.fill"
            case .live: "clock.arrow.circlepath"
            }
        }
    }
    let id: UUID
    let created: Double
    let kind: Kind
    let source: String
    let duration: Double
    let frames: [String: Int]
    let samples: Int
    let dropped: Int
    let missing: [String]
    let complete: Bool
    var interrupted: Bool?
    var referenceOnly: [String]?

    var referenceLabels: [String] {
        (referenceOnly ?? []).compactMap { key in
            let fingers = ["拇指","食指","中指","无名指","小指"]
            guard let n = key.last?.wholeNumberValue, fingers.indices.contains(n) else { return nil }
            switch key.dropLast() {
            case "touchLeft": return "左" + fingers[n]
            case "touchRight": return "右" + fingers[n]
            default: return nil
            }
        }
    }

    private struct Sensor: Decodable {
        let t: Double
        let telemetry: TapePoint?
    }

    private struct Image: Decodable {
        let t: Double
        let camera: String
        let path: String
    }

    static func read(_ directory: URL) throws -> Self {
        try TapeStore.checkFolder(directory)
        let value = try TapeStore.read(Self.self, directory.appending(path: "ready.json"))
        guard (0..<1e11).contains(value.created), (0..<1e8).contains(value.duration),
              value.kind != .live || value.source == "mac_live",
              value.samples >= 0, value.dropped >= 0,
              value.frames.allSatisfy({ TapeStore.cameras.contains($0.key) && (0..<100_000_000).contains($0.value) }),
              (value.referenceOnly?.count ?? 0) <= 10,
              value.referenceLabels.count == (value.referenceOnly?.count ?? 0),
              value.source.count <= 128, value.missing.count <= 128,
              value.missing.allSatisfy({ $0.count <= 128 }) else { throw TapeError.invalid }
        guard value.samples > 0 || value.frames.values.contains(where: { $0 > 0 }) else { throw TapeError.empty }
        return value
    }

    var origin: String { Self.origin(for: source) }

    static func origin(for source: String) -> String {
        switch source {
        case "vision", "vision_estop", "headset": return "Vision Pro"
        case "mac", "mac_estop", "mac_live": return "Mac"
        default: return "PC2"
        }
    }

    var missingLabels: [String] {
        missing.map { channel in
            switch channel {
            case "sensors", "telemetry": "传感器"
            case "body", "joints": "关节"
            case "handLeft": "左手"
            case "handRight": "右手"
            case "touchLeft": "左手触觉"
            case "touchRight": "右手触觉"
            case "interrupted": "录制中断"
            default: USBCamera(rawValue: channel)?.title ?? channel
            }
        }
    }

    func ingest(_ directory: URL, root: URL, edited: Tape? = nil) throws -> Tape {
        let date = Date(timeIntervalSince1970: created)
        let label = date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().second())
        let tape = Tape(id: id, name: edited?.name ?? "\(origin) · \(label)", group: edited?.group ?? kind.label,
                        notes: edited?.notes ?? "", created: date, duration: duration, simulated: false,
                        source: origin == "PC2" ? origin : "PC2 · \(origin)", interrupted: interrupted == true,
                        dropped: dropped, robot: self)
        return try TapeImport.stage(tape, root) { sink in
            // Retain exact source rows including fields the UI does not yet
            // display (commands, IMU and raw motor feedback). Photos stay in
            // their original layout and are shared by both indices.
            for name in ["ready.json", "sensors.jsonl", "images.jsonl"] {
                let incoming = directory.appending(path: name)
                let bytes = try TapeStore.data(incoming, maxBytes: name == "ready.json" ? 1_048_576 : 512*1024*1024)
                try bytes.write(to: sink.folder.appending(path: name), options: .withoutOverwriting)
            }
            guard try Self.read(sink.folder) == self else { throw TapeError.invalid }
            try TapeStore.parse(Sensor.self, sink.folder.appending(path: "sensors.jsonl")) { row in
                try Task.checkCancellation()
                let point = row.telemetry ?? TapePoint(t: row.t)
                guard point.t == row.t, row.t <= duration + 0.001,
                      row.telemetry != nil || missing.contains("telemetry"),
                      sink.tape.sampleCount < samples else { throw TapeError.invalid }
                try sink.push(point)
            }
            guard sink.tape.sampleCount == samples else { throw TapeError.invalid }
            if frames.values.contains(where: { $0 > 0 }) {
                try TapeStore.checkFolder(directory.appending(path: "colors"))
            }
            try TapeStore.parse(Image.self, sink.folder.appending(path: "images.jsonl")) { row in
                try Task.checkCancellation()
                let previous = sink.tape.cameraCounts[row.camera, default: 0]
                let frame = TapeFrame(t: row.t, camera: row.camera, index: previous + 1, robotOriginal: true)
                guard previous < frames[row.camera, default: 0], row.t <= duration + 0.001,
                      frame.robotPath == row.path else { throw TapeError.invalid }
                let bytes = try TapeStore.data(frame.url(in: directory), maxBytes: 16*1024*1024)
                try sink.push(row.camera, bytes, row.t)
            }
            guard sink.tape.cameraCounts == frames.filter({ $0.value > 0 }) else { throw TapeError.invalid }
        }
    }
}
