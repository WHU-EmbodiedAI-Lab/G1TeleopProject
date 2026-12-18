import ARKit
import Foundation
import Observation
import QuartzCore

private struct PendingCapture: Codable {
    let id: UUID
    let host: String
    let port: Int
}

@MainActor @Observable
final class CaptureModel {
    enum Phase { case idle, starting, recording, transferring, retry }
    private(set) var phase: Phase = .idle
    private(set) var message = ""
    private(set) var sensorText = ""
    private(set) var cameraText = MainCameraCapture.availability ?? "可在沉浸空间申请头显主相机访问"
    var port = ProcessInfo.processInfo.environment["G1_CAPTURE_PORT"].flatMap(Int.init)
        ?? UserDefaults.standard.object(forKey: "capturePort") as? Int ?? 8091 {
        didSet { if (1...65535).contains(port) { UserDefaults.standard.set(port, forKey: "capturePort") } }
    }
    var root = UserDefaults.standard.string(forKey: "captureRoot") ?? "" {
        didSet { UserDefaults.standard.set(root, forKey: "captureRoot") }
    }
    var name = UserDefaults.standard.string(forKey: "captureName") ?? "演示" {
        didSet { UserDefaults.standard.set(name, forKey: "captureName") }
    }
    var token = CaptureSecret.read() {
        didSet { if !CaptureSecret.save(token) { message = "配对令牌未能存入本机钥匙串" } }
    }
    private let storage = URL.applicationSupportDirectory.appendingPathComponent("G1Capture", isDirectory: true)
    @ObservationIgnored private var pending: PendingCapture?
    @ObservationIgnored private var frames: CaptureFrames?
    @ObservationIgnored private var metadata: CaptureMetadata?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var cameraTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var retries = 0
    private var journalURL: URL { storage.appendingPathComponent("pending.json") }

