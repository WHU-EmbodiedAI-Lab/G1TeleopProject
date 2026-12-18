import Foundation

/// Local VLA (GR00T Stage C) service on this Mac. The console spawns exactly
/// one instance, relays its output, and stops it before any switch or exit.
@MainActor final class MacVla {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".local/share/g1-stage-c-mac")
    static let bin = root.appending(path: "bin/g1_stage_c")
    static let stats = root.appending(path: "n17_stats.json")
    static let tokenFile = root.appending(path: "api.token")
    static let modelRoot = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".local/share/g1-stage-c/mps-")

    private var process: Process?
    var onLog: ((String) -> Void)?
    var onExit: (() -> Void)?
    private(set) var side: String?
    private(set) var running = false

    func start(side: String, port: UInt16, epoch: Int, runtime: Int, calibration: FrontCalibration,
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
        let model = Self.modelRoot.path + side
        guard FileManager.default.fileExists(atPath: model + "/stage_c.pt") else {
            completion("本机缺少「" + (side == "left" ? "左手抓放" : "右手抓放") + "」模型。")
            return
        }
        let process = Process()
        process.executableURL = Self.bin
        process.arguments = ["--model", model, "--stats", Self.stats.path,
                             "--port", String(port), "--token-file", Self.tokenFile.path,
                             "--samples", "1000000", "--execute",
                             "--expected-epoch", String(epoch), "--expected-runtime", String(runtime)]
                            + calibration.arguments
        // A Process must never share one Pipe between the two output streams.
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            completion("本机 VLA 启动失败。")
            return
        }
        self.process = process
        self.side = side
        running = true
        // Drain both streams through EOF, including a final rejection printed
        // just before the child exits. Do not wait for the child on the UI thread.
        let drains = DispatchGroup()
        for pipe in [out, err] {
            let handle = pipe.fileHandleForReading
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
                                self.onLog?(line)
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
            self.process = nil
            self.running = false
            self.side = nil
            self.onExit?()
        }
        completion(nil)
    }

    func stop() {
        if let process, process.isRunning {
            process.terminate()
        }
        // Keep ownership until the exit acknowledgement. Stopping a session
        // must never signal another console's process by matching a path.
    }
}
