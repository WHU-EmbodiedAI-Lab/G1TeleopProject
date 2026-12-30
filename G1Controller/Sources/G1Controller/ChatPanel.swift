import SwiftUI

struct ChatPanel: View {
    @ObservedObject var chat: ChatModel
    let host: String?
    @State private var editing = false
    @State private var editingVoice = false
    @State private var confirmClear = false
    @FocusState private var composing: Bool

    var body: some View {
        VStack(spacing: 0) {
            if editingVoice {
                ChatVoicePanel(chat: chat, audio: chat.audio, editing: $editingVoice)
            } else if editing {
                ChatSettingsPanel(chat: chat, editing: $editing)
            } else {
                header
                Divider()
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if chat.messages.isEmpty { welcome } else { transcript }
                        composer
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    Divider()
                    AudioInspector(chat: chat, audio: chat.audio, host: host) {
                        chat.setListening(false)
                        editingVoice = true
                    }.frame(width: 248)
                }
            }
        }
        .task { await chat.loadKey() }
        .onChange(of: host, initial: true) { _, value in chat.setHost(value) }
        .onDisappear { chat.leave() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.tint)
            if let title = chat.messages.first(where: { $0.details.title != nil })?.details.title {
                Text(verbatim: title).font(.headline).lineLimit(1).truncationMode(.tail)
                Text(chat.preferences.api.model).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text(chat.preferences.api.model).font(.headline)
                if chat.preferences.api.thinking { Text("思考模式").foregroundStyle(.secondary) }
            }
            if chat.preferences.api.usesWeb { Image(systemName: "globe").help("已启用 DeepSeek 网络工具") }
            Spacer()
            Button("新对话", systemImage: "square.and.pencil") { confirmClear = true }
                .disabled(chat.messages.isEmpty && chat.draft.isEmpty)
                .confirmationDialog("清空当前对话和输入内容？", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("清空对话", role: .destructive) { chat.clear() }
                    Button("取消", role: .cancel) {}
                }
            Button("对话设置", systemImage: "slider.horizontal.3", action: configure)
                .disabled(chat.busy || chat.loadingKey)
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func configure() {
        chat.setListening(false)
        editing = true
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.bubble").font(.system(size: 38)).foregroundStyle(.tint)
            Text(chat.hasKey ? "想聊点什么？" : "与 DeepSeek 对话").font(.title2.weight(.semibold))
            Text(chat.hasKey ? "输入文字，或在右侧开启语音识别。" : "先添加 API Key，就能用文字或语音提问。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !chat.hasKey {
                Button("设置 API Key", action: configure).buttonStyle(.borderedProminent)
                    .disabled(chat.loadingKey)
            }
        }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(chat.messages) { message in
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .trailing, spacing: 5) {
                                if let source = message.source {
                                    Label(source.rawValue, systemImage: "mic").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(verbatim: message.user).textSelection(.enabled)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                            }.padding(.leading, 32).frame(maxWidth: .infinity, alignment: .trailing)
                            HStack(spacing: 7) {
                                Image(systemName: "bubble.left.fill").foregroundStyle(.tint)
                                Text("DeepSeek").font(.headline)
                                if message.complete {
                                    ReplayButton(chat: chat, audio: chat.audio, message: message)
                                } else if message.id == chat.messages.last?.id, chat.phase == .requesting {
                                    ProgressView().controlSize(.small)
                                    if message.answer.isEmpty { Text("正在回答…").foregroundStyle(.secondary) }
                                } else { Text("回复未完成").font(.callout).foregroundStyle(.secondary) }
                            }
                            if !message.answer.isEmpty {
                                Text(verbatim: message.answer).lineSpacing(4).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if message.complete { ChatMetadata(details: message.details) }
                        }
                    }
                    Color.clear.frame(height: 1).id("latest")
                }.padding(.horizontal, 20).padding(.top, 18)
            }
            .onChange(of: chat.messages.last?.answer.utf8.count, initial: true) { _, _ in
                proxy.scrollTo("latest", anchor: .bottom)
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            ChatEndConfirmation(audio: chat.audio)
            if let issue = chat.issue {
                HStack {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { chat.issue = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).help("关闭提示")
                }.font(.callout)
            }
            if !chat.partial.isEmpty {
                Label(chat.partial, systemImage: "waveform").foregroundStyle(.secondary).lineLimit(3)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("输入消息…", text: $chat.draft, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.plain).focused($composing)
                    .onSubmit { chat.send() }
                if chat.busy {
                    Button(chat.phase == .requesting ? "停止生成" : "取消播报", systemImage: "stop.fill") { chat.stop() }
                        .help(chat.phase == .requesting ? "停止本次回答" : "取消后续内容，G1 可能会继续朗读当前段")
                } else {
                    Button("发送", systemImage: "arrow.up", action: chat.send)
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.hasKey)
                }
            }.padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(composing ? Color.accentColor : Color.secondary.opacity(0.3)))
            HStack {
                Text("仅对话，不执行机器人动作。")
                Spacer()
                Text("⌘ ↩ 发送")
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 18).padding(.bottom, 14).padding(.top, 8)
    }
}

