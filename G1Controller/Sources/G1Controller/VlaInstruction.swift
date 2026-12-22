import CryptoKit
import Foundation

/// GR00T N1.7's single-image Qwen3-VL chat template, without a generation prompt.
/// Both model hosts receive the same UTF-8 text and full sequence of token IDs.
enum VlaInstruction {
    private struct Payload: Encodable {
        let text: String
        let ids: [Int]
    }

    private enum Failure: LocalizedError {
        case missing, incompatible, reserved, controls, bytes, tokens

        var errorDescription: String? {
            switch self {
            case .missing: "无法读取本机分词器，请安装 ~/.local/share/g1-stage-c/language/tokenizer.json。"
            case .incompatible: "分词器与当前 N1.7 模型不匹配，请检查 tokenizer.json。"
            case .reserved: "模型指令包含保留的模板标记，请删除后重试。"
            case .controls: "模型指令只允许换行，请删除其他控制字符。"
            case .bytes: "模型指令超过 512 字节，请缩短后重试。"
            case .tokens: "模型指令超过 128 个词元，请缩短后重试。"
            }
        }
    }

    static func encode(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = try instructionTokens(text)
        if tokens.isEmpty { return "" }
        var ids = [151644, 872, 198, 151652]
        ids.append(contentsOf: repeatElement(151655, count: 64))
        ids.append(151653)
        ids.append(contentsOf: tokens)
        ids.append(contentsOf: [151645, 198])
        return try JSONEncoder().encode(Payload(text: trimmed, ids: ids)).base64EncodedString()
    }

    static func instructionTokens(_ text: String) throws -> [Int] {
        guard !text.unicodeScalars.contains(where: {
            $0.value != 10 && CharacterSet.controlCharacters.contains($0)
        }) else { throw Failure.controls }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.utf8.count <= VlaTask.instructionByteLimit else { throw Failure.bytes }
        guard !trimmed.contains("<|"), !trimmed.contains("|>") else { throw Failure.reserved }

        let tokenizer = try load()
        let tokens = try tokenizer.encode(trimmed)
        guard (1...128).contains(tokens.count) else { throw Failure.tokens }
        return tokens
    }

    private static let digest = "a5d85b6dcc535e6b93115a9ef287e6132fdbf30270da6218194ba742261173c7"
    private static let cache = NSCache<NSString, Tokenizer>()

    private static func load() throws -> Tokenizer {
        if let existing = cache.object(forKey: digest as NSString) { return existing }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/share/g1-stage-c/language/tokenizer.json")
        guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              file.isRegularFile == true, let length = file.fileSize, length <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { throw Failure.missing }
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              let tokenizer = try? Tokenizer(data) else { throw Failure.incompatible }
        cache.setObject(tokenizer, forKey: digest as NSString)
        return tokenizer
    }

    private final class Tokenizer {
        private struct Definition: Decodable {
            struct Model: Decodable {
                let vocab: [String: Int]
                let merges: [String]
            }
            struct AddedToken: Decodable { let content: String }
            let model: Model
            let added_tokens: [AddedToken]
        }

        private struct Pair: Hashable {
            let left: Int
            let right: Int
        }
        private struct Merge {
            let rank: Int
            let result: Int
        }

        // The pinned tokenizer isolates matches before applying ByteLevel BPE.
        private let split: NSRegularExpression
        private let reserved: [String]
        private let bytes: [Int]
        private let merges: [Pair: Merge]

        init(_ data: Data) throws {
            split = try NSRegularExpression(
                pattern: #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
            )
            let definition = try JSONDecoder().decode(Definition.self, from: data)
            reserved = definition.added_tokens.map(\.content)
            let vocab = definition.model.vocab
            // GPT byte alphabet. Non-printing bytes get successive scalars from U+0100.
            var extra = 256
            var table = [Int]()
            for byte in 0..<256 {
                let literal = (33...126).contains(byte) || (161...172).contains(byte) || byte >= 174
                guard let symbol = UnicodeScalar(literal ? byte : extra),
                      let token = vocab[String(symbol)] else { throw Failure.incompatible }
                if !literal { extra += 1 }
                table.append(token)
            }
            bytes = table

            var rules = [Pair: Merge]()
            rules.reserveCapacity(definition.model.merges.count)
            for (rank, rule) in definition.model.merges.enumerated() {
                guard let space = rule.firstIndex(of: " ") else { throw Failure.incompatible }
                let a = String(rule[..<space])
                let b = String(rule[rule.index(after: space)...])
                guard let left = vocab[a], let right = vocab[b],
                      let merged = vocab[a + b] else { throw Failure.incompatible }
                rules[Pair(left: left, right: right)] = Merge(rank: rank, result: merged)
            }
            merges = rules
        }

        func encode(_ text: String) throws -> [Int] {
            let normalized = text.precomposedStringWithCanonicalMapping
            guard !reserved.contains(where: { normalized.contains($0) }) else { throw Failure.reserved }
            // Regex boundaries are UTF-16 offsets, including those within a Swift Character.
            let source = normalized as NSString
            let range = NSRange(location: 0, length: source.length)
            var result = [Int]()
            var cursor = 0
            for match in split.matches(in: normalized, range: range) {
                guard match.range.location == cursor else { throw Failure.incompatible }
                let piece = source.substring(with: match.range)
                var word = piece.utf8.map { bytes[Int($0)] }
                // At most 512 input bytes. Resolve rank ties left-to-right.
                while word.count > 1 {
                    var best: (index: Int, merge: Merge)?
                    for i in 1..<word.count {
                        let pair = Pair(left: word[i - 1], right: word[i])
                        if let merge = merges[pair], merge.rank < (best?.merge.rank ?? Int.max) {
                            best = (i - 1, merge)
                        }
                    }
                    guard let best else { break }
                    word[best.index] = best.merge.result
                    word.remove(at: best.index + 1)
                }
                result.append(contentsOf: word)
                cursor = NSMaxRange(match.range)
            }
            guard cursor == source.length, result.allSatisfy({ (0..<151643).contains($0) }) else {
                throw Failure.incompatible
            }
            return result
        }
    }
}
