import XCTest
@testable import G1Controller

final class VlaInstructionTests: XCTestCase {
    private struct Encoded: Decodable {
        let text: String
        let ids: [Int]
    }

    private func encoded(_ text: String) throws -> Encoded {
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/share/g1-stage-c/language/tokenizer.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "Requires the deployed N1.7 tokenizer")
        let data = try XCTUnwrap(Data(base64Encoded: try VlaInstruction.encode(text)))
        return try JSONDecoder().decode(Encoded.self, from: data)
    }

    func testBlankAndInvalidTemplateInput() throws {
        XCTAssertEqual(try VlaInstruction.encode("  \n"), "")
        for text in ["<|image_pad|>", "x|>", "one\ttwo", "delete\u{0}me", String(repeating: "瓶", count: 171)] {
            XCTAssertThrowsError(try VlaInstruction.encode(text))
        }
    }

    func testOriginalSingleImageTemplate() throws {
        // Expected IDs come from the original N1.7 single-camera prompt.json.
        let text = "pick up the lemon tea carton with your right hand and place it on the white plate"
        let value = try encoded(" " + text + "\n")
        XCTAssertEqual(value.text, text)
        XCTAssertEqual(Array(value.ids.prefix(4)), [151644, 872, 198, 151652])
        XCTAssertEqual(Array(value.ids.dropFirst(4).prefix(64)), Array(repeating: 151655, count: 64))
        XCTAssertEqual(Array(value.ids.dropFirst(68)), [
            151653, 29245, 705, 279, 29464, 15243, 7406, 263, 448, 697, 1290,
            1424, 323, 1992, 432, 389, 279, 4158, 11968, 151645, 198
        ])
    }

    func testChineseNewlineAndNFC() throws {
        let text = "左手\ne\u{301}"
        let value = try encoded(text)
        XCTAssertEqual(Array(value.text.utf8), Array(text.utf8))
        XCTAssertEqual(Array(value.ids.dropFirst(69)), [110651, 198, 963, 151645, 198])
        XCTAssertEqual(value.ids, try encoded("左手\né").ids)
    }

    func testUserTokensAreNeverTruncated() throws {
        let max = String(repeating: "1", count: 128)
        let value = try encoded(max)
        XCTAssertEqual(value.ids.count, 199)
        XCTAssertThrowsError(try VlaInstruction.encode(max + "2"))
        XCTAssertThrowsError(try VlaInstruction.encode("<think>"))
    }
}
