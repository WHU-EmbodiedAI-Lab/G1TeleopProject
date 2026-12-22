import SwiftUI

@MainActor final class RecordingLibrary: ObservableObject {
    @Published private(set) var tapes = [Tape]()
    @Published private(set) var groups = [String]()
    @Published var selection: UUID?
    @Published var notice: String?
    @Published private(set) var importing = false
    @Published private(set) var recording = false
    @Published private(set) var saving = false
    @Published private(set) var trashing: UUID?
    private let root:URL
    private let recycle: @Sendable (URL) throws -> Void
    private var capture:CaptureSession?
    private var incomingRobotTapes: [UUID: Task<Tape, Error>] = [:]
    var recordingSensorsOnly:Bool { capture?.includeVideo == false }
    var elapsed:Double { capture?.elapsed ?? 0 }
    init(root: URL = TapeStore.root, recycle: @escaping @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        self.root=root
        self.recycle = recycle
        do {
            tapes=try TapeStore.list(root)
            groups=(try? TapeStore.read([String].self,root.appending(path:"groups.json"))) ?? []
            for tape in tapes { register(tape.group) }
            selection=tapes.first?.id
        } catch { notice="无法打开资料库，请检查目录权限。" }
    }
    private func folder(_ id:UUID)->URL { root.appending(path:id.uuidString) }
    private func register(_ name:String) {
        if !groups.contains(name), name != "未分组" { groups.append(name) }
    }
    private func persistGroups() {
        do { try TapeStore.save(groups,root.appending(path:"groups.json")) }
        catch { notice="分组保存失败，请检查磁盘空间。" }
    }
    private func validGroup(_ name:String)->Bool {
        guard !name.isEmpty, name.count<=48, name != "未分组", !groups.contains(name) else {
            notice="请使用 1 至 48 个字符的分组名，避免重名。"
            return false
        }
        return true
    }
    func addGroup(_ name: String) {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard validGroup(name) else { return }
        groups.append(name)
        persistGroups()
    }
    func renameGroup(_ old: String, to name: String) {
        guard trashing == nil else { return }
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let index=groups.firstIndex(of:old), old != name, validGroup(name) else { return }
        let rows=tapes.indices.filter { tapes[$0].group==old }
        do {
            for i in rows {
                var tape=tapes[i]
                tape.group=name
                try TapeStore.save(tape,folder(tape.id).appending(path:"tape.json"))
                tapes[i]=tape
            }
            groups[index]=name
            persistGroups()
        } catch {
            register(name)
            notice="部分录制无法更名，已保留两个分组。"
        }
    }
    func update(_ id: UUID, name: String, group: String, notes: String) {
        guard trashing != id else { return }
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let index=tapes.firstIndex(where:{$0.id==id}), !name.isEmpty, name.count<=80,
              notes.count<=4096, !group.isEmpty, group.count<=48 else { notice="请检查名称、分组或备注长度。"; return }
        var tape=tapes[index]
        tape.name=name
        tape.group=group
        tape.notes=notes
        do {
            try TapeStore.save(tape,folder(id).appending(path:"tape.json"))
            tapes[index]=tape
            register(group)
            persistGroups()
        } catch { notice="无法保存该条录制的信息。" }
    }
    func reveal(_ id: UUID) { NSWorkspace.shared.activateFileViewerSelecting([folder(id)]) }

    // Only published tapes are eligible. Never use a source path from an import
    // or a PC2 manifest, and never fall back to permanent deletion.
    func moveToTrash(_ tape: Tape, nextSelection: UUID?) async {
        guard trashing == nil, !importing, tapes.contains(tape) else { return }
        trashing = tape.id
        defer { trashing = nil }
        let directory = folder(tape.id)
        do {
            try await Task.detached(priority: .userInitiated) { [root, recycle] in
                try TapeStore.checkFolder(root)
                try TapeStore.checkFolder(directory)
                let stored = try TapeStore.read(Tape.self, directory.appending(path: "tape.json"))
                guard stored == tape else { throw TapeError.invalid }
                try recycle(directory)
            }.value
            tapes.removeAll { $0.id == tape.id }
            if selection == tape.id {
                selection = tapes.first { $0.id == nextSelection }?.id
            }
            notice = "「\(tape.name)」已移到本机废纸篓。"
        } catch {
            notice = "无法将「\(tape.name)」移到废纸篓，请检查录制目录和访问权限。"
        }
    }

    func playback(_ id: UUID) async throws -> TapePlayback {
        guard let tape=tapes.first(where:{$0.id==id}) else { throw TapeError.invalid }
        let path=folder(id)
        return try await Task.detached(priority:.userInitiated) { try TapeStore.playback(path,recover:tape.interrupted) }.value
    }

