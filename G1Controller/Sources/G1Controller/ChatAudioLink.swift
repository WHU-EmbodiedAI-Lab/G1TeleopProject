import Foundation
import Combine

/// One SSH process per visible panel, with its own pipe and writer. No port
/// forwarding and no traffic on the robot control connection.
@MainActor final class ChatAudioLink: ObservableObject {
    enum Failure: LocalizedError {
        case offline, unconfirmed, rejected(UInt16, Int?)
        var errorDescription: String? {
            switch self {
            case .offline: "G1 音频连接中断，请检查 SSH 和 PC2 上的 Python 环境。"
            case .unconfirmed: "未能确认 G1 已播完。请等扬声器安静后再开启识别。"
            case let .rejected(id, code):
                "G1 未接受原生声音 ID \(id)" + (code.map { "（返回码 \($0)）" } ?? "") + "，请检查机载音频服务和声音编号。"
            }
        }
    }

    @Published private(set) var ready = false
    @Published private(set) var connecting = false
    @Published private(set) var volume: Int?
    @Published private(set) var changingVolume = false
    @Published private(set) var issue: String?
    @Published private(set) var canConfirmEnd = false
    var onDisconnect: (() -> Void)?
    var onMicError: (() -> Void)?

    private(set) var connectionID: UUID?
    private var process: Process?
    private var writer: FileHandle?
    private let queue = DispatchQueue(label: "G1Chat.audio.writer", qos: .userInitiated)
    private var timer: Task<Void, Never>?
    private var mic: (tag: UInt64, receive: (Data) -> Void)?
    private var sequence: UInt64 = 0
    private struct Playback {
        let id: UInt64
        let speaker: UInt16
        let receipt: CheckedContinuation<Void, Error>
        var accepted = false
        var started = false
        var ended = false
    }
    private var playing: Playback?
    private var receiptTimeout: Task<Void, Never>?
    private let makeProcess: (String) -> Process

    init(makeProcess: ((String) -> Process)? = nil) {
        self.makeProcess = makeProcess ?? { RobotTunnel.makeProcess(host: $0, port: nil) }
    }

