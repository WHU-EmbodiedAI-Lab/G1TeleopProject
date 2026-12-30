import AVFoundation
import XCTest
@testable import G1Controller

final class ChatSpeechInputTests: XCTestCase {
    func testRobotPCMHandlesFragmentedLittleEndianSamples() throws {
        var stream = ChatSpeechPCM()
        XCTAssertNil(try stream.decode(Data([0x00])))
        XCTAssertNil(try stream.decode(Data()))
        let first = try XCTUnwrap(stream.decode(Data([0x80, 0x00, 0x40, 0xff])))
        XCTAssertEqual(first.format.sampleRate, 16_000)
        XCTAssertEqual(first.format.channelCount, 1)
        XCTAssertEqual(first.frameLength, 2)
        let samples = try XCTUnwrap(first.floatChannelData?[0])
        XCTAssertEqual(samples[0], -1)
        XCTAssertEqual(samples[1], 0.5)
        let second = try XCTUnwrap(stream.decode(Data([0x7f])))
        XCTAssertEqual(second.floatChannelData?[0][0], 32767 / Float(32768))
    }

    func testSilenceWaitsForStableTextThenFinalization() {
        var state = ChatSpeechEndpoint(now: 0)
        state.input(voice: true, now: 1)
        state.update(" 你好 ", now: 1.2)
        state.update("你好，G1", now: 2)
        XCTAssertEqual(state.poll(now: 2.6), .listen)
        state.input(voice: true, now: 3)
        XCTAssertEqual(state.poll(now: 3.2), .listen)
        state.update("你好，G1", now: 3.6)
        XCTAssertEqual(state.poll(now: 4), .endAudio)
        state.update("你好，G1！", now: 4.2)
        XCTAssertEqual(state.poll(now: 5), .listen)
        XCTAssertEqual(state.poll(now: 5.6), .finish)
        XCTAssertEqual(state.text, "你好，G1！")
    }

    func testConstantNoiseDoesNotHangAndSilenceDoesNotSubmit() {
        var state = ChatSpeechEndpoint(now: 0)
        state.update(" \n ", now: 1)
        state.input(voice: false, now: 49)
        XCTAssertEqual(state.poll(now: 49), .listen)
        XCTAssertEqual(state.poll(now: 51), .rotate)
        XCTAssertTrue(state.text.isEmpty)
        state = ChatSpeechEndpoint(now: 0)
        state.update("早上好", now: 0.1)
        state.input(voice: true, now: 2.9)
        XCTAssertEqual(state.poll(now: 3), .endAudio)
    }

    func testNoAudioFramesTriggersInputError() {
        var state = ChatSpeechEndpoint(now: 10)
        state.input(voice: false, now: 12)
        XCTAssertEqual(state.poll(now: 19), .listen)
        XCTAssertEqual(state.poll(now: 20), .lostInput)
    }

    @MainActor func testOnlyActiveSourceGetsAuthorizationCallback() async {
        let asking = expectation(description: "Mac permission pending")
        let denied = expectation(description: "G1 permission check")
        let (prompt, continuation) = AsyncStream<Void>.makeStream()
        let speech = ChatSpeechInput { mac in
            if mac {
                asking.fulfill()
                for await _ in prompt {}
                return "旧音源已拒绝"
            }
            return "已拒绝"
        }
        let unexpected: (String) -> Void = { _ in XCTFail("Unexpected speech callback") }
        speech.start(macMicrophone: true, locale: "zh-CN", onPartial: unexpected, onFinal: unexpected,
                     onError: unexpected, onReady: { XCTFail() })
        await fulfillment(of: [asking], timeout: 2)
        speech.start(macMicrophone: false, locale: "zh-CN", onPartial: unexpected, onFinal: unexpected,
                     onError: { error in
                         XCTAssertEqual(error, "已拒绝")
                         denied.fulfill()
                     }, onReady: { XCTFail() })
        continuation.finish()
        await fulfillment(of: [denied], timeout: 2)
        speech.stop()
    }
}