private struct ChatMetadata: View {
    let details: ChatDetails
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !details.citations.isEmpty {
                DisclosureGroup("参考网页（\(details.citations.count)）") {
                    ForEach(Array(details.citations.enumerated()), id: \.offset) { _, link in
                        Text(verbatim: link).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            HStack {
                if let count = details.totalTokens { Text("\(count) tokens") }
                if let value = details.meanLogprob {
                    Text(String(format: "平均对数概率 %.3f", value))
                }
                if let mass = details.meanTopMass {
                    Text(String(format: "候选概率覆盖率 %.1f%%", mass * 100))
                }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct ReplayButton: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var audio: ChatAudioLink
    let message: ChatModel.Message
    var body: some View {
        if audio.ready {
            Button { chat.replay(message) } label: { Image(systemName: "speaker.wave.2") }
                .buttonStyle(.borderless).help("在 G1 上播放").disabled(chat.busy)
        }
    }
}

private struct AudioInspector: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var audio: ChatAudioLink
    let host: String?
    let configureVoice: () -> Void
    @State private var level: Double?

    private func bind<T>(_ key: WritableKeyPath<ChatPreferences, T>) -> Binding<T> {
        Binding(get: { chat.preferences[keyPath: key] }, set: { value in chat.update { $0[keyPath: key] = value } })
    }

    private var status: String {
        switch chat.phase {
        case .idle: "识别已关闭"
        case .authorizing: "正在准备识别…"
        case .listening: "正在聆听 · " + chat.preferences.source.rawValue
        case .requesting: chat.listeningEnabled ? "等待回复 · 识别暂停" : "等待回复"
        case .playing: "G1 播报中 · 识别暂停"
        case .settling: "等待尾音消退"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("语音识别", isOn: Binding(get: { chat.listeningEnabled }, set: chat.setListening))
                    .toggleStyle(.switch).font(.headline)
                Label(status, systemImage: chat.phase == .listening ? "waveform" : "mic.slash")
                    .foregroundStyle(chat.phase == .listening ? Color.green : .secondary)
                    .font(.callout)
                Picker("麦克风", selection: bind(\.source)) {
                    ForEach(ChatPreferences.Source.allCases, id: \.self) { source in
                        Text(source.rawValue).tag(source)
                    }
                }.pickerStyle(.segmented)
                Picker("识别语言", selection: bind(\.locale)) {
                    Text("普通话").tag("zh-CN")
                    Text("英语").tag("en-US")
                }
                Toggle("识别结束后自动发送", isOn: bind(\.autoSend))
                Text(chat.preferences.autoSend ? "说完停顿后，文字会发送给 DeepSeek。" : "每次识别一句，填入输入框后可修改。")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Label("G1 扬声器", systemImage: "speaker.wave.2").font(.headline)
                    Spacer()
                    if audio.ready {
                        Button { audio.updateVolume() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("重新读取音量")
                            .disabled(chat.busy || audio.changingVolume)
                    }
                }
                Picker("原生声音", selection: Binding(get: { chat.voice.selectedID }, set: { id in
                    var voice = chat.voice
                    voice.selectedID = id
                    chat.saveVoice(voice)
                })) {
                    Text("中英自动").tag(UInt16?.none)
                    ForEach(chat.voice.choices) { item in
                        Text(verbatim: item.label).tag(Optional(item.id))
                    }
                }.lineLimit(1).disabled(chat.busy)
                HStack {
                    Toggle("自动朗读回复", isOn: bind(\.speak)).disabled(!audio.ready || chat.busy)
                    Spacer()
                    Button("试听与管理", action: configureVoice).disabled(chat.busy)
                }
                HStack {
                    Text("音量")
                    Slider(value: Binding(get: { level ?? Double(audio.volume ?? 0) }, set: { level = $0 }),
                           in: 0...100, step: 1) { editing in
                        if !editing, let level { audio.updateVolume(Int(level)); self.level = nil }
                    }.accessibilityLabel("G1 音量")
                        .disabled(audio.volume == nil || audio.changingVolume || chat.busy)
                    Text((level.map(Int.init) ?? audio.volume).map { "\($0)%" } ?? "—")
                        .monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                if let issue = audio.issue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
                if audio.connecting || audio.changingVolume {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(audio.connecting ? "正在连接音频…" : "正在确认音量…")
                    }.font(.callout)
                } else if !audio.ready, let host {
                    Button("重新连接音频") { audio.connect(host) }
                } else if host == nil {
                    Text("连接 G1 后可试听、调节音量和使用机身麦克风。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                Stepper(value: bind(\.tailMS), in: 500...3000, step: 100) {
                    Text("尾音缓冲  \(chat.preferences.tailMS) ms").monospacedDigit()
                }
                Text("播报期间暂停识别。语音识别优先在本机处理，部分语言或设备可能使用 Apple 服务。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(16)
        }
    }
}
