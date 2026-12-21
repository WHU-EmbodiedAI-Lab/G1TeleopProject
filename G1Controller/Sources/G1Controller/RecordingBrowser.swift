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
                    if sync.loading { ProgressView().controlSize(.small) }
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

    var body: some View {
        let local = archive.robotRecordingIDs
        let recording = app.snapshot?.recorder
        VStack(spacing: 0) {
            HStack {
                Text("机载录制").font(.title3.weight(.semibold))
                Text("\(sync.items.count) 条").foregroundStyle(.secondary)
                Spacer()
                if recording?.flushing == true || recording?.emergencyFlushing == true {
                    StatusDot("正在保存，完成后请刷新", .orange)
                } else if recording?.recording == true {
                    StatusDot("正在录制，保存后可下载", .red)
                } else {
                    Text("只显示 PC2 已保存的录制").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            if let error = sync.listError {
                Label("清单刷新失败。\(error)", systemImage: "exclamationmark.triangle")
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
                Button("全选未下载") {
                    sync.selection = Set(sync.items.filter(\.hasData).map(\.id)).subtracting(local)
                }
                .disabled(sync.items.isEmpty || sync.busy || sync.listError != nil)
                Button("清空选择") { sync.selection.removeAll() }
                    .disabled(sync.busy || sync.selection.isEmpty)
                Spacer()
                Text("已选 \(sync.selection.count) 条").foregroundStyle(.secondary)
                Button("下载所选", systemImage: "arrow.down.circle") {
                    sync.download(archive: archive)
                }
                .buttonStyle(.borderedProminent)
                .disabled(sync.selection.isEmpty || sync.busy || sync.listError != nil)
                .help("仅将勾选的录制下载到本机资料库，PC2 原件保留")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private func row(_ item: RobotRecordingItem, downloaded: Bool) -> some View {
        let date = Date(timeIntervalSince1970: item.created)
        let dateText = date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second())
        let selected = sync.selection.contains(item.id)
        return HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { selected }, set: { checked in
                if checked { sync.selection.insert(item.id) } else { sync.selection.remove(item.id) }
            })) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 9) {
                        Text(dateText).font(.headline).monospacedDigit()
                        Label(item.label, systemImage: item.emergency ? "exclamationmark.octagon.fill" : "record.circle")
                            .foregroundStyle(item.emergency ? Color.red : .secondary)
                        Text(item.origin).foregroundStyle(.secondary)
                        if !item.complete { Text("数据有缺失").foregroundStyle(.orange) }
                    }
                    HStack(spacing: 12) {
                        Text(LibraryTime.string(item.duration, precise: item.duration < 1))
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
            .disabled(downloaded || !item.hasData || sync.busy || sync.listError != nil)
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
        }
    }
}