    init() {
        let pairingFile = URL.documentsDirectory.appendingPathComponent("G1Pairing.token")
        do {
            if let imported = try CaptureSecret.importProvisionedFile(at: pairingFile, store: {
                CaptureSecret.save($0) && CaptureSecret.read() == $0
            }) {
                token = imported
                message = "已从配对开发机导入令牌"
            }
        } catch {
            token = CaptureSecret.read()
            message = "配对文件导入未完成，文件已保留。可在此手动输入令牌。"
        }
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return }
        do { pending = try JSONDecoder().decode(PendingCapture.self, from: Data(contentsOf: journalURL)) }
        catch { message = "本机待传会话记录无法读取，保留原始文件。"; phase = .retry; return }
        phase = .retry
        message = "上次录制尚未归档，待恢复"
    }

    func accept(_ anchor: HandAnchor) { frames?.hand(anchor) }

    func start(host: String) async {
        guard phase == .idle else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 80, !label.hasPrefix("."), !label.contains("/"),
              !label.contains("\\"), !token.isEmpty, (1...65535).contains(port) else {
            message = "请填写有效的录制名称、服务端口和配对令牌"; return
        }
        let item = PendingCapture(id: UUID(), host: host, port: port)
        let api = CaptureAPI(host: host, port: port, token: token)
        let directory = folder(item)
        phase = .starting; stopRequested = false
        message = "正在校对时钟并启动机器人采集"
        var journalWritten = false, sessionRequested = false
        do {
            let clock = try await api.clockObservation()
            guard !stopRequested else { phase = .idle; message = "已取消启动"; return }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var flags = URLResourceValues(); flags.isExcludedFromBackup = true
            var storageURL = storage; try storageURL.setResourceValues(flags)
            let sink = try CaptureFrames(in: directory)
            try JSONEncoder().encode(item).write(to: journalURL, options: .atomic)
            journalWritten = true; pending = item
            let info = CaptureMetadata()
            let start: [String: Any] = ["clock_start": clock, "avp_start": info.snapshot()]
            try save(start, at: directory.appendingPathComponent("start.json"))
            sessionRequested = true
            let remote = try await api.request("POST", "sessions", json: [
                "id": item.id.uuidString.lowercased(), "name": label, "root": root, "metadata": start
            ])
            guard remote["state"] as? String == "recording" else {
                throw CaptureFailure("机器人未进入录制状态")
            }
            sink.markStarted()
            metadata = info; frames = sink; info.begin()
            message = remote["path"] as? String ?? label
            cameraText = MainCameraCapture.availability ?? "正在申请头显主相机权限"
            cameraTask = Task.detached(priority: .utility) { [weak self] in
                await MainCameraCapture.record(to: sink) { [weak self] status in await self?.setCamera(status) }
            }
            retries = 0; phase = .recording
            updateSensorText(remote)
            watchRobot(item, api: api, sink: sink)
            if stopRequested { await stop() }
        } catch {
            let status = (error as? CaptureFailure)?.status
            if journalWritten && sessionRequested && (status == nil || (status ?? 0) >= 500) {
                phase = .retry
                message = "启动响应不确定，正在核对会话。\(error.localizedDescription)"
                scheduleRecovery()
            } else {
                do {
                    try cleanLocal(item, removeJournal: journalWritten)
                    phase = .idle; message = error.localizedDescription
                } catch { phase = .retry; message = error.localizedDescription }
            }
        }
    }

    private func setCamera(_ text: String) { cameraText = text }

    private func updateSensorText(_ response: [String: Any]) {
        let sensors = response["sensors"] as? [String: Any]
        let streams = sensors?["streams"] as? [String: [String: Any]] ?? [:]
        sensorText = streams.keys.sorted().map { name in
            let state = streams[name]?["state"] as? String ?? "unknown"
            let count = (streams[name]?["samples"] as? NSNumber)?.stringValue ?? "0"
            return name + " " + state + " (" + count + ")"
        }.joined(separator: " · ")
    }

    private func watchRobot(_ item: PendingCapture, api: CaptureAPI, sink: CaptureFrames) {
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.phase == .recording else { return }
                let stats = sink.statistics()
                let free = try? self.folder(item).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
                if stats.handError != nil || (free ?? Int.max) < 64 * 1024 * 1024 {
                    self.message = "头显存储不足或写入失败，正在收尾"
                    Task { await self.stop() }
                    return
                }
                do {
                    let remote = try await api.request("POST", self.endpoint(item) + "/heartbeat", json: [:])
                    guard !Task.isCancelled, self.phase == .recording else { return }
                    self.updateSensorText(remote)
                    if remote["state"] as? String != "recording" {
                        Task { await self.stop() }
                        return
                    }
                } catch {
                    if !Task.isCancelled {
                        let denied = (error as? CaptureFailure)?.status == 401
                        self.sensorText = denied ? "令牌被拒绝，PC2 状态待确认；请重新配对" :
                            "与 PC2 失去联系，机器人采集状态待确认；请恢复连接"
                    }
                }
            }
        }
    }

    func stopWhenLeavingSpace() {
        if phase == .starting { stopRequested = true }
        if phase == .recording { Task { await stop() } }
    }

    func stop() async {
        guard phase == .recording, let item = pending, let sink = frames else { return }
        phase = .transferring
        frames = nil
        let stopMono = CACurrentMediaTime()
        monitorTask?.cancel(); monitorTask = nil
        let api = CaptureAPI(host: item.host, port: item.port, token: token)
        // Stop PC2 now, while the camera and disk writers drain on the headset.
        async let stopReply = api.request("POST", endpoint(item) + "/stop", json: [:])
        cameraTask?.cancel()
        await cameraTask?.value
        cameraTask = nil
        await sink.close()
        let stats = sink.statistics()
        let gaps = sink.gaps(through: stopMono)
        let cameraOK = stats.camera > 0 && cameraText == "头显左主相机采集中" && stats.cameraError == nil
        let handsOK = stats.left > 0 && stats.right > 0 && stats.handError == nil && stats.dropped == 0
        let info: [String: Any] = [
            "avp_stop": metadata?.snapshot() ?? [:], "capture_complete": cameraOK && handsOK && gaps.isEmpty,
            "gaps_over_one_second": gaps,
            "hands": ["left_tracked_samples": stats.left, "right_tracked_samples": stats.right,
                      "queue_drops": stats.dropped, "error": stats.handError as Any? ?? NSNull()] as [String: Any],
            "main_camera": ["source": "ARKit.main.left", "encoding": "mjpeg", "max_hz": 15, "frames": stats.camera,
                            "status": stats.cameraError ?? cameraText] as [String: Any]
        ]
        metadata?.end(); metadata = nil
        do {
            try save(info, at: folder(item).appendingPathComponent("summary.json"))
            _ = try await stopReply
            try await sendFiles(item, api: api)
        } catch { pendingError(error) }
    }

    func recover() async {
        guard phase == .retry, let item = pending, !token.isEmpty else { return }
        retryTask?.cancel(); retryTask = nil
        phase = .transferring
        message = "正在核对机器人上的会话与已传字节"
        let api = CaptureAPI(host: item.host, port: item.port, token: token)
        do {
            let session: [String: Any]
            do { session = try await api.request("GET", endpoint(item)) }
            catch let failure as CaptureFailure where failure.status == 404 {
                // A missing remote session may mean the destination disk was replaced.
                // Only discard a pre-start attempt when no headset samples exist.
                let dir = folder(item)
                let hasData = CaptureFrames.names.contains { name in
                    let file = dir.appendingPathComponent(name)
                    return FileManager.default.fileExists(atPath: file.path) &&
                        ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
                }
                guard !hasData, !FileManager.default.fileExists(atPath: dir.appendingPathComponent("summary.json").path) else {
                    throw CaptureFailure("机器人找不到该会话，头显保留已录文件；请恢复原机器人的录制目录")
                }
                try cleanLocal(item); phase = .idle; message = "录制未在机器人上创建，可以重新开始"; return
            }
            if session["state"] as? String == "finished" { try await confirm(session, item); return }
            _ = try await api.request("POST", endpoint(item) + "/stop", json: [:])
            try await sendFiles(item, api: api)
        } catch { pendingError(error) }
    }

    private func pendingError(_ error: Error) {
        phase = .retry; message = "待归档，头显保留原始文件。\(error.localizedDescription)"
        if (error as? CaptureFailure)?.status != 401 { scheduleRecovery() }
    }

    private func scheduleRecovery() {
        guard retries < 3, retryTask == nil else { return }
        retries += 1
        let delay = retries * 4
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            await self.recover()
        }
    }

    private func sendFiles(_ item: PendingCapture, api: CaptureAPI) async throws {
        let remote = try await api.request("GET", endpoint(item))
        if remote["state"] as? String == "finished" { try await confirm(remote, item); return }
        let sizes = remote["uploads"] as? [String: NSNumber] ?? [:]
        let dir = folder(item)
        let summary = dir.appendingPathComponent("summary.json")
        var details: [String: Any]
        if FileManager.default.fileExists(atPath: summary.path) {
            guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: summary)) as? [String: Any] else {
                throw CaptureFailure("无法读取头显采集摘要")
            }
            details = saved
        } else {
            details = ["capture_complete": false, "avp_interrupted": true,
                       "reason": "App interrupted before clean stop; recovered available bytes"]
        }
        if let endClock = try? await api.clockObservation() { details["clock_end_observation"] = endClock }
        var hashes: [String: Any] = [:]
        for name in CaptureFrames.names {
            let file = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { details["capture_complete"] = false; continue }
            message = "正在上传并校验 " + name
            hashes[name] = try await api.transfer(file, session: item.id.uuidString.lowercased(), existing: sizes[name]?.int64Value)
        }
        let result = try await api.request("POST", endpoint(item) + "/finish", json: ["files": hashes, "metadata": details])
        try await confirm(result, item, verifiedFiles: hashes)
    }

    private func confirm(_ remote: [String: Any], _ item: PendingCapture,
                         verifiedFiles: [String: Any]? = nil) async throws {
        guard remote["state"] as? String == "finished" else { throw CaptureFailure("机器人尚未确认归档") }
        guard let stored = remote["files"] as? [String: Any] else { throw CaptureFailure("缺少机器人归档的文件清单") }
        var expected = verifiedFiles ?? [:]
        if verifiedFiles == nil {
            for name in CaptureFrames.names {
                let url = folder(item).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    expected[name] = try await CaptureAPI.inventory(of: url)
                }
            }
        }
        guard NSDictionary(dictionary: stored).isEqual(to: expected) else {
            throw CaptureFailure("已归档的大小或散列与头显文件不符，保留本机原件")
        }
        let path = remote["path"] as? String ?? ""
        let issues = (remote["issues"] as? [String] ?? []).joined(separator: "，")
        message = remote["completeness"] as? String == "complete" ? "完整归档 " + path :
            "部分归档 " + path + (issues.isEmpty ? "" : "。"+issues)
        try cleanLocal(item); phase = .idle; retries = 0
    }

    private func cleanLocal(_ item: PendingCapture, removeJournal: Bool = true) throws {
        let dir = folder(item)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
        if removeJournal, FileManager.default.fileExists(atPath: journalURL.path) {
            try FileManager.default.removeItem(at: journalURL)
        }
        pending = nil
    }

    private func folder(_ item: PendingCapture) -> URL { storage.appendingPathComponent(item.id.uuidString) }
    private func endpoint(_ item: PendingCapture) -> String { "sessions/" + item.id.uuidString.lowercased() }
    private func save(_ info: [String: Any], at url: URL) throws {
        try JSONSerialization.data(withJSONObject: info).write(to: url, options: .atomic)
    }
}
