import Foundation
import Combine

@MainActor protocol ChatInput: AnyObject {
    func start(macMicrophone: Bool, locale: String, onPartial: @escaping (String) -> Void,
               onFinal: @escaping (String) -> Void, onError: @escaping (String) -> Void,
               onReady: (() -> Void)?)
    func appendPCM(_ data: Data)
    func stop()
}
extension ChatSpeechInput: ChatInput {}

struct ChatPreferences: Codable {
    enum Source: String, CaseIterable, Codable {
        case mac = "Mac"
        case g1 = "G1"
    }
    var api = ChatSettings()
    var source = Source.mac
    var locale = "zh-CN"
    var speak = true
    var autoSend = true
    var tailMS = 900
    static let key = "g1.chat.preferences.v1"

    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(Self.self, from: data),
              (try? settings.api.validate()) != nil,
              ["zh-CN", "en-US"].contains(settings.locale),
              (500...3000).contains(settings.tailMS) else { return Self() }
        return settings
    }
}

@MainActor final class ChatModel: ObservableObject {
    enum Phase: Equatable { case idle, authorizing, listening, requesting, playing, settling }
    struct Message: Identifiable {
        let id = UUID()
        let user: String
        let source: ChatPreferences.Source?
        var answer = ""
        var complete = false
        var details = ChatDetails()
    }
    typealias Reply = (String, [ChatTurn], ChatSettings, String, @escaping ChatAPI.Details, @escaping ChatAPI.Delta) async throws -> String
    typealias Speak = @MainActor (String, UInt16) async throws -> Void

    @Published private(set) var preferences: ChatPreferences
    @Published private(set) var voice: ChatVoice
    @Published private(set) var phase = Phase.idle
    @Published private(set) var messages: [Message] = []
    @Published private(set) var listeningEnabled = false
    @Published private(set) var partial = ""
    @Published private(set) var hasKey = false
    @Published private(set) var loadingKey = false
    @Published var draft = ""
    @Published var issue: String?
    let audio: ChatAudioLink
    private let input: any ChatInput
    private let defaults: UserDefaults
    private let keychain = ChatKeychain()
    private let reply: Reply
    private let speak: Speak
    private var apiKey: String?
    private var host: String?
    private var work: Task<Void, Never>?
    private var generation = 0
    private var quietUntil = ContinuousClock.now
    var busy: Bool { phase == .requesting || phase == .playing || phase == .settling }

    init(defaults: UserDefaults = .standard, audio: ChatAudioLink? = nil, input: (any ChatInput)? = nil,
         apiKey: String? = nil, reply: @escaping Reply = ChatAPI.reply,
         speak: Speak? = nil) {
        self.defaults = defaults
        preferences = .load(defaults)
        voice = .load(defaults)
        self.input = input ?? ChatSpeechInput()
        self.reply = reply
        self.apiKey = apiKey
        hasKey = apiKey != nil
        let link = audio ?? ChatAudioLink()
        self.audio = link
        self.speak = speak ?? { text, speaker in try await link.speak(text, speakerID: speaker) }
        link.onMicError = { [weak self] in self?.failInput("无法打开 G1 麦克风，请检查 PC2 的 br0 音频组播。") }
        link.onDisconnect = { [weak self] in self?.lostAudio() }
    }

    func loadKey() async {
        guard !loadingKey, !hasKey else { return }
        loadingKey = true
        defer { loadingKey = false }
        do {
            apiKey = try await keychain.read()
            hasKey = apiKey != nil
        } catch { issue = error.localizedDescription }
    }

