import SwiftUI
import XCTest
@testable import G1Controller

@MainActor private final class TestInput: ChatInput {
    var starts = [Bool]()
    var frames = [Data]()
    var started = false
    var partial: ((String) -> Void)?
    var final: ((String) -> Void)?
    func start(macMicrophone: Bool, locale: String, onPartial: @escaping (String) -> Void,
               onFinal: @escaping (String) -> Void, onError: @escaping (String) -> Void,
               onReady: (() -> Void)?) {
        starts.append(macMicrophone)
        partial = onPartial
        final = onFinal
        started = true
        onReady?()
    }
    func stop() { started = false }
    func appendPCM(_ data: Data) { frames.append(data) }
}

final class ChatModelTests: XCTestCase {
    private let fakeKey = String(repeating: "X", count: 30)
    private func defaults() -> UserDefaults {
        let name = "G1ControllerTests.chat." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    // Real pipe protocol and PC2 event loop. No SSH, network, audio hardware or SDK.
    @MainActor private func fakeAudio() -> ChatAudioLink {
        ChatAudioLink { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            let fixture = #"""
            class Audio:
                level = 27
                def GetVolume(self): return 0, {"volume": self.level}
                def SetVolume(self, v):
                    self.level = v
                    return 0
                tts_index = 0
                count = 0
                def TtsMaker(self, text, speaker_id):
                    self.count += 1
                    if self.tts_index != self.count: return 99
                    self.tts_index += self.tts_index
                    if speaker_id == 42: return 42
                    if speaker_id == 15 and text != "你好\n\x27中文\x27 \\":
                        return 55
                    if speaker_id == 9: return 0
                    def event(state, topic="rt/audio_msg"):
                        msg = type("Message", (), {"data":json.dumps({"play_state":state})})()
                        playback_state(msg, topic)
                    event(0)
                    event(1)
                    event(0, "rt/audio_msg/filter")
                    if speaker_id == 7:
                        threading.Timer(0.24, event, (0,)).start()
                    else:
                        event(0)
                    if speaker_id == 11: return 11
                    return 0
            client = Audio()
            def microphone():
                a, b = socket.socketpair()
                b.send(bytes([1, 0, 2, 0]))
                peers.append(b)
                return a
            peers = []
            run()
            """#
            let code = ChatAudioBridge.program.dropLast("run()".count) + fixture
            process.arguments = ["-I", "-S", "-u", "-c", String(code)]
            return process
        }
    }

    @MainActor private func until(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() {
            if .now >= deadline {
                XCTFail("Timed out", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor func testVoicePausesBeforeReplyAndThroughPlaybackThenRearmsBothSources() async throws {
        for source in ChatPreferences.Source.allCases {
            let input = TestInput(), audio = fakeAudio()
            let chat = ChatModel(defaults: defaults(), audio: audio, input: input, apiKey: fakeKey, reply: { text, _, _, _, _, delta in
                XCTAssertEqual(text, "你好")
                delta("欢迎")
                return "欢迎"
            }, speak: { _, _ in
                await MainActor.run { XCTAssertFalse(input.started) }
                try await Task.sleep(for: .milliseconds(120))
            })
            chat.setHost("fixture.local")
            defer { chat.leave() }
            try await until { audio.volume == 27 }
            chat.update { $0.source = source; $0.tailMS = 500 }
            chat.draft = "未完成的文字"
            chat.setListening(true)
            XCTAssertEqual(input.starts, [source == .mac])
            if source == .g1 { try await until { input.frames == [Data([1, 0, 2, 0])] } }
            let late = try XCTUnwrap(input.final)
            late("你好")
            XCTAssertFalse(input.started)
            XCTAssertEqual(chat.phase, .requesting)
            try await until { chat.phase == .playing }
            late("欢迎")
            XCTAssertFalse(input.started)
            try await until { chat.phase == .settling }
            XCTAssertFalse(input.started)
            try await until { chat.phase == .listening }
            XCTAssertEqual(input.starts.count, 2)
            late("过期的回声")
            XCTAssertEqual(chat.messages.count, 1)
            XCTAssertEqual(chat.draft, "未完成的文字")
            XCTAssertTrue(chat.messages[0].complete)
            XCTAssertEqual(chat.messages[0].answer, "欢迎")
            chat.replay(chat.messages[0])
            XCTAssertFalse(input.started)
            chat.setListening(false)
            try await until { !chat.busy }
            XCTAssertFalse(input.started)
        }
    }

    @MainActor func testAudioProtocolAndVolumeReadBack() async throws {
        let audio = fakeAudio()
        audio.connect("fixture.local")
        defer { audio.disconnect() }
        try await until { audio.volume == 27 }
        audio.updateVolume(101)
        XCTAssertFalse(audio.changingVolume)
        audio.updateVolume(0)
        try await until { audio.volume == 0 }
        audio.updateVolume(83)
        try await until { audio.volume == 83 }
        let start = ContinuousClock.now
        try await audio.speak("延时回执", speakerID: 7)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(220))
        try await audio.speak("你好\n'中文' \\", speakerID: 15)
        try await audio.speak(String(repeating: "好", count: 605), speakerID: 65535)
        for id: UInt16 in [42, 11] {
            do {
                try await audio.speak("拒绝测试", speakerID: id)
                XCTFail("Expected speaker refusal")
            } catch let ChatAudioLink.Failure.rejected(speaker, code) {
                XCTAssertEqual(speaker, id)
                XCTAssertEqual(code, Int(id))
            }
        }
    }

    @MainActor func testMicChangeAndDictationAreExplicitAndDoNotSend() {
        let input = TestInput()
        let chat = ChatModel(defaults: defaults(), input: input, reply: { _, _, _, _, _, _ in
            XCTFail("Unexpected request")
            return ""
        })
        chat.setListening(true)
        XCTAssertFalse(chat.listeningEnabled)
        chat.update { $0.autoSend = false }
        chat.setListening(true)
        input.partial?("听")
        XCTAssertEqual(chat.partial, "听")
        input.final?("听写内容")
        XCTAssertEqual(chat.draft, "听写内容")
        XCTAssertFalse(input.started)
        chat.setListening(true)
        let oldFinal = input.final
        chat.update { $0.source = .g1 }
        oldFinal?("过期结果")
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertEqual(chat.draft, "听写内容")
        chat.setListening(true)
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertNotNil(chat.issue)
    }

    @MainActor func testCancelledReplyDoesNotReopenMicrophoneOrRepopulateTranscript() async throws {
        let input = TestInput()
        let chat = ChatModel(defaults: defaults(), input: input, apiKey: fakeKey, reply: { _, _, _, _, _, delta in
            delta("部分")
            try? await Task.sleep(for: .seconds(20))
            delta("过期")
            return "过期"
        })
        chat.setListening(true)
        chat.draft = "手动输入"
        chat.send()
        XCTAssertFalse(input.started)
        try await until { chat.messages.last?.answer == "部分" }
        chat.clear()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(input.started)
        XCTAssertFalse(chat.listeningEnabled)
    }

    @MainActor func testDisconnectDuringPlaybackClosesRecognition() async throws {
        let input = TestInput(), audio = fakeAudio()
        let chat = ChatModel(defaults: defaults(), audio: audio, input: input, apiKey: fakeKey,
                             reply: { _, _, _, _, _, _ in "回复" },
                             speak: { _, _ in try await Task.sleep(for: .seconds(10)) })
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.setListening(true)
        input.final?("提问")
        try await until { chat.phase == .playing }
        audio.disconnect(failed: true)
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertFalse(input.started)
        XCTAssertEqual(chat.phase, .idle)
    }

    @MainActor func testReplacingRobotWhileWaitingNeverSpeaksToAnotherRobot() async throws {
        let audio = fakeAudio(), input = TestInput()
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let chat = ChatModel(defaults: defaults(), audio: audio, input: input, apiKey: fakeKey,
                             reply: { _, _, _, _, _, _ in
                                 for await _ in gate {}
                                 return "旧会话"
                             }, speak: { _, _ in XCTFail("Reply crossed robot sessions") })
        defer { chat.leave(); resume.finish() }
        chat.setHost("first.local")
        try await until { audio.ready }
        let oldID = audio.connectionID
        chat.setListening(true)
        input.final?("提问")
        chat.setHost("next.local")
        try await until { audio.ready && audio.connectionID != oldID }
        resume.finish()
        try await until { !chat.busy }
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertEqual(chat.messages.last?.answer, "旧会话")
    }

    @MainActor func testStopAndQuickRearmStillWaitForTail() async throws {
        let audio = fakeAudio(), input = TestInput()
        let chat = ChatModel(defaults: defaults(), audio: audio, input: input, apiKey: fakeKey,
                             reply: { _, _, _, _, _, _ in "回复" },
                             speak: { _, _ in try await Task.sleep(for: .seconds(15)) })
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.update { $0.tailMS = 500 }
        chat.setListening(true)
        input.final?("提问")
        try await until { chat.phase == .playing }
        chat.stop()
        chat.setListening(true)
        XCTAssertEqual(chat.phase, .settling)
        XCTAssertFalse(input.started)
        try await until { chat.phase == .listening }
        XCTAssertTrue(input.started)
        chat.leave()
        XCTAssertFalse(input.started)
        XCTAssertFalse(audio.ready)
    }

    @MainActor func testRequestFailureClosesMicAndDoesNotResendOrRememberPartialReply() async throws {
        let input = TestInput()
        let chat = ChatModel(defaults: defaults(), input: input, apiKey: fakeKey,
                             reply: { question, history, _, _, _, delta in
                                 if question == "语音提问" {
                                     delta("中断")
                                     throw URLError(.timedOut)
                                 }
                                 XCTAssertTrue(history.isEmpty)
                                 return "新回复"
                             })
        chat.setListening(true)
        input.final?("语音提问")
        try await until { !chat.busy }
        XCTAssertFalse(input.started)
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertFalse(chat.messages[0].complete)
        XCTAssertEqual(chat.draft, "语音提问")
        chat.draft = "下一条"
        chat.send()
        try await until { !chat.busy }
        XCTAssertEqual(chat.messages.count, 2)
        XCTAssertEqual(chat.messages.last?.answer, "新回复")
    }

    @MainActor func testNoKeyOrConversationsInPreferences() async throws {
        let prefs = defaults()
        let chat = ChatModel(defaults: prefs, apiKey: fakeKey, reply: { _, _, _, _, _, _ in "私密回复" })
        chat.update { $0.source = .g1; $0.api.historyTurns = 2 }
        chat.draft = "私密问题"
        chat.send()
        try await until { chat.messages.last?.complete == true }
        let data = try XCTUnwrap(prefs.data(forKey: ChatPreferences.key))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(fakeKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("私密"))
        let fresh = ChatModel(defaults: prefs)
        XCTAssertEqual(fresh.preferences.source, .g1)
        XCTAssertEqual(fresh.preferences.api.historyTurns, 2)
        XCTAssertFalse(fresh.listeningEnabled)
        XCTAssertTrue(fresh.messages.isEmpty)
    }

    @MainActor func testNativeVoicePreferencesSurviveRestartWithoutChangingLegacySettings() throws {
        let store = defaults()
        var old = ChatPreferences()
        old.api.historyTurns = 3
        old.source = .g1
        old.tailMS = 1800
        let data = try JSONEncoder().encode(old)
        store.set(data, forKey: ChatPreferences.key)
        let chat = ChatModel(defaults: store)
        XCTAssertNil(chat.voice.selectedID)
        var updated = chat.voice
        updated.setPreset(id: 32, name: "备用")
        updated.setPreset(id: 17, name: "展厅")
        updated.selectedID = 17
        chat.saveVoice(updated)
        XCTAssertEqual(store.data(forKey: ChatPreferences.key), data)
        let restored = ChatModel(defaults: store)
        XCTAssertEqual(restored.voice, updated)
        XCTAssertEqual(restored.preferences.tailMS, 1800)
        XCTAssertEqual(restored.preferences.source, .g1)
        XCTAssertEqual(restored.preferences.api.historyTurns, 3)
        store.set(Data("bad data".utf8), forKey: ChatVoice.key)
        let repaired = ChatModel(defaults: store)
        XCTAssertEqual(repaired.voice, ChatVoice())
        XCTAssertEqual(repaired.preferences.tailMS, 1800)
    }

    @MainActor func testNativeAutoReplyAndReplayUseCurrentVoice() async throws {
        let audio = fakeAudio()
        var spoken = [UInt16]()
        let chat = ChatModel(defaults: defaults(), audio: audio, apiKey: fakeKey,
                             reply: { _, _, _, _, _, _ in "Hello" },
                             speak: { text, id in
                                 XCTAssertEqual(text, "Hello")
                                 spoken.append(id)
                             })
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.update { $0.tailMS = 500 }
        chat.draft = "用英文问好"
        chat.send()
        try await until { !chat.busy }
        XCTAssertEqual(spoken, [1])
        var chosen = ChatVoice()
        chosen.setPreset(id: 8, name: "备用")
        chosen.selectedID = 8
        chat.saveVoice(chosen)
        chat.replay(try XCTUnwrap(chat.messages.last))
        try await until { !chat.busy }
        XCTAssertEqual(spoken, [1, 8])
    }

    @MainActor func testNativePreviewDoesNotUseChatOrChangeDraftAndPausesMic() async throws {
        let prefs = defaults(), input = TestInput(), audio = fakeAudio()
        var spoken = [UInt16]()
        let chat = ChatModel(defaults: prefs, audio: audio, input: input, reply: { _, _, _, _, _, _ in
            XCTFail("Preview contacted the model")
            return ""
        }, speak: { text, id in
            XCTAssertFalse(input.started)
            XCTAssertEqual(text, "试听文字")
            spoken.append(id)
        })
        chat.update { $0.speak = false; $0.autoSend = false; $0.tailMS = 500 }
        chat.draft = "尚未发送"
        chat.preview("试听文字", speakerID: 2)
        XCTAssertFalse(chat.busy)
        XCTAssertNotNil(chat.issue)
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.preview(String(repeating: "长", count: 121), speakerID: 2)
        XCTAssertFalse(chat.busy)
        chat.setListening(true)
        let late = try XCTUnwrap(input.final)
        chat.preview("试听文字", speakerID: 23)
        XCTAssertFalse(input.started)
        chat.preview("重复", speakerID: 11)
        late("回声")
        try await until { chat.phase == .settling }
        XCTAssertFalse(input.started)
        try await until { chat.phase == .listening }
        XCTAssertEqual(spoken, [23])
        XCTAssertEqual(chat.draft, "尚未发送")
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertNil(prefs.data(forKey: ChatVoice.key))
        XCTAssertFalse(chat.hasKey)
    }

    @MainActor func testStopBeforePreviewTaskStartsCannotResurrectPlayback() async throws {
        let audio = fakeAudio()
        let chat = ChatModel(defaults: defaults(), audio: audio,
                             speak: { _, _ in XCTFail("Cancelled preview still played") })
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.preview("取消", speakerID: 0)
        chat.stop()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertFalse(chat.listeningEnabled)
    }

    @MainActor func testAcceptedTTSWithoutEventsRequiresConfirmationAndNeverRearmsOnFailure() async throws {
        let input = TestInput(), audio = fakeAudio()
        let chat = ChatModel(defaults: defaults(), audio: audio, input: input)
        chat.setHost("fixture.local")
        defer { chat.leave() }
        try await until { audio.ready }
        chat.update { $0.autoSend = false; $0.tailMS = 500 }
        chat.setListening(true)
        chat.preview("等待确认", speakerID: 9)
        audio.confirmEnd()
        try await Task.sleep(for: .milliseconds(3100))
        try await until { audio.canConfirmEnd }
        XCTAssertEqual(chat.phase, .playing)
        XCTAssertFalse(input.started)
        audio.confirmEnd()
        try await until { chat.phase == .settling }
        XCTAssertFalse(input.started)
        try await until { chat.phase == .listening }
        chat.preview("错误", speakerID: 42)
        try await until { !chat.busy }
        XCTAssertFalse(chat.listeningEnabled)
        XCTAssertFalse(input.started)
        XCTAssertTrue(chat.issue?.contains("42") == true)
        XCTAssertFalse(audio.canConfirmEnd)
        chat.preview("停止", speakerID: 9)
        try await Task.sleep(for: .milliseconds(50))
        chat.stop()
        try await audio.speak("停止后再试", speakerID: 0)
        XCTAssertEqual(chat.phase, .idle)
    }

    func testAudioSSHHasNoControlOrForwarding() {
        let args = RobotTunnel.arguments(host: "fixture.local", port: nil, askpass: false)
        XCTAssertTrue(args.contains("ClearAllForwardings=yes"))
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertFalse(args.contains("-L"))
        XCTAssertFalse(ChatAudioBridge.remote.contains(".token"))
        XCTAssertFalse(ChatAudioBridge.program.contains("'"))
        XCTAssertTrue(ChatAudioBridge.program.contains(".TtsMaker("))
        XCTAssertFalse(ChatAudioBridge.program.contains(".PlayStream("))
        XCTAssertFalse(ChatAudioBridge.program.contains(".PlayStop("))
    }

    @MainActor func testPanelPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["G1_CHAT_PREVIEW"] else {
            throw XCTSkip("Supply G1_CHAT_PREVIEW to render synthetic messages.")
        }
        _ = NSApplication.shared
        let chat = ChatModel(defaults: defaults(), apiKey: fakeKey, reply: { _, _, _, _, _, _ in
            "你好，我是 G1 的对话助手。你可以直接打字，也可以选择 Mac 或 G1 麦克风和我聊天。"
        })
        chat.draft = "你好，可以介绍一下自己吗？"
        chat.send()
        try await until { !chat.busy }
        try await snapshot(ChatPanel(chat: chat, host: nil), at: path)
        try await snapshot(ChatVoicePanel(chat: chat, audio: chat.audio, editing: .constant(true)), at: path + ".voices.png")
        try await snapshot(ChatSettingsPanel(chat: chat, editing: .constant(true)), at: path + ".settings.png")
    }

    @MainActor private func snapshot<V: View>(_ root: V, at path: String) async throws {
        let view = NSHostingView(rootView: root
            .frame(width: 746, height: 535).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 535),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path))
    }
}
