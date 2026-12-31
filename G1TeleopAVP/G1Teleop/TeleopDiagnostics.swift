import Foundation

/// Only sanitized, one-line events reach disk. Use codes and counters, never
/// payloads, full URLs, header values, image buffers, skeletons or transforms.
enum TeleopDiagnostics {
    static let store = DiagnosticStore(directory: URL.applicationSupportDirectory
        .appendingPathComponent("TeleopDiagnostics", isDirectory: true))

    static func record(_ category: String, _ message: String) {
        store.append(category, message)
    }

    /// Never persist a query string, including one-time command tickets.
    static func operation(_ path: String) -> String {
        if ["/state", "/health", "/record/start", "/record/stop"].contains(path) { return path }
        guard path.hasPrefix("/cmd?c=CMD_") else { return "other" }
        return String(path.dropFirst(7).prefix { $0.isUppercase || $0 == "_" }.prefix(48))
    }

    static func code(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "-" }
        guard value.utf8.count < 64,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) })
            else { return "other" }
        return value
    }
}

final class DiagnosticStore: @unchecked Sendable {
    // All mutable state is confined to this serial queue. Never block a control
    // callback waiting on disk, even while exporting a previous session.
    private let queue = DispatchQueue(label: "g1.diagnostics", qos: .utility)
    private let directory: URL
    private let maxBytes: Int
    private let files = 4
    private var output: FileHandle?
    private var size = 0
    private var issue: Error?
    private let session = UUID().uuidString.prefix(8)
    private let clock = ContinuousClock()
    private let start = ContinuousClock.now
    private let timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let filters: [NSRegularExpression] = [
        #"(?:https?|wss?)://[^\s]+"#,
        #"(?:authorization|bearer|api[_-]?key|token|password|passcode|secret|cookie|pin|ssid|配对码|密钥)\b["']?\s*[:=：]?\s*[^,\n;]*"#,
        #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
        #"(?:[0-9a-f]{0,4}:){3,}[0-9a-f:]*"#,
        #"\b[\w.-]+\.(?:local|lan)\b"#,
        #"(?:/Users/|/home/|/private/|/var/)\S+"#,
        #"\b[a-z0-9_+/=-]{32,}\b"#,
        #"\b[\w.%-]+@[\w.-]+\b"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    init(directory: URL, maxBytes: Int = 512 * 1024) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    private func file(_ i: Int) -> URL { directory.appendingPathComponent("trace-\(i).log") }

    func append(_ category: String, _ message: String) {
        let wallTime = Date()
        let elapsed = start.duration(to: clock.now)
        queue.async {
            let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            var text = "[\(category.prefix(32))] \(message.prefix(1024))"
            for regex in self.filters {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                       withTemplate: "<redacted>")
            }
            text = text.components(separatedBy: .newlines).joined(separator: " ")
            let line = "\(self.timestamp.string(from: wallTime)) \(self.session) +\(ms)ms \(text)\n"
            do { try self.write(Data(line.utf8)) }
            catch { self.issue = error; self.output = nil }
        }
    }

    private func write(_ data: Data) throws {
        let fm = FileManager.default
        if output == nil {
            var folder = directory
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var settings = URLResourceValues()
            settings.isExcludedFromBackup = true
            try folder.setResourceValues(settings)
            if fm.fileExists(atPath: file(0).path) {
                output = try FileHandle(forWritingTo: file(0))
                size = Int(try output!.seekToEnd())
            } else { size = 0 }
        }
        if size > 0 && size + data.count > maxBytes {
            try output?.close()
            output = nil
            for i in (0..<files).reversed() where fm.fileExists(atPath: file(i).path) {
                if i == files - 1 { try fm.removeItem(at: file(i)) }
                else { try fm.moveItem(at: file(i), to: file(i+1)) }
            }
            size = 0
        }
        if output == nil {
            try Data().write(to: file(0), options: .withoutOverwriting)
            output = try FileHandle(forWritingTo: file(0))
        }
        try output?.write(contentsOf: data)
        size += data.count
    }

    func snapshot(clear: Bool = false) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let fm = FileManager.default
                    if clear {
                        try self.output?.close()
                        self.output = nil
                        self.issue = nil
                    }
                    var data = Data()
                    for i in (0..<self.files).reversed() {
                        let url = self.file(i)
                        guard fm.fileExists(atPath: url.path) else { continue }
                        if clear { try fm.removeItem(at: url) }
                        else { data.append(try Data(contentsOf: url)) }
                    }
                    if let issue = self.issue {
                        if data.isEmpty { throw issue }
                        data.append(Data("⚠️ 部分日志未能写入，错误码 \((issue as NSError).code)\n".utf8))
                    }
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
