import Foundation
import Darwin

/// Local VLA (GR00T Stage C) service on this Mac. The console spawns exactly
/// one instance, relays its output, and stops it before any switch or exit.
@MainActor final class MacVla {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".local/share/g1-stage-c-mac")
    static let bin = root.appending(path: "bin/g1_stage_c")
    static let stats = root.appending(path: "n17_stats.json")
    static let tokenFile = root.appending(path: "api.token")

    private var process: Process?
    private var input: FileHandle?
    private var ready: VlaReady?
    private struct Instruction: Decodable {
        let text: String
        let ids: [Int]
    }
    var onLog: ((String) -> Void)?
    var onExit: (() -> Void)?
    private(set) var side: String?
    private(set) var running = false

    func start(side: String, modelPath: String, instruction: String, port: UInt16,
               epoch: Int, runtime: Int, calibration: FrontCalibration,
               completion: @escaping (String?) -> Void) {
        guard (1..<(1 << 53)).contains(epoch), (1..<(1 << 53)).contains(runtime),
              ["left", "right"].contains(side) else {
            completion("机载控制代次或任务无效。")
            return
        }
        guard process == nil else {
            completion("请等待上一次本机 VLA 完全退出。")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: Self.bin.path),
              FileManager.default.isReadableFile(atPath: Self.tokenFile.path) else {
            completion("本机 VLA 未安装或缺少 API 凭据，请先核对机载部署。")
            return
        }
        guard modelPath.hasPrefix("/") || modelPath.hasPrefix("~/"),
              modelPath.utf8.count <= 2048,
              !modelPath.utf8.contains(where: { $0 < 32 || $0 == 127 }) else {
            completion("请填写本机模型目录的绝对路径，或使用 ~/ 开头的路径。")
            return
        }
        let expectedPrompt: String?
        if instruction.isEmpty {
            expectedPrompt = nil
        } else {
            guard instruction.utf8.count <= 3200, let data = Data(base64Encoded: instruction),
                  let payload = try? JSONDecoder().decode(Instruction.self, from: data),
                  !payload.text.isEmpty, !payload.ids.isEmpty else {
                completion("模型指令编码无效，请检查任务配置。")
                return
            }
            expectedPrompt = payload.text
        }
        // The native child validates the model files. A stalled network volume
        // must never block the main actor or the emergency stop button.
        let model = modelPath.hasPrefix("~/")
            ? FileManager.default.homeDirectoryForCurrentUser.path + String(modelPath.dropFirst())
            : modelPath
        let process = Process()
        process.executableURL = Self.bin
        // The native client prefers n17_stats.json in the selected model directory.
        process.arguments = ["--model", model, "--stats", Self.stats.path,
                             "--port", String(port), "--token-file", Self.tokenFile.path,
                             "--samples", "1000000", "--prepare", "--expected-side", side,
                             "--expected-epoch", String(epoch), "--expected-runtime", String(runtime)]
                            + calibration.arguments
                            + (instruction.isEmpty ? [] : ["--instruction-b64", instruction])
        // A Process must never share one Pipe between the two output streams.
        let commands = Pipe(), out = Pipe(), err = Pipe()
        guard fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            completion("本机 VLA 指令通道创建失败。")
            return
        }
        process.standardInput = commands
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            completion("本机 VLA 启动失败。")
            return
        }
        self.process = process
        self.input = commands.fileHandleForWriting
        self.side = side
        running = true
        // Drain both streams through EOF, including a final rejection printed
        // just before the child exits. Do not wait for the child on the UI thread.
        let drains = DispatchGroup()
        for pipe in [out, err] {
            let handle = pipe.fileHandleForReading
            let stdout = pipe === out
            DispatchQueue.global(qos: .utility).async(group: drains) { [weak self] in
                var buffer = Data()
                while true {
                    let data = handle.availableData
                    buffer.append(data)
                    while let end = buffer.firstIndex(of: 10) ?? (data.isEmpty && !buffer.isEmpty ? buffer.endIndex : nil) {
                        let line = String(decoding: buffer[..<end], as: UTF8.self)
                        buffer.removeFirst(end - buffer.startIndex + (end == buffer.endIndex ? 0 : 1))
                        if !line.isEmpty {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.process === process else { return }
                                if stdout, self.input != nil, self.ready == nil,
                                   let row = VlaReady.parse(line, side: side, epoch: epoch, runtime: runtime) {
                                    if let expectedPrompt {
                                        if row.instructionActive == true,
                                           row.prompt?.utf8.elementsEqual(expectedPrompt.utf8) == true {
                                            self.ready = row
                                        }
                                    } else {
                                        self.ready = row
                                    }
                                }
                                self.onLog?(stdout ? line : "stderr: " + line)
                            }
                        }
                    }
                    if data.isEmpty { break }
                }
            }
        }
        DispatchQueue.global(qos: .utility).async(group: drains) { process.waitUntilExit() }
        drains.notify(queue: .main) { [weak self] in
            guard let self, self.process === process else { return }
            self.closeInput()
            self.process = nil
            self.running = false
            self.side = nil
            self.onExit?()
        }
        completion(nil)
    }

    /// Only the warmed process can consume this command, and only once.
    func send(side: String, epoch: Int, runtime: Int) -> Bool {
        guard let input, process?.isRunning == true, let ready,
              ready.side == side, ready.epoch == epoch, ready.runtimeId == runtime else { return false }
        defer { closeInput() }
        do {
            try input.write(contentsOf: Data("execute \(side) \(epoch) \(runtime)\n".utf8))
            return true
        } catch {
            return false
        }
    }

    private func closeInput() {
        try? input?.close()
        input = nil
        ready = nil
    }

    func stop() {
        closeInput()
        if let process, process.isRunning {
            process.terminate()
        }
        // Keep ownership until the exit acknowledgement. Stopping a session
        // must never signal another console's process by matching a path.
    }
}
