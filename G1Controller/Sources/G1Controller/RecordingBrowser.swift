import SwiftUI

struct RecordingBrowser: View {
    @EnvironmentObject private var app: Console
    @EnvironmentObject private var archive: RecordingLibrary
    @ObservedObject var sync: RobotRecordingSync

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("录制位置", selection: $app.browsingRobotRecordings) {
                    Text("本机").tag(false)
                    Text("机器人").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                Spacer()
                if app.browsingRobotRecordings {
                    if sync.loading || sync.trashing { ProgressView().controlSize(.small) }
                    Text("PC2 · \(app.host)").foregroundStyle(.secondary).lineLimit(1)
                    Button("刷新", systemImage: "arrow.clockwise") {
                        sync.refresh(archive: archive)
                    }
                    .disabled(!sync.connected || sync.busy)
                    .help("仅更新机载录制清单，不下载录制文件")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if app.browsingRobotRecordings {
                if !sync.connected {
                    ContentUnavailableView {
                        Label("机载录制不可用", systemImage: "externaldrive")
                    } description: {
                        Text(app.online && !app.simulated
                             ? "当前服务未提供录制清单，请核对 PC2 版本。"
                             : "连接机器人后即可查看已保存的录制。")
                    } actions: {
                        Button("连接设置") { app.page = .links }
                    }
                } else {
                    RobotRecordingList(sync: sync)
                }
            } else {
                LibraryPanel()
            }
        }
    }
}

struct RobotRecordingSyncStatus: View {
    @ObservedObject var sync: RobotRecordingSync