    func connect(_ host: String) {
        guard process == nil, RobotTunnel.validHost(host) else { return }
        issue = nil
        connecting = true
        let ssh = makeProcess(host)
        let input = Pipe(), output = Pipe()
        ssh.standardInput = input
        ssh.standardOutput = output
        ssh.standardError = FileHandle.nullDevice
        writer = input.fileHandleForWriting
        process = ssh
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            disconnect(failed: true)
            return
        }
        do { try ssh.run() } catch { disconnect(failed: true); return }
        armTimeout(seconds: 60)
        let stream = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = Darwin.read(stream.fileDescriptor, &bytes, bytes.count)
                if n == -1 && errno == EINTR { continue }
                guard n > 0 else { break }
                buffer.append(contentsOf: bytes.prefix(n))
                while let lf = buffer.firstIndex(of: 10) {
                    let row = String(decoding: buffer[..<lf], as: UTF8.self)
                    buffer.removeSubrange(...lf)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.process === ssh else { return }
                        self.receive(row)
                    }
                }
                if buffer.count > 90000 { break }
            }
            DispatchQueue.main.async { [weak self] in
                if self?.process === ssh { self?.disconnect(failed: true) }
            }
        }
    }

    func disconnect(failed: Bool = false) {
        timer?.cancel()
        finishReceipt(.failure(Failure.offline))
        mic = nil
        let handle = writer
        writer = nil
        queue.async { try? handle?.close() }
        if let process, process.isRunning { process.terminate() }
        process = nil
        connectionID = nil
        ready = false
        connecting = false
        volume = nil
        changingVolume = false
        issue = failed ? Failure.offline.errorDescription : nil
        if failed { onDisconnect?() }
    }

    private func send(_ command: String) {
        guard let writer, let process else { return }
        queue.async { [weak self] in
            do { try writer.write(contentsOf: Data((command + "\n").utf8)) }
            catch {
                DispatchQueue.main.async { [weak self] in
                    if self?.process === process { self?.disconnect(failed: true) }
                }
            }
        }
    }

    private func armTimeout(seconds: Int) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.disconnect(failed: true)
        }
    }

    func updateVolume(_ value: Int? = nil) {
        guard ready, !changingVolume, playing == nil else { return }
        if let value, !(0...100).contains(value) { return }
        changingVolume = true
        issue = nil
        send(value.map { "SET \($0)" } ?? "GET")
        armTimeout(seconds: 15)
    }

    func startMic(receive: @escaping (Data) -> Void) {
        guard ready, playing == nil else { onMicError?(); return }
        sequence &+= 1
        mic = (sequence, receive)
        send("MIC \(sequence)")
    }

    func stopMic() {
        if mic != nil { send("OFF") }
        mic = nil
    }

    private func receive(_ line: String) {
        if connecting, line == "READY" {
            timer?.cancel()
            connecting = false
            connectionID = UUID()
            ready = true
            updateVolume()
            return
        }
        guard ready else { return }
        let parts = line.split(separator: " ", maxSplits: 3)
        guard parts.count >= 2 else { return }
        switch parts[0] {
        case "VOLUME" where changingVolume:
            if let value = Int(parts[1]), (0...100).contains(value) {
                timer?.cancel()
                changingVolume = false
                volume = value
            }
        case "PCM":
            if parts.count == 3, let mic, UInt64(parts[1]) == mic.tag,
               let pcm = Data(base64Encoded: String(parts[2])), !pcm.isEmpty, pcm.count % 2 == 0 {
                mic.receive(pcm)
            }
        case "ACK", "START", "DONE":
            guard let current = playing, UInt64(parts[1]) == current.id else { return }
            // DDS events may precede the SDK response. An ACK alone does
            // not mean the speaker is quiet, even for a very short sentence.
            if parts[0] == "START" { playing?.started = true }
            if parts[0] == "DONE", current.started { playing?.ended = true }
            if parts[0] == "ACK", !current.accepted {
                playing?.accepted = true
                awaitEnd(id: current.id)
            }
            if playing?.accepted == true, playing?.ended == true { finishReceipt(.success(())) }
        case "ERR":
            switch parts[1] {
            case "GET", "SET":
                timer?.cancel()
                volume = nil
                changingVolume = false
                issue = "无法确认音量，请检查 PC2 的 Unitree 音频 SDK。"
            case "TTS":
                guard let playing, parts.count >= 3, UInt64(parts[2]) == playing.id else { return }
                let code = parts.count == 4 ? Int(parts[3]) : nil
                finishReceipt(.failure(Failure.rejected(playing.speaker, code)))
            case "MIC" where mic != nil: stopMic(); onMicError?()
            default: break
            }
        default: break
        }
    }

    private func awaitEnd(id: UInt64) {
        receiptTimeout?.cancel()
        receiptTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
                guard self?.playing?.id == id else { return }
                // Most firmware sends a start/stop pair. When events are
                // missing, allow explicit confirmation instead of guessing.
                if self?.playing?.started == true { try await Task.sleep(for: .seconds(7)) }
                guard self?.playing?.id == id else { return }
                self?.canConfirmEnd = true
                try await Task.sleep(for: .seconds(180))
                guard self?.playing?.id == id else { return }
                self?.finishReceipt(.failure(Failure.unconfirmed))
            } catch {}
        }
    }

    func confirmEnd() {
        guard canConfirmEnd, playing?.accepted == true else { return }
        finishReceipt(.success(()))
    }

    private func finishReceipt(_ result: Result<Void, Error>) {
        receiptTimeout?.cancel()
        guard let current = playing else { return }
        playing = nil
        canConfirmEnd = false
        if !current.ended { send("CANCEL \(current.id)") }
        current.receipt.resume(with: result)
    }

    func stopPlayback() {
        finishReceipt(.failure(CancellationError()))
    }

    func speak(_ text: String, speakerID: UInt16) async throws {
        guard let connectionID else { throw Failure.offline }
        for part in try ChatVoice.segments(text) {
            try Task.checkCancellation()
            guard self.connectionID == connectionID, playing == nil else { throw Failure.offline }
            stopMic()
            sequence &+= 1
            let id = sequence
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, Error>) in
                    playing = Playback(id: id, speaker: speakerID, receipt: wait)
                    send("TTS \(id) \(speakerID) " + Data(part.utf8).base64EncodedString())
                    receiptTimeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                        if self?.playing?.id == id { self?.disconnect(failed: true) }
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if self?.playing?.id == id { self?.stopPlayback() }
                }
            }
            try Task.checkCancellation()
        }
    }

    deinit {
        timer?.cancel()
        receiptTimeout?.cancel()
        if let process, process.isRunning { process.terminate() }
    }
}
