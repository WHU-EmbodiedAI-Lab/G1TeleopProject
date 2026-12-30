import XCTest
@testable import G1Controller

final class ChatVoiceTests: XCTestCase {
    func testAutomaticLanguageAndExplicitSpeakerAreIndependentOfMicrophone() {
        var voice = ChatVoice()
        XCTAssertEqual(voice.speaker(for: "G1 机器人", locale: "en-US"), 0)
        XCTAssertEqual(voice.speaker(for: "Hello, G1", locale: "zh-CN"), 1)
        XCTAssertEqual(voice.speaker(for: "123", locale: "en-US"), 1)
        XCTAssertEqual(voice.speaker(for: "123", locale: "zh-CN"), 0)
        voice.selectedID = 0
        XCTAssertEqual(voice.speaker(for: "English", locale: "en-US"), 0)
        voice.selectedID = 1
        XCTAssertEqual(voice.speaker(for: "中文", locale: "zh-CN"), 1)
        voice.setPreset(id: 17, name: "备用")
        voice.selectedID = 17
        XCTAssertEqual(voice.speaker(for: "中文", locale: "zh-CN"), 17)
    }

    func testOnlyKnownIDsArePresetAndCustomIDsAreStrict() {
        XCTAssertEqual(ChatVoice().choices.map(\.id), [0, 1])
        for value in ["0", "1", "65536", "-2", "2.4", "+2", "", "2\n3", "3 a"] {
            XCTAssertNil(ChatVoice.customID(value))
        }
        XCTAssertEqual(ChatVoice.customID(" 002 "), 2)
        XCTAssertEqual(ChatVoice.customID("65535"), 65535)
        var voice = ChatVoice()
        voice.setPreset(id: 0, name: "替换中文")
        voice.setPreset(id: 1, name: "替换英文")
        voice.setPreset(id: 12, name: "候选")
        voice.setPreset(id: 12, name: " 修改 ")
        voice.setPreset(id: 13, name: "非法\n名称")
        voice.setPreset(id: 14, name: String(repeating: "声", count: 25))
        XCTAssertEqual(voice.custom, [.init(id: 12, name: "修改")])
        voice.selectedID = 12
        voice.removePreset(id: 12)
        XCTAssertNil(voice.selectedID)
        XCTAssertEqual(voice.choices, ChatVoice.builtIn)
    }

    func testLongTextIsPacedAtSentenceBoundariesAndUnicodeIsPreserved() throws {
        let first = "第一句，接下来还有很多内容。"
        let family = "👨‍👩‍👧‍👦"
        let text = first + String(repeating: "字", count: 239) + family + String(repeating: "好", count: 280)
        let segments = try ChatVoice.segments(text)
        XCTAssertEqual(segments.first, first)
        XCTAssertTrue(segments.allSatisfy { $0.unicodeScalars.count <= 240 && $0.utf8.count <= 960 })
        XCTAssertTrue(segments.contains { $0.hasPrefix(family) })
        XCTAssertEqual(segments.joined(), text)
        XCTAssertEqual(try ChatVoice.segments(" G1\n\"Hello\" "), ["G1\n\"Hello\""])
    }

    func testRejectEmptyNullAndSingleOversizedGrapheme() {
        for invalid in ["\n ", "", "a\u{0}b", "a" + String(repeating: "\u{0301}", count: 240)] {
            XCTAssertThrowsError(try ChatVoice.segments(invalid))
        }
    }
}