    func save(_ api: ChatSettings, newKey: String, removeKey: Bool) async throws {
        try api.validate()
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if removeKey {
            try await keychain.remove()
            apiKey = nil
        } else if !key.isEmpty {
            guard (16...512).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw InvalidKey()
            }
            try await keychain.save(key)
            apiKey = key
        }
        hasKey = apiKey != nil
        update { $0.api = api }
        issue = nil
    }

    struct InvalidKey: LocalizedError {
        var errorDescription: String? { "请检查密钥长度，去掉空格和换行。" }
    }

    func update(_ edit: (inout ChatPreferences) -> Void) {
        let before = preferences
        edit(&preferences)
        defaults.set(try? JSONEncoder().encode(preferences), forKey: ChatPreferences.key)
        if before.source != preferences.source || before.locale != preferences.locale ||
            before.autoSend != preferences.autoSend {
            setListening(false)
        }
    }

    func saveVoice(_ value: ChatVoice) {
        guard !busy, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: ChatVoice.key)
        voice = value
    }

    func setHost(_ value: String?) {
        guard value != host else { return }
        if host != nil { lostAudio(); audio.disconnect() }
        host = value
        if let value { audio.connect(value) }
    }

    private func lostAudio() {
        if phase == .playing || preferences.source == .g1 || (busy && preferences.speak) {
            setListening(false)
            if phase == .playing { stop() }
        }
    }

    func leave() {
        setListening(false)
        stop()
        setHost(nil)
    }

    func setListening(_ enabled: Bool) {
        if enabled {
            guard preferences.source == .mac || audio.ready else {
                issue = "请先连接 G1 音频，或选择 Mac 麦克风。"
                return
            }
            guard !preferences.autoSend || hasKey else {
                issue = "请先在设置中添加 API Key，或关闭语音自动发送。"
                return
            }
            issue = nil
        }
        listeningEnabled = enabled
        if !busy { resetInput(); listenIfNeeded() }
    }

    private func resetInput() {
        generation &+= 1
        audio.stopMic()
        input.stop()
        partial = ""
        phase = .idle
    }

    private func failInput(_ text: String) {
        guard listeningEnabled, !busy else { return }
        setListening(false)
        issue = text
    }

    private func listenIfNeeded() {
        guard listeningEnabled, phase == .idle else { return }
        let id = generation, source = preferences.source
        if ContinuousClock.now < quietUntil {
            phase = .settling
            work = Task { [weak self, quietUntil] in
                do { try await Task.sleep(until: quietUntil, clock: .continuous) } catch { return }
                self?.finish(id: id)
            }
            return
        }
        phase = .authorizing
        input.start(macMicrophone: source == .mac, locale: preferences.locale, onPartial: { [weak self] text in
            guard let self, generation == id else { return }
            partial = text
        }, onFinal: { [weak self] text in
            guard let self, generation == id, phase == .listening else { return }
            if preferences.autoSend {
                submit(text, source: source)
            } else {
                setListening(false)
                draft += (draft.isEmpty ? "" : " ") + text
            }
        }, onError: { [weak self] message in
            guard let self, generation == id else { return }
            failInput(message)
        }, onReady: { [weak self] in
            guard let self, generation == id, phase == .authorizing else { return }
            phase = .listening
            if source == .g1 {
                audio.startMic { [weak self] data in
                    guard let self, generation == id, phase == .listening else { return }
                    input.appendPCM(data)
                }
            }
        })
    }

    func send() { submit(draft, source: nil) }

    private func submit(_ content: String, source: ChatPreferences.Source?) {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        guard let apiKey else { issue = "请先在设置中添加 DeepSeek API Key。"; return }
        resetInput()
        issue = nil
        if source == nil { draft = "" }
        let api = preferences.api, id = generation
        let history = messages.filter(\.complete).suffix(api.historyTurns).map { ChatTurn(user: $0.user, assistant: $0.answer, details: $0.details) }
        messages.append(Message(user: text, source: source))
        phase = .requesting
        let speaker = preferences.speak ? audio.connectionID : nil
        work = Task { [weak self, reply] in
            do {
                let result = try await reply(text, history, api, apiKey, { [weak self] details in
                    guard let self, generation == id, phase == .requesting else { return }
                    messages[messages.count - 1].details = details
                }) { [weak self] delta in
                    guard let self, generation == id, phase == .requesting else { return }
                    messages[messages.count - 1].answer += delta
                }
                guard let self, generation == id else { return }
                messages[messages.count - 1].answer = result
                messages[messages.count - 1].complete = true
                if let speaker, speaker == audio.connectionID, preferences.speak {
                    try await play(result, speakerID: voice.speaker(for: result, locale: preferences.locale), id: id)
                }
                finish(id: id)
            } catch { self?.finish(id: id, error: error) }
        }
    }

    func replay(_ message: Message) {
        guard message.complete else { return }
        startPlayback(message.answer, speakerID: voice.speaker(for: message.answer, locale: preferences.locale))
    }

    func preview(_ text: String, speakerID: UInt16) {
        guard !busy else { return }
        guard audio.ready else { issue = "请先连接 G1 音频再试听。"; return }
        let sample = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sample.isEmpty, sample.unicodeScalars.count <= 120, !sample.utf8.contains(0) else {
            issue = "请填写 1 至 120 字的试听文字。"
            return
        }
        startPlayback(sample, speakerID: speakerID)
    }

    private func startPlayback(_ text: String, speakerID: UInt16) {
        guard !busy, audio.ready else { return }
        issue = nil
        resetInput()
        let id = generation
        phase = .playing
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await play(text, speakerID: speakerID, id: id)
                finish(id: id)
            } catch { finish(id: id, error: error) }
        }
    }

    private func play(_ text: String, speakerID: UInt16, id: Int) async throws {
        guard generation == id, !Task.isCancelled else { return }
        phase = .playing
        try await speak(text, speakerID)
        guard generation == id else { return }
        phase = .settling
        try await Task.sleep(for: .milliseconds(preferences.tailMS))
    }

    private func finish(id: Int, error: Error? = nil) {
        guard generation == id else { return }
        work = nil
        if let error {
            // No automatic retry or open mic when playback status is uncertain.
            listeningEnabled = false
            issue = error.localizedDescription
            if phase == .playing { deferMicrophone() }
            if phase == .requesting, draft.isEmpty { draft = messages.last?.user ?? "" }
        }
        resetInput()
        listenIfNeeded()
    }

    private func deferMicrophone() {
        // Native TTS cannot reliably interrupt an utterance already accepted.
        quietUntil = .now + .milliseconds(1000 + preferences.tailMS)
    }

    func stop() {
        guard busy else { return }
        if phase == .playing { issue = "已取消后续播报。G1 可能仍在朗读当前段，请听到结束后再开启识别。" }
        if phase == .playing || phase == .settling { deferMicrophone() }
        generation &+= 1
        work?.cancel()
        work = nil
        audio.stopPlayback()
        listeningEnabled = false
        phase = .idle
    }

    func clear() {
        setListening(false)
        stop()
        messages.removeAll()
        draft = ""
        issue = nil
    }
}