    var robotRecordingIDs: Set<UUID> {
        Set(tapes.compactMap { $0.id == $0.robot?.id ? $0.id : nil })
    }

    func hasRobotRecording(_ id: UUID) -> Bool {
        tapes.contains { $0.id == id && $0.robot?.id == id }
    }

    @discardableResult
    func ingestRobot(_ directory: URL) async throws -> Tape {
        let episode = try await Task.detached(priority: .utility) { try RobotEpisode.read(directory) }.value
        if let item = tapes.first(where: { $0.id == episode.id }) {
            guard item.robot == episode else { throw TapeError.duplicate }
            return item
        }
        if let pending = incomingRobotTapes[episode.id] { return try await pending.value }
        let destination = root
        let task = Task.detached(priority: .utility) {
            try episode.ingest(directory, root: destination)
        }
        incomingRobotTapes[episode.id] = task
        defer { incomingRobotTapes[episode.id] = nil }
        let item = try await task.value
        insert(item)
        return item
    }
    func chooseImport() {
        guard !importing else { return }
        let panel=NSOpenPanel()
        panel.canChooseFiles=false
        panel.canChooseDirectories=true
        panel.allowsMultipleSelection=true
        panel.resolvesAliases=false
        panel.message="选择录制文件夹，可多选 G1 Controller、USB 示教或机载录制目录。原文件会保留。"
        panel.prompt="导入"
        panel.begin { result in
            guard result == .OK else { return }
            let urls=panel.urls
            Task { @MainActor in await self.ingest(urls) }
        }
    }
    func ingest(_ urls:[URL]) async {
        guard !importing else { return }
        importing=true
        defer { importing=false }
        var errors=[String](), added=0, duplicates=0
        let directory=root
        for url in urls {
            let known=tapes
            do {
                let item=try await Task.detached(priority:.utility) {
                    try TapeImport.ingest(url,root:directory,existing:known)
                }.value
                insert(item)
                added+=1
            } catch TapeError.duplicate { duplicates+=1 }
            catch { errors.append(url.lastPathComponent+" · "+error.localizedDescription) }
        }
        var message="已导入 \(added) 条录制"
        if duplicates>0 { message+="，已跳过 \(duplicates) 条重复录制" }
        if let error=errors.first { message+="，\(errors.count) 条失败。"+error }
        notice=message
    }
    private func insert(_ tape:Tape) {
        tapes.append(tape)
        tapes.sort { $0.created>$1.created }
        register(tape.group)
        persistGroups()
        selection=tape.id
    }
    func start(_ app:Console,_ cameras:CameraHub,includeVideo:Bool = true) {
        guard !app.restartInProgress else { notice="遥操服务重启状态待确认，暂不能录制。"; return }
        guard !recording, !saving, app.snapshot?.ready==true, app.snapshot?.joints?.count==29 else {
            notice="请先连接 G1，等待完整关节反馈。"; return
        }
        if includeVideo {
            if app.simulated && !cameras.running { cameras.startDemo() }
            guard cameras.running, cameras.simulated==app.simulated, app.simulated || cameras.frontLive else {
                notice="请在「广角相机」连接前向广角相机。"; return
            }
            if !app.simulated && cameras.host.lowercased() != app.host.lowercased() {
                notice="相机与控制桥的 PC2 地址不同，请核对设备后再录制。"; return
            }
        }
        notice=nil
        capture=CaptureSession(root:root,app:app,cameras:cameras,includeVideo:includeVideo) { [weak self] message in
            Task { @MainActor in await self?.finish(message) }
        }
        recording=true
    }
    func finish(_ reason:String? = nil) async {
        guard let session=capture, !saving else { return }
        saving=true
        defer { capture=nil; recording=false; saving=false }
        do {
            let tape=try await session.finish(interrupted:reason != nil)
            insert(tape)
            var detail=reason ?? (tape.interrupted ? "相机存在中断，已保存可用记录。" : "已保存到录制资料库。")
            if !session.includeVideo { detail+="已选择仅录传感器。" }
            else if (tape.cameraCounts[LibraryCamera.front.rawValue] ?? 0) == 0 { detail+="未录到前向画面。" }
            if tape.handCount==0 { detail+="无灵巧手电机数据。" }
            if (tape.touchReferenceCount ?? 0) > 0 {
                detail += "持续触发期间的参考值已单独保存。"
            } else if tape.touchCount==0 {
                detail += (tape.touchStatusCount ?? 0) > 0 ? "已保存触觉状态，未收到有效指尖读数。" : "无指尖触觉数据。"
            }
            notice=detail
        } catch { notice="未能完成保存。"+error.localizedDescription }
    }
}
