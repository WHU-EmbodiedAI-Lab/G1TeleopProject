import Foundation

/// These are Unitree speaker IDs, not a list of voices installed on the Mac.
/// Only 0 and 1 are demonstrated in the G1 SDK. Extra IDs depend on firmware.
struct ChatVoice: Codable, Equatable {
    struct Preset: Identifiable, Codable, Equatable {
        let id: UInt16
        let name: String
        var label: String { "\(name) · \(id)" }
    }

    static let builtIn = [Preset(id: 0, name: "中文"), Preset(id: 1, name: "英文")]
    static let key = "g1.chat.nativeVoice.v1"
    var selectedID: UInt16?
    private(set) var custom = [Preset]()
    var choices: [Preset] { Self.builtIn + custom }

    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        var voice = Self()
        for preset in saved.custom { voice.setPreset(id: preset.id, name: preset.name) }
        voice.selectedID = voice.choices.first { $0.id == saved.selectedID }?.id
        return voice
    }

    static func customID(_ input: String) -> UInt16? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.allSatisfy({ (48...57).contains($0) }), let id = UInt16(text), id > 1 else { return nil }
        return id
    }

    static func presetName(_ input: String) -> String? {
        let label = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.count <= 24, label.utf8.count <= 128,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return label.isEmpty ? "自定义" : label
    }

    mutating func setPreset(id: UInt16, name: String) {
        guard id > 1, let label = Self.presetName(name) else { return }
        let preset = Preset(id: id, name: label)
        if let index = custom.firstIndex(where: { $0.id == id }) {
            custom[index] = preset
        } else {
            custom.append(preset)
        }
    }

    mutating func removePreset(id: UInt16) {
        guard id > 1 else { return }
        custom.removeAll { $0.id == id }
        if selectedID == id { selectedID = nil }
    }

    func speaker(for text: String, locale: String) -> UInt16 {
        if let selectedID { return selectedID }
        if text.range(of: #"\p{Han}"#, options: .regularExpression) != nil { return 0 }
        if text.contains(where: { $0.isASCII && $0.isLetter }) { return 1 }
        return locale.hasPrefix("en") ? 1 : 0
    }

    enum Failure: LocalizedError {
        case invalidText
        var errorDescription: String? { "没有可朗读的文字，或文字含有不支持的字符。" }
    }

    /// Bound each native request. Prefer a sentence/word boundary, and never
    /// split a grapheme even if it contains multiple Unicode scalars.
    static func segments(_ text: String) throws -> [String] {
        guard !text.utf8.contains(0) else { throw Failure.invalidText }
        var remaining = text[...]
        var parts = [String]()
        while !remaining.isEmpty {
            var boundary = remaining.startIndex
            var budget = 240
            while boundary < remaining.endIndex {
                budget -= remaining[boundary].unicodeScalars.count
                if budget < 0 { break }
                boundary = remaining.index(after: boundary)
            }
            guard boundary != remaining.startIndex else { throw Failure.invalidText }
            let prefix = remaining[..<boundary]
            if boundary != remaining.endIndex,
               let split = prefix.lastIndex(where: { "。！？.!?\n".contains($0) }) ??
                           prefix.lastIndex(where: { $0.isWhitespace || "，,；;".contains($0) }) {
                boundary = remaining.index(after: split)
            }
            let segment = remaining[..<boundary].trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty { parts.append(segment) }
            remaining = remaining[boundary...]
        }
        guard !parts.isEmpty else { throw Failure.invalidText }
        return parts
    }
}
