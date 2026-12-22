import SwiftUI

struct VlaTask: Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var side: N17Side
    var target: VlaTarget
    var macPath: String
    var robotPath: String
    var instruction: String = ""

    static let instructionByteLimit = 512
    var trimmedInstruction: String { instruction.trimmingCharacters(in: .whitespacesAndNewlines) }

    // Keep ~ unexpanded until launch so each machine uses its own home directory.
    var modelPath: String { target == .local ? macPath : robotPath }

    static func defaultPath(for side: N17Side, on target: VlaTarget) -> String {
        let suffix = target == .local ? "mps-\(side.rawValue)" : "jetson-current/\(side.rawValue)"
        return "~/.local/share/g1-stage-c/" + suffix
    }

    static func defaults(for side: N17Side, target: VlaTarget) -> VlaTask {
        VlaTask(id: UUID(), name: side.title, side: side, target: target,
                macPath: defaultPath(for: side, on: .local), robotPath: defaultPath(for: side, on: .robot))
    }

    mutating func changeSide(to next: N17Side) {
        if name == side.title { name = next.title }
        if macPath == Self.defaultPath(for: side, on: .local) { macPath = Self.defaultPath(for: next, on: .local) }
        if robotPath == Self.defaultPath(for: side, on: .robot) { robotPath = Self.defaultPath(for: next, on: .robot) }
        side = next
    }

    var issue: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写任务名称。" }
        if name.count > 48 || name.utf8.count > 192 || name.rangeOfCharacter(from: .controlCharacters) != nil {
            return "任务名称限 48 个字，不能包含换行或控制字符。"
        }
        if trimmedInstruction.utf8.count > Self.instructionByteLimit {
            return "模型指令超过 \(Self.instructionByteLimit) 字节，请缩短后保存。"
        }
        if instruction.contains("<|") || instruction.contains("|>") {
            return "模型指令不能包含 <| 或 |> 等保留的模板标记。"
        }
        if instruction.unicodeScalars.contains(where: { $0.value != 10 && CharacterSet.controlCharacters.contains($0) }) {
            return "模型指令允许换行，请删除其他控制字符。"
        }
        return pathIssue(for: target)
    }

    func pathIssue(for machine: VlaTarget) -> String? {
        let host = machine == .local ? "Mac" : "PC2"
        let path = machine == .local ? macPath : robotPath
        guard path.hasPrefix("/") || path.hasPrefix("~/") else {
            return "请填写 \(host) 的模型目录，以 / 或 ~/ 开头。"
        }
        guard path.utf8.count <= 2048, path.rangeOfCharacter(from: .controlCharacters) == nil else {
            return "\(host) 路径限 2048 字节，不能包含换行或控制字符。"
        }
        return nil
    }
}

extension VlaTask {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        side = try fields.decode(N17Side.self, forKey: .side)
        target = try fields.decode(VlaTarget.self, forKey: .target)
        macPath = try fields.decode(String.self, forKey: .macPath)
        robotPath = try fields.decode(String.self, forKey: .robotPath)
        // Earlier catalogs used the exported prompt. Keep every saved path and task ID.
        if fields.contains(.instruction) {
            instruction = try fields.decode(String.self, forKey: .instruction)
        }
    }
}

struct VlaTaskCatalog: Equatable, Codable {
    var tasks: [VlaTask]
    var selectedID: UUID?
    var selected: VlaTask? { tasks.first { $0.id == selectedID } }
    private static let key = "vlaTaskCatalog.v1"

    @MainActor static func load() -> VlaTaskCatalog {
        let prefs = UserDefaults.standard
        if let stored = prefs.object(forKey: key) {
            // A malformed selection must not silently activate a different model.
            guard let data = stored as? Data,
                  let catalog = try? JSONDecoder().decode(Self.self, from: data),
                  Set(catalog.tasks.map(\.id)).count == catalog.tasks.count else {
                return Self(tasks: [], selectedID: nil)
            }
            return catalog.importRobotModelIfInstalled(prefs)
        }
        let saved = prefs.string(forKey: "vlaTarget").flatMap(VlaTarget.init(rawValue:))
        let right = VlaTask.defaultPath(for: .right, on: .local)
        let path = (right as NSString).expandingTildeInPath + "/stage_c.pt"
        let installed = FileManager.default.isExecutableFile(atPath: MacVla.bin.path) &&
            FileManager.default.isReadableFile(atPath: path)
        let target = saved ?? (installed ? .local : .robot)
        let tasks = N17Side.allCases.map { VlaTask.defaults(for: $0, target: target) }
        let catalog = Self(tasks: tasks, selectedID: tasks.first { $0.side == .right }?.id)
        catalog.save()
        return catalog.importRobotModelIfInstalled(prefs)
    }