    var body: some View {
        if let status = sync.status {
            HStack(spacing: 10) {
                if sync.activeID != nil {
                    ProgressView(value: sync.progress).frame(width: 95)
                        .accessibilityLabel("当前录制文件下载进度")
                } else {
                    Image(systemName: sync.failed ? "exclamationmark.triangle" : "info.circle")
                        .foregroundStyle(sync.failed ? Color.orange : Color.secondary)
                }
                Text(status).font(.callout).monospacedDigit().lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if sync.activeID != nil {
                    Button("暂停下载", systemImage: "pause.fill") { sync.pause() }
                        .help("保留下载进度，已开始的本机导入会完成")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }
}

private struct RobotRecordingList: View {
    @EnvironmentObject private var app: Console
    @EnvironmentObject private var archive: RecordingLibrary
    @ObservedObject var sync: RobotRecordingSync
    @State private var selectingForTrash = false
    @State private var trashIDs = Set<UUID>()
    @State private var confirmation: RobotRecordingSync.TrashRequest?
    @State private var pendingLiveRefresh: UUID?

    private var idleRuntime: Int? {
        guard app.live, !app.simulated, !app.awaitingStop, !app.updatingRecorder, !app.livePending, !app.restartInProgress,
              let snapshot = app.snapshot, let recorder = snapshot.recorder, !recorder.recording,
              !recorder.flushing, !recorder.emergencyFlushing, recorder.liveFlushing != true,
              recorder.converting != true,
              archive.trashing == nil else { return nil }
        return snapshot.validRuntime
    }

    private var canTrash: Bool {
        idleRuntime != nil && sync.connected && !sync.busy && sync.listError == nil
    }

    var body: some View {
        let local = archive.robotRecordingIDs
        let recording = app.snapshot?.recorder
        VStack(spacing: 0) {
            HStack {
                Text("机载录制").font(.title3.weight(.semibold))
                Text("\(sync.items.count) 条").foregroundStyle(.secondary)
                Spacer()
                if app.livePending || recording?.liveFlushing == true {
                    StatusDot("正在保存 30sLive", .orange)
                } else if recording?.flushing == true || recording?.emergencyFlushing == true {
                    StatusDot("正在保存，完成后请刷新", .orange)
                } else if recording?.recording == true {
                    StatusDot("正在录制，保存后可下载", .red)
                } else if recording?.converting == true {
                    StatusDot("正在转换数据，完成后可删除", .orange)
                } else if selectingForTrash {
                    StatusDot("仅删除机器人上的录制", .orange)
                } else {
                    Text("只显示 PC2 已保存的录制").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            if let error = sync.listError {
                Label("机载清单待刷新。\(error)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if sync.items.isEmpty {
                if sync.loading {
                    Text("正在读取机载录制清单…").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(sync.listError == nil ? "机器人上暂无录制" : "未能读取清单",
                                           systemImage: "externaldrive",
                                           description: Text("请在录制保存完成后点「刷新」。"))
                }
            } else {
                List(sync.items) { item in
                    row(item, downloaded: local.contains(item.id))
                        .padding(.vertical, 6)
                }
                .listStyle(.inset)
                .onChange(of: local) { _, ids in sync.selection.subtract(ids) }
            }
            Divider()
            RobotRecordingSyncStatus(sync: sync)
            HStack(spacing: 12) {
                if selectingForTrash {
                    Button("取消") { cancelTrashSelection() }
                    Spacer()
                    Text("待删除 \(trashIDs.count) 条").foregroundStyle(.secondary)
                    Button("删除所选…", systemImage: "trash", role: .destructive) {
                        requestTrash(trashIDs)
                    }
                    .disabled(trashIDs.isEmpty || !canTrash)
                } else {
                    Button("全选未下载") {
                        sync.selection = Set(sync.items.filter(\.hasData).map(\.id)).subtracting(local)
                    }
                    .disabled(sync.items.isEmpty || sync.busy || sync.listError != nil)
                    Button("清空选择") { sync.selection.removeAll() }
                        .disabled(sync.busy || sync.selection.isEmpty)
                    Button("批量删除…") { selectingForTrash = true }
                        .disabled(sync.items.isEmpty || !canTrash)
                        .help("单独选择要移到机器人废纸篓的录制，保留当前下载选择")
                    Spacer()
                    Text("已选 \(sync.selection.count) 条").foregroundStyle(.secondary)
                    Button("下载所选", systemImage: "arrow.down.circle") {
                        sync.download(archive: archive)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sync.selection.isEmpty || sync.busy || sync.listError != nil)
                    .help("仅将勾选的录制下载到本机资料库，PC2 原件保留")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .onChange(of: sync.revision) { cancelTrashSelection() }
        .onChange(of: recording?.lastLiveId) { _, id in
            pendingLiveRefresh = id.flatMap { UUID(uuidString: $0) }
            refreshLiveClip()
        }
        .onChange(of: sync.busy) { _, busy in if !busy { refreshLiveClip() } }
        .onChange(of: idleRuntime) { confirmation = nil }
        .onChange(of: local) { confirmation = nil }
        .alert("删除机器人上的录制？", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button("移到机器人废纸篓", role: .destructive) {
                sync.trash(request, downloaded: archive.robotRecordingIDs, runtime: idleRuntime) { [app] id, runtime in
                    try await app.trashRobotRecording(id, runtime: runtime)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text(confirmationText(request))
        }
    }

    // Update metadata after the writer publishes its manifest. Never disturb
    // an in-flight transfer or initiate a download on the user's behalf.
    private func refreshLiveClip() {
        guard let id = pendingLiveRefresh, !sync.busy else { return }
        pendingLiveRefresh = nil
        if !sync.items.contains(where: { $0.id == id }) { sync.refresh(archive: archive) }
    }

    private func requestTrash(_ ids: Set<UUID>) {
        confirmation = sync.requestTrash(ids, downloaded: archive.robotRecordingIDs, runtime: idleRuntime)
    }

    private func cancelTrashSelection() {
        confirmation = nil
        trashIDs.removeAll()
        selectingForTrash = false
    }

    private func confirmationText(_ request: RobotRecordingSync.TrashRequest) -> String {
        let rows = request.items
        let details = rows.prefix(3).map { item in
            let date = Date(timeIntervalSince1970: item.created).formatted(date: .abbreviated, time: .standard)
            let state = request.downloaded.contains(item.id) ? "已下载" : "未下载"
            return "\(date) · \(item.label) · \(state)"
        }.joined(separator: "\n")
        let liveCount = rows.filter { $0.episodeKind == .live }.count
        let summary = rows.count == 1 ? "" :
            "\n共 \(rows.count) 条，其中急停保存 \(rows.filter(\.emergency).count) 条，30sLive保存 \(liveCount) 条，未下载 \(rows.count - request.downloaded.count) 条。"
        return details + summary + "\n\n仅将 PC2 上的原件移到机载废纸篓（.trash），本机副本保留。清空机载废纸篓后才会释放磁盘空间。"
    }

    private func row(_ item: RobotRecordingItem, downloaded: Bool) -> some View {
        let date = Date(timeIntervalSince1970: item.created)
        let dateText = date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
        let selected = selectingForTrash ? trashIDs.contains(item.id) : sync.selection.contains(item.id)
        return HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { selected }, set: { checked in
                if selectingForTrash {
                    if checked { trashIDs.insert(item.id) } else { trashIDs.remove(item.id) }
                } else {
                    if checked { sync.selection.insert(item.id) } else { sync.selection.remove(item.id) }
                }
            })) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 9) {
                        Text(dateText).font(.headline).monospacedDigit()
                        Label(item.label, systemImage: item.episodeKind?.symbol ?? "questionmark.circle")
                            .foregroundStyle(item.emergency ? Color.red : item.episodeKind == .live ? .accentColor : .secondary)
                        Text(item.origin).foregroundStyle(.secondary)
                        if !item.complete { Text("数据有缺失").foregroundStyle(.orange) }
                    }
                    HStack(spacing: 12) {
                        Text(LibraryTime.string(item.duration, precise: item.duration < 1 || item.episodeKind == .live || item.emergency))
                        Text("传感器 \(item.samples) 次")
                        Text("头部 \(item.frames["front", default: 0]) 帧")
                        Text("左腕 \(item.frames["left", default: 0]) 帧")
                        Text("右腕 \(item.frames["right", default: 0]) 帧")
                    }
                    .foregroundStyle(.secondary).monospacedDigit()
                    if let error = sync.failures[item.id], !downloaded {
                        Text(error).foregroundStyle(.orange)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .toggleStyle(.checkbox)
            .disabled(selectingForTrash ? !canTrash : (downloaded || !item.hasData || sync.busy || sync.listError != nil))
            .help("录制 ID · \(item.id.uuidString)")
            if downloaded {
                Button("已下载 · 查看") {
                    archive.selection = item.id
                    app.browsingRobotRecordings = false
                }
                .buttonStyle(.link)
            } else if sync.activeID == item.id {
                StatusDot("下载中", .accentColor)
            } else if !item.hasData {
                Text("无数据").foregroundStyle(.secondary)
            } else if selected && sync.activeID != nil {
                Text("等待下载").foregroundStyle(.secondary)
            }
            if !selectingForTrash {
                Button("删除机载录制", systemImage: "trash", role: .destructive) { requestTrash([item.id]) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .disabled(!canTrash)
                    .help("移到机器人废纸篓，本机副本保留")
                    .accessibilityLabel("删除机器人上的\(dateText)\(item.label)")
            }
        }
    }
}
