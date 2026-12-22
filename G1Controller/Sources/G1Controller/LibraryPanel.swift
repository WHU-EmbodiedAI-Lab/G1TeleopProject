import SwiftUI

struct LibraryPanel: View {
    @EnvironmentObject var archive: RecordingLibrary
    @State private var group: String?
    @State private var query = ""
    @State private var sortOrder = LibraryOrder.newest
    @State private var editor: LibraryEditor?
    @State private var pendingTrash: Tape?
    @State private var targeted: String?

    private var groups: [String] {
        ["未分组"] + archive.groups.filter { $0 != "未分组" }
    }

    private var entries: [Tape] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return archive.tapes.filter { tape in
            (group == nil || group == tape.group) && words.allSatisfy { word in
                [tape.name, tape.notes, tape.group, tape.source, tape.robot?.kind.label ?? ""]
                    .contains { $0.localizedStandardContains(String(word)) }
            }
        }.sorted { a, b in
            switch sortOrder {
            case .newest: return a.created > b.created
            case .oldest: return a.created < b.created
            case .name: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    var body: some View {
        let matches = entries
        let selected = matches.first { $0.id == archive.selection } ?? matches.first
        GeometryReader { proxy in
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    sidebarHeader
                    groupList
                    Divider().padding(.horizontal, 12)
                    recordingList(matches, selected: selected)
                }
                .frame(width: max(197, min(244, proxy.size.width * 0.25)))
                .background(.background.opacity(0.55))
                Divider()
                if let selected {
                    LibraryDetail(tape: selected, editing: editor != nil || pendingTrash?.id == selected.id,
                                  edit: { editor = .tape(selected) },
                                  trash: { pendingTrash = selected })
                    .id(selected.id)
                } else {
                    emptyState
                }
            }
        }
        .disabled(archive.trashing != nil)
        .alert("删除本机录制？", isPresented: Binding(
            get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }
        ), presenting: pendingTrash) { tape in
            Button("取消", role: .cancel) {}
            Button("移到废纸篓", role: .destructive) {
                let next = matches.firstIndex { $0.id == tape.id }.flatMap { index in
                    matches.dropFirst(index + 1).first?.id ?? matches.prefix(index).last?.id
                }
                Task { await archive.moveToTrash(tape, nextSelection: next) }
            }
        } message: { tape in
            let type = tape.robot.map { "（\($0.kind.label)）" } ?? ""
            Text("「\(tape.name)」\(type)\n\(tape.created.formatted(date: .abbreviated, time: .standard))\n\n本机资料库中的整条录制将移到废纸篓，包括画面、传感器数据和备注。机器人上的录制和导入来源文件都会保留。")
        }
        .onChange(of: archive.selection) { _, id in
            // An import can select a newly created tape outside this filter.
            if let id, !entries.contains(where: { $0.id == id }),
               archive.tapes.contains(where: { $0.id == id }) {
                query = ""
                group = nil
            }
        }
        .sheet(item: $editor) { item in
            LibraryEditSheet(item: item, groups: groups) { name, folder, notes in
                switch item {
                case let .group(old):
                    if let old {
                        archive.renameGroup(old, to: name)
                        if group == old, archive.groups.contains(name) { group = name }
                    } else {
                        archive.addGroup(name)
                    }
                case let .tape(tape):
                    archive.update(tape.id, name: name, group: folder, notes: notes)
                    if group == tape.group, folder != tape.group { group = folder }
                }
            }
        }
    }

    private var sidebarHeader: some View {
        VStack(spacing: 11) {
            HStack {
                Text("录制资料库").font(.headline)
                Spacer(minLength: 4)
                Button("导入", systemImage: "square.and.arrow.down") {
                    archive.chooseImport()
                }
                .controlSize(.small).disabled(archive.importing)
                .help("从本机导入录制目录")
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索名称或备注", text: $query)
                    .textFieldStyle(.plain)
                    .help("可搜索名称、分组、备注、来源、急停保存或 30sLive，多个关键词用空格分隔")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }
            .font(.callout)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding([.top, .horizontal], 14)
    }

    private var groupList: some View {
        let counts = Dictionary(grouping: archive.tapes, by: \.group).mapValues(\.count)
        return VStack(spacing: 5) {
            HStack {
                Text("分组").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if let group, group != "未分组" {
                    Button { editor = .group(group) } label: {
                        Image(systemName: "pencil").frame(width: 21, height: 20)
                    }.help("重命名当前分组").accessibilityLabel("重命名当前分组")
                }
                Button { editor = .group(nil) } label: {
                    Image(systemName: "folder.badge.plus").frame(width: 21, height: 20)
                }.help("新建分组").accessibilityLabel("新建分组")
            }
            .buttonStyle(.borderless).padding(.horizontal, 6)
            ScrollView {
                VStack(spacing: 1) {
                    folderButton(nil, count: archive.tapes.count)
                    ForEach(groups, id: \.self) { name in
                        folderButton(name, count: counts[name, default: 0])
                            .dropDestination(for: String.self) { ids, _ in
                                guard ids.count == 1, let id = UUID(uuidString: ids[0]),
                                      let tape = archive.tapes.first(where: { $0.id == id }) else { return false }
                                move(tape, to: name)
                                return true
                            } isTargeted: { isOver in
                                if isOver { targeted = name }
                                else if targeted == name { targeted = nil }
                            }
                            .contextMenu {
                                if name != "未分组" {
                                    Button("重命名分组…") { editor = .group(name) }
                                }
                                Button("新建分组…") { editor = .group(nil) }
                            }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(140, CGFloat(groups.count + 1) * 28))
        }
        .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 9)
    }

    private func folderButton(_ name: String?, count: Int) -> some View {
        let active = group == name
        let hover = targeted != nil && targeted == name
        return Button {
            group = name
        } label: {
            HStack(spacing: 7) {
                Image(systemName: name == nil ? "rectangle.stack" : "folder")
                    .frame(width: 15)
                Text(name ?? "全部录制").lineLimit(1)
                Spacer(minLength: 2)
                Text(String(count)).font(.caption).monospacedDigit()
            }
            .padding(.horizontal, 8).frame(height: 27)
            .foregroundStyle(active || hover ? Color.accentColor : Color.primary)
            .background(Color.accentColor.opacity(hover ? 0.23 : active ? 0.11 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(name ?? "显示全部分组")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func recordingList(_ entries: [Tape], selected: Tape?) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("录制 · \(entries.count)").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("排序", selection: $sortOrder) {
                        ForEach(LibraryOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .fixedSize().help("更改排序").accessibilityLabel("录制排序")
            }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(entries) { tape in
                            row(tape, selected: selected?.id == tape.id)
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 4)
                }
                .focusable().focusEffectDisabled()
                .onDeleteCommand {
                    if !archive.importing { pendingTrash = selected }
                }
                .onMoveCommand { direction in
                    guard let index = entries.firstIndex(where: { $0.id == selected?.id }),
                          direction == .up || direction == .down else { return }
                    let next = index + (direction == .up ? -1 : 1)
                    if entries.indices.contains(next) { archive.selection = entries[next].id }
                }
                .onChange(of: selected?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .overlay {
                if entries.isEmpty {
                    Text(query.isEmpty ? "暂无录制" : "没有匹配项")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ tape: Tape, selected: Bool) -> some View {
        Button {
            archive.selection = tape.id
        } label: {
            LibraryEntry(tape: tape)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Color.accentColor.opacity(selected ? 0.11 : 0),
                            in: RoundedRectangle(cornerRadius: 9))
                .overlay(alignment: .leading) {
                    if selected {
                        Capsule().fill(Color.accentColor).frame(width: 3).padding(.vertical, 11)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).id(tape.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .draggable(tape.id.uuidString) {
            Label(tape.name, systemImage: "film")
                .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .contextMenu {
            Button("编辑名称和备注…") { editor = .tape(tape) }
            Menu("移到分组") {
                ForEach(groups, id: \.self) { name in
                    Button(name) { move(tape, to: name) }.disabled(name == tape.group)
                }
            }
            Divider()
            Button("在访达中显示") { archive.reveal(tape.id) }
            Button("删除本机录制…", role: .destructive) { pendingTrash = tape }
                .disabled(archive.importing)
        }
    }

    private func move(_ tape: Tape, to name: String) {
        guard tape.group != name else { return }
        archive.update(tape.id, name: tape.name, group: name, notes: tape.notes)
    }

    private var emptyState: some View {
        let filtered = !query.isEmpty || group != nil
        return ContentUnavailableView {
            Label(filtered ? "没有匹配的录制" : "资料库中还没有录制",
                  systemImage: filtered ? "magnifyingglass" : "film.stack")
        } description: {
            Text(filtered ? "试试其他名称、备注或分组。" : "结束录制后可在这里回放，也可以从本机导入。")
        } actions: {
            if filtered {
                Button("清除筛选") { query = ""; group = nil }
            } else {
                Button("导入录制…") { archive.chooseImport() }
                    .buttonStyle(.borderedProminent).disabled(archive.importing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private enum LibraryOrder: String, CaseIterable {
    case newest = "最新优先", oldest = "最早优先", name = "按名称"
}

private struct LibraryEntry: View {
    let tape: Tape
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let kind = tape.robot?.kind, kind != .manual {
                Label(kind.label, systemImage: kind.symbol)
                    .font(.caption.weight(.semibold)).foregroundStyle(tape.isEmergency ? Color.red : .accentColor)
            }
            HStack(spacing: 6) {
                Image(systemName: tape.interrupted ? "exclamationmark.triangle" : tape.simulated ? "cube" : "film")
                    .font(.caption)
                Text(tape.name).font(.callout.weight(.semibold)).lineLimit(1)
            }
            HStack(spacing: 4) {
                Text(tape.created.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))
                Spacer(minLength: 0)
                Text(LibraryTime.string(tape.duration, precise: tape.isEmergency || tape.robot?.kind == .live)).monospacedDigit()
            }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if !tape.notes.isEmpty {
                Text(tape.notes).lineLimit(1).foregroundStyle(.secondary).font(.caption)
            }
        }
        .padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle()).help(tape.name)
    }
}

private enum LibraryEditor: Identifiable {
    case group(String?)
    case tape(Tape)
    var id: String {
        switch self {
        case let .group(name): return "group-" + (name ?? "")
        case let .tape(tape): return tape.id.uuidString
        }
    }
}

private struct LibraryEditSheet: View {
    let item: LibraryEditor
    let groups: [String]
    let save: (String, String, String) -> Void
    @State private var name = ""
    @State private var folder = "未分组"
    @State private var notes = ""
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var tape: Tape? {
        if case let .tape(tape) = item { return tape }
        return nil
    }

    private var title: String {
        if case let .group(old) = item { return old == nil ? "新建分组" : "重命名分组" }
        return "编辑录制信息"
    }

    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validation: String? {
        if clean.isEmpty { return "请输入名称" }
        if clean.count > (tape == nil ? 48 : 80) { return "名称超过字数限制" }
        if notes.count > 4096 { return "备注最多 4096 个字符" }
        if case let .group(old) = item, clean != old, groups.contains(clean) { return "已有同名分组" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text(tape == nil ? "分组名称" : "录制名称").foregroundStyle(.secondary)
                TextField(tape == nil ? "最多 48 个字符" : "最多 80 个字符", text: $name)
                    .textFieldStyle(.roundedBorder).focused($focused)
            }
            if tape != nil {
                Picker("所属分组", selection: $folder) {
                    ForEach(groups, id: \.self) { Text($0).tag($0) }
                }
                HStack {
                    Text("备注").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(notes.count) / 4096").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
                TextEditor(text: $notes)
                    .font(.body).padding(6).frame(height: 114)
                    .scrollContentBackground(.hidden)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            }
            HStack(spacing: 10) {
                if let validation, !name.isEmpty {
                    Text(validation).foregroundStyle(.orange).font(.callout)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    save(clean, folder, notes)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(validation != nil)
            }
        }
        .padding(22).frame(width: 402)
        .onAppear {
            switch item {
            case let .group(old): name = old ?? ""
            case let .tape(tape):
                name = tape.name
                folder = tape.group
                notes = tape.notes
            }
            focused = true
        }
    }
}