    // Only the Mac that completed and checked this deployment has the
    // receipt. Keep existing entries intact and respect subsequent edits.
    private func importRobotModelIfInstalled(_ prefs: UserDefaults) -> Self {
        let flag = "vlaTaskCatalog.imported.checkpoint-12000"
        let path = "~/.local/share/g1-stage-c/checkpoint-12000/"
        let receipt = ((path + "pc2-installed.sha256") as NSString).expandingTildeInPath
        guard !prefs.bool(forKey: flag), FileManager.default.isReadableFile(atPath: receipt) else { return self }
        var result = self
        let selectedSide = selected?.side ?? .right
        for side in N17Side.allCases {
            var task = VlaTask.defaults(for: side, target: .robot)
            task.name = "12000 · " + (side == .right ? "右手" : "左手") + "可乐放白盘"
            task.robotPath = path + side.rawValue
            // The exported right prompt is built into the model. The left
            // manifest selects its matching language tokens at load time.
            task.instruction = "pick up the coca cola bottle with your " + side.rawValue + " hand and place it on the white plate"
            result.tasks.append(task)
            if side == selectedSide { result.selectedID = task.id }
        }
        result.save()
        prefs.set(true, forKey: flag)
        return result
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

@MainActor struct VlaTasksPanel: View {
    @EnvironmentObject private var app: Console
    @State private var draft: VlaTask?
    @State private var deleting: VlaTask?
    @State private var tokenCheck: (text: String, count: Int, error: String?)?
    @FocusState private var editingName: Bool

    private var catalog: VlaTaskCatalog { app.taskCatalog }
    private var current: VlaTask? { draft ?? catalog.selected }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if app.vlaBusy {
                    Label("请先停止 VLA，再切换任务或修改模型。", systemImage: "lock")
                } else if draft != nil {
                    Label("更改尚未保存，离开此页会放弃更改。", systemImage: "pencil")
                } else {
                    Text("在这里设置任务和模型，回到概览后启动 VLA 并发送所选指令。")
                }
                Spacer()
                Button("返回概览") { app.page = .dashboard }.disabled(draft != nil)
            }.foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 16) {
                taskList.frame(width: 230)
                ScrollView {
                    if let current {
                        editor(Binding(get: { draft ?? current }, set: { draft = $0 == catalog.selected ? nil : $0 }))
                    } else {
                        ContentUnavailableView("请选择或添加任务", systemImage: "list.bullet.rectangle")
                            .padding(.top, 80)
                    }
                }
            }.disabled(app.vlaBusy)
        }
        .padding(20)
        .onChange(of: app.vlaBusy) { _, busy in
            if busy { draft = nil; deleting = nil }
        }
        .alert(item: $deleting) { task in
            Alert(title: Text("删除「\(task.name)」？"),
                  message: Text("仅删除本机的任务配置，保留 Mac 和 PC2 上的模型文件。"),
                  primaryButton: .destructive(Text("删除")) { remove(task) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private var taskList: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Header("任务列表", "list.bullet")
                    Spacer()
                    Button("添加任务", systemImage: "plus", action: add)
                        .labelStyle(.iconOnly).help("添加任务")
                }
                Divider()
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(catalog.tasks) { task in
                            let selected = current?.id == task.id
                            Button { app.selectTask(task.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: task.target == .local ? "laptopcomputer" : "cpu")
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(task.name).fontWeight(.medium).lineLimit(1)
                                        Text((task.target == .local ? "Mac" : "PC2") +
                                             (task.side == .left ? " · 左手" : " · 右手"))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 2)
                                    if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                                }
                                .padding(10)
                                .background(Color.accentColor.opacity(selected ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help(task.name + "\n" + task.modelPath)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
            }.disabled(draft != nil)
        }
    }

    private func editor(_ task: Binding<VlaTask>) -> some View {
        let value = task.wrappedValue
        let side = Binding(get: { task.wrappedValue.side }, set: { task.wrappedValue.changeSide(to: $0) })
        let adding = !catalog.tasks.contains { $0.id == value.id }
        let prompt = value.trimmedInstruction
        let checking = !prompt.isEmpty && tokenCheck?.text != prompt
        let issue = saveIssue(value) ?? (checking || prompt.isEmpty ? nil : tokenCheck?.error)
        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Header(adding ? "添加任务" : "任务设置", "slider.horizontal.3")
                    Spacer()
                    if !adding {
                        Button("删除任务…", systemImage: "trash", role: .destructive) { deleting = value }
                            .buttonStyle(.borderless).disabled(draft != nil)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("任务名称")
                        TextField("在概览中显示的名称", text: task.name)
                            .labelsHidden().focused($editingName)
                    }
                    GridRow {
                        Text("操作手")
                        Picker("操作手", selection: side) {
                            Text("左手").tag(N17Side.left)
                            Text("右手").tag(N17Side.right)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                    GridRow {
                        Text("运行位置")
                        Picker("运行位置", selection: task.target) {
                            Text("机器人 PC2").tag(VlaTarget.robot)
                            Text("本机 Mac").tag(VlaTarget.local)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                }
                Divider()
                instructionEditor(task.instruction, bytes: value.trimmedInstruction.utf8.count)
                Divider()
                modelDirectory(.robot, path: task.robotPath, task: value)
                modelDirectory(.local, path: task.macPath, task: value)
                Text("填写各自设备上包含 manifest.json 和 stage_c.pt 的可信模型目录。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("取消") { draft = nil }.disabled(draft == nil)
                    Button("保存并选用") { save(value) }
                        .buttonStyle(.borderedProminent).disabled(draft == nil || issue != nil || checking)
                }
            }
        }
        .task(id: prompt) {
            guard !prompt.isEmpty else { tokenCheck = nil; return }
            do {
                try await Task.sleep(for: .milliseconds(220))
                let count = try await Task.detached(priority: .userInitiated) {
                    try VlaInstruction.instructionTokens(prompt).count
                }.value
                if !Task.isCancelled { tokenCheck = (prompt, count, nil) }
            } catch {
                if !Task.isCancelled { tokenCheck = (prompt, 0, error.localizedDescription) }
            }
        }
    }

    private func instructionEditor(_ text: Binding<String>, bytes: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("模型指令").fontWeight(.medium)
                Spacer()
                if bytes > 0, let check = tokenCheck, check.error == nil,
                   check.text == text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Text("\(check.count) / 128 词元").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Text("\(bytes) / \(VlaTask.instructionByteLimit) 字节")
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(bytes > VlaTask.instructionByteLimit ? Color.orange : Color.secondary)
            }
            TextEditor(text: text)
                .font(.body).autocorrectionDisabled().scrollContentBackground(.hidden)
                .frame(height: 62).padding(5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.tertiary, lineWidth: 0.75))
                .accessibilityLabel("模型指令")
            Text("留空使用模型默认指令。中文和英文均按原文发送，建议使用训练时的英文。请在指令中写明使用哪只手，并与上方选择保持一致。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func modelDirectory(_ target: VlaTarget, path: Binding<String>, task: VlaTask) -> some View {
        let local = target == .local
        let standard = VlaTask.defaultPath(for: task.side, on: target)
        let title = local ? "Mac 模型目录 · MPS" : "PC2 模型目录 · CUDA"
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).fontWeight(.medium)
                if target == task.target { StatusDot("本次使用", .accentColor) }
                Spacer()
                if local { Button("选择…") { chooseDirectory(task) } }
                Button("恢复默认") { path.wrappedValue = standard }.disabled(path.wrappedValue == standard)
            }.controlSize(.small)
            TextField(title, text: path, prompt: Text(standard), axis: .vertical)
                .font(.system(.callout, design: .monospaced)).lineLimit(1...3)
                .textFieldStyle(.roundedBorder).labelsHidden().autocorrectionDisabled()
        }
    }

    private func add() {
        var task = VlaTask.defaults(for: .right, target: catalog.selected?.target ?? .robot)
        task.name = ""
        draft = task
        editingName = true
    }

    private func chooseDirectory(_ task: VlaTask) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "选择本机 MPS 模型所在的目录。"
        panel.prompt = "选择"
        panel.begin { response in
            guard response == .OK, let url = panel.url, app.page == .vlaTasks,
                  !app.vlaBusy, var edited = current, edited.id == task.id else { return }
            edited.macPath = url.path
            draft = edited == catalog.selected ? nil : edited
        }
    }

    private func saveIssue(_ task: VlaTask) -> String? {
        if let issue = task.issue { return issue }
        let other: VlaTarget = task.target == .local ? .robot : .local
        if !(other == .local ? task.macPath : task.robotPath).isEmpty, let issue = task.pathIssue(for: other) {
            return issue
        }
        let name = task.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if catalog.tasks.contains(where: { $0.id != task.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return "已有同名任务，请换一个名称。"
        }
        return nil
    }

    private func save(_ task: VlaTask) {
        guard !app.vlaBusy, saveIssue(task) == nil else { return }
        var updated = catalog
        var saved = task
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.instruction = task.trimmedInstruction
        if let index = updated.tasks.firstIndex(where: { $0.id == saved.id }) {
            updated.tasks[index] = saved
        } else {
            updated.tasks.append(saved)
        }
        updated.selectedID = saved.id
        app.updateTaskCatalog(updated)
        draft = nil
    }

    private func remove(_ task: VlaTask) {
        guard !app.vlaBusy, catalog.selected == task else { return }
        var updated = catalog
        updated.tasks.removeAll { $0.id == task.id }
        updated.selectedID = updated.tasks.first?.id
        app.updateTaskCatalog(updated)
    }
}
