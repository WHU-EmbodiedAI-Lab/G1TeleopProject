import AVFoundation
import Accelerate
import Speech

/// Stream reads need not end on a sample boundary. Never carry a byte between listening sessions.
struct ChatSpeechPCM {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
    private var tail: UInt8?

    mutating func decode(_ data: Data) throws -> AVAudioPCMBuffer? {
        guard !data.isEmpty else { return nil }
        var bytes = data
        if let tail { bytes.insert(tail, at: bytes.startIndex) }
        tail = bytes.count.isMultiple(of: 2) ? nil : bytes.last
        let count = bytes.count / 2
        guard count > 0 else { return nil }
        guard let format, let frames = AVAudioFrameCount(exactly: count),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = pcm.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        pcm.frameLength = frames
        bytes.withUnsafeBytes { bytes in
            for i in 0..<count {
                let raw = bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)
                samples[i] = Float(Int16(littleEndian: raw)) / 32768
            }
        }
        return pcm
    }
}

/// Apple can continue publishing partial text indefinitely. Give the recognizer
/// a short chance to finalize after silence, even in steady background noise.
struct ChatSpeechEndpoint {
    enum Action { case listen, endAudio, finish, rotate, lostInput }
    private let started: TimeInterval
    private var lastInput: TimeInterval
    private var lastVoice: TimeInterval
    private var changed: TimeInterval
    private var ended: TimeInterval?
    private(set) var text = ""

    init(now: TimeInterval) {
        started = now
        lastInput = now
        lastVoice = now
        changed = now
    }

    mutating func input(voice: Bool, now: TimeInterval) {
        lastInput = now
        if voice { lastVoice = now }
    }

    mutating func update(_ value: String, now: TimeInterval) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, text != clean else { return }
        text = clean
        changed = now
    }

    mutating func poll(now: TimeInterval) -> Action {
        if let ended { return now - ended >= 1.5 ? .finish : .listen }
        if now - lastInput >= 8 { return .lostInput }
        if text.isEmpty { return now - started >= 50 ? .rotate : .listen }
        let stable = now - changed
        if now - started >= 54 || (stable >= 1.1 && (now - lastVoice >= 0.8 || stable >= 2.5)) {
            ended = now
            return .endAudio
        }
        return .listen
    }
}

private func hasVoice(_ buffer: AVAudioPCMBuffer) -> Bool {
    guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return false }
    var rms: Float = 0
    vDSP_rmsqv(channel, 1, &rms, vDSP_Length(buffer.frameLength))
    return rms > 0.012
}

// AVAudioEngine invokes the tap on its audio thread, outside MainActor. Capture
// this request only so an in-flight tap cannot feed a later listening session.
private func inputTap(_ request: SFSpeechAudioBufferRecognitionRequest,
                      activity: @escaping @Sendable (Bool) -> Void) -> AVAudioNodeTapBlock {
    { buffer, _ in
        request.append(buffer)
        activity(hasVoice(buffer))
    }
}

@MainActor final class ChatSpeechInput {
    private struct Session {
        let mac: Bool
        let locale: String
        let partial, final, error: (String) -> Void
    }
    private let authorize: (Bool) async -> String?
    private var session: Session?
    private var watcher: Task<Void, Never>?
    private var recognizer: SFSpeechRecognizer?
    private var recognition: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var engine: AVAudioEngine?
    private var pcm = ChatSpeechPCM()
    private var endpoint = ChatSpeechEndpoint(now: 0)
    private var generation = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(authorize: @escaping (Bool) async -> String? = ChatSpeechInput.permissions) {
        self.authorize = authorize
    }

    private nonisolated static func permissions(mac: Bool) async -> String? {
        guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil,
              !mac || Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
        else { return "请通过打包的 G1 Controller 应用开启语音识别。" }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else { return "请在系统设置的「隐私与安全性 → 语音识别」中允许 G1 Controller。" }
        if mac && !Task.isCancelled {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                return "请在系统设置的「隐私与安全性 → 麦克风」中允许 G1 Controller。"
            }
        }
        return nil
    }

    func start(macMicrophone: Bool, locale: String, onPartial: @escaping (String) -> Void,
               onFinal: @escaping (String) -> Void, onError: @escaping (String) -> Void,
               onReady: (() -> Void)? = nil) {
        stop()
        session = Session(mac: macMicrophone, locale: locale, partial: onPartial, final: onFinal, error: onError)
        watcher = Task { [weak self, authorize] in
            guard !Task.isCancelled else { return }
            let error = await authorize(macMicrophone)
            guard !Task.isCancelled else { return }
            if let error { self?.fail(error); return }
            guard self?.begin() == true else { return }
            onReady?()
            while !Task.isCancelled, self != nil {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.tick()
            }
        }
    }

    func appendPCM(_ data: Data) {
        guard session?.mac == false, let request else { return }
        do {
            guard let buffer = try pcm.decode(data) else { return }
            endpoint.input(voice: hasVoice(buffer), now: now)
            request.append(buffer)
        } catch { fail("无法读取 G1 麦克风的音频数据。") }
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        session = nil
        pcm = ChatSpeechPCM()
        endpoint = ChatSpeechEndpoint(now: 0)
        closeRecognition()
        recognizer = nil
    }

    @discardableResult private func begin() -> Bool {
        guard let session else { return false }
        closeRecognition()
        if recognizer == nil { recognizer = SFSpeechRecognizer(locale: Locale(identifier: session.locale)) }
        guard let recognizer, recognizer.isAvailable else {
            fail("当前语言的语音识别不可用，请检查系统听写设置和网络。")
            return false
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = ["G1", "DeepSeek", "宇树"]
        self.request = request
        let id = generation
        endpoint = ChatSpeechEndpoint(now: now)
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                if let text { self.endpoint.update(text, now: self.now) }
                let issue = error as NSError?
                if final || (issue?.domain == "kAFAssistantErrorDomain" && issue?.code == 1110) {
                    self.finish()
                } else if let error {
                    self.fail("语音识别失败：\(error.localizedDescription)")
                } else if self.request != nil {
                    self.session?.partial(self.endpoint.text)
                }
            }
        }
        guard session.mac else { return true }
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            fail("没有可用的 Mac 麦克风，请检查系统声音输入。")
            return false
        }
        self.engine = engine
        let tap = inputTap(request) { [weak self] voice in
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                self.endpoint.input(voice: voice, now: self.now)
            }
        }
        node.installTap(onBus: 0, bufferSize: 4096, format: nil, block: tap)
        do { try engine.start() }
        catch { fail("无法启动 Mac 麦克风：\(error.localizedDescription)"); return false }
        return true
    }

    private func tick() {
        switch endpoint.poll(now: now) {
        case .listen: break
        case .endAudio: endAudio()
        case .finish: finish()
        case .rotate: begin()
        case .lostInput: fail(session?.mac == true ? "Mac 麦克风已中断，请检查声音输入。" : "未收到 G1 音频，请检查连接。")
        }
    }

    private func endAudio() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        request?.endAudio()
        request = nil
    }

    private func closeRecognition() {
        generation &+= 1
        endAudio()
        recognition?.cancel()
        recognition = nil
    }

    private func finish() {
        let text = endpoint.text
        guard !text.isEmpty else { begin(); return }
        let final = session?.final
        stop()
        final?(text)
    }

    private func fail(_ message: String) {
        let error = session?.error
        stop()
        error?(message)
    }
}
