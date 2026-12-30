import SwiftUI

struct ChatEndConfirmation: View {
    @ObservedObject var audio: ChatAudioLink

    var body: some View {
        if audio.canConfirmEnd {
            HStack(spacing: 10) {
                Label("等待 G1 结束信号。听到本段结束后可手动确认。", systemImage: "ear")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("已播完", action: audio.confirmEnd)
            }
        }
    }
}

/// All edits stay local until Save. Auditions use the draft ID, never the
/// chat API, and do not persist the sample or add it to the transcript.
struct ChatVoicePanel: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var audio: ChatAudioLink
    @Binding var editing: Bool
    @State private var voice = ChatVoice()
    @State private var adding = false
    @State private var number = ""
    @State private var name = ""
    @State private var sample: String?
    @State private var deleting = false
    @State private var attemptedPreview = false

    private var selected: ChatVoice.Preset? { voice.choices.first { $0.id == voice.selectedID } }
    private var id: UInt16? { adding ? ChatVoice.customID(number) : voice.selectedID }
    private var example: String {
        id == 1 ? "Hello, I’m G1. What would you like to talk about today?" : "你好，我是宇树机器人 G1。今天想聊点什么？"
    }
    private var text: String { sample ?? example }
    private var numberError: String? {
        guard adding else { return nil }
        guard let id else { return "请填写 2 到 65535 之间的整数。" }
        if voice.custom.contains(where: { $0.id == id }) { return "此编号已保存，请从左侧选择。" }
        return nil
    }
    private var invalidName: Bool { (adding || (id ?? 0) > 1) && ChatVoice.presetName(name) == nil }
    private var speaker: UInt16 { id ?? voice.speaker(for: text, locale: chat.preferences.locale) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("G1 原生声音", systemImage: "waveform").font(.headline)
                Spacer()
                Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
                Button("保存并使用", action: save).buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command).disabled(numberError != nil || invalidName)
            }.padding(.horizontal, 18).padding(.vertical, 12).disabled(chat.busy)
            Divider()
            HStack(spacing: 0) {
                choices.frame(width: 224).disabled(chat.busy)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        details.disabled(chat.busy)
                        Divider()
                        preview
                        Divider()
                        Label("语音由 G1 在机身上合成。试听不会向 DeepSeek 发送文字，也不会加入对话。", systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(22).frame(maxWidth: 600, alignment: .leading).frame(maxWidth: .infinity)
                }.background(Color(nsColor: .textBackgroundColor))
            }
        }
        .onAppear {
            voice = chat.voice
            select(voice.selectedID)
        }
    }

    private var choices: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("播报方式").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.leading, 9).padding(.bottom, 4)
                row("中英自动", icon: "globe", selected: !adding && voice.selectedID == nil) { select(nil) }
                ForEach(ChatVoice.builtIn) { preset in
                    choice(preset)
                }
                Divider().padding(.vertical, 10)
                Text("自定义声音").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.leading, 9).padding(.bottom, 4)
                ForEach(voice.custom) { choice($0) }
                row("添加声音编号", icon: "plus.circle", selected: adding) {
                    if !adding { name = ""; number = "" }
                    adding = true
                }
                Text("仅当机身固件支持其他编号时，才会有更多声音。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 9).padding(.top, 5)
            }.padding(.horizontal, 10).padding(.vertical, 18)
        }
    }

    private func choice(_ item: ChatVoice.Preset) -> some View {
        row(item.name, icon: "waveform", selected: !adding && item.id == voice.selectedID, number: item.id) {
            select(item.id)
        }
    }

    private func row(_ title: String, icon: String, selected: Bool, number: UInt16? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 17).foregroundStyle(.tint)
                Text(verbatim: title).lineLimit(1).fontWeight(selected ? .semibold : .regular)
                Spacer(minLength: 0)
                if let number {
                    Text(verbatim: "ID \(number)").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
            }.padding(.horizontal, 9).frame(height: 34).contentShape(Rectangle())
                .background(Color.accentColor.opacity(selected ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(adding ? "添加声音编号" : selected?.name ?? "中英自动")
                    .font(.title2.weight(.semibold)).lineLimit(1)
                Spacer()
                if let id, !adding {
                    Text(verbatim: "ID \(id)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if adding {
                HStack {
                    TextField("声音编号", text: $number, prompt: Text("speaker_id")).frame(width: 166)
                    TextField("名称", text: $name, prompt: Text("选填，最多 24 字"))
                }
                if let numberError, !number.isEmpty {
                    Text(numberError).font(.callout).foregroundStyle(.orange)
                } else {
                    Text("请填写固件提供的编号。建议先试听，确认声音符合预期再保存。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if let id, id > 1 {
                HStack {
                    TextField("名称", text: $name, prompt: Text("选填，最多 24 字"))
                    Button("移除声音", role: .destructive) { deleting = true }
                        .confirmationDialog("从本机列表移除这个编号？", isPresented: $deleting, titleVisibility: .visible) {
                            Button("移除", role: .destructive) { voice.removePreset(id: id); select(nil) }
                            Button("取消", role: .cancel) {}
                        }
                }
            } else {
                Text(id == nil ? "回复含汉字时使用中文（ID 0），纯英文使用英文（ID 1）。" :
                     "自动朗读和手动重播都使用此编号，识别语言保持不变。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if invalidName {
                Text("请使用 24 字以内的单行名称。").font(.callout).foregroundStyle(.orange)
            }
        }
        .onChange(of: name) { _, new in
            if !adding, let id, id > 1 { voice.setPreset(id: id, name: new) }
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("试听文字").font(.headline)
                Spacer()
                Text("\(text.unicodeScalars.count) / 120").monospacedDigit()
                    .foregroundStyle(text.unicodeScalars.count > 120 ? Color.orange : .secondary)
                Button("恢复示例") { sample = nil }.buttonStyle(.link).disabled(sample == nil || chat.busy)
            }
            TextField("输入一段要让 G1 朗读的文字…", text: Binding(get: { text }, set: { sample = $0 }), axis: .vertical)
                .lineLimit(3...5).textFieldStyle(.plain).padding(12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25)))
                .disabled(chat.busy)
            HStack {
                if chat.busy {
                    Button("取消试听", systemImage: "stop.fill", action: chat.stop)
                    ProgressView().controlSize(.small)
                    Text(chat.phase == .settling ? "等待尾音消退" : "G1 试听中 · ID \(speaker)")
                } else {
                    Button("在 G1 上试听", systemImage: "play.fill") {
                        attemptedPreview = true
                        chat.preview(text, speakerID: speaker)
                    }
                        .disabled(!audio.ready || numberError != nil || text.unicodeScalars.count > 120 ||
                                  text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !audio.ready {
                        Text(audio.connecting ? "正在连接音频…" : "连接 G1 后可试听，离线也能保存。")
                    } else if audio.volume == 0 {
                        Text("G1 已静音，请先在对话面板调高音量。").foregroundStyle(.orange)
                    } else if let volume = audio.volume {
                        Text("机身音量 \(volume)%")
                    }
                }
            }.foregroundStyle(.secondary)
            ChatEndConfirmation(audio: audio)
            if let issue = (attemptedPreview ? chat.issue : nil) ?? audio.issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private func select(_ id: UInt16?) {
        adding = false
        voice.selectedID = id
        name = selected?.name ?? ""
    }

    private func save() {
        if adding, let id {
            voice.setPreset(id: id, name: name)
            guard voice.custom.contains(where: { $0.id == id }) else { return }
            voice.selectedID = id
        }
        chat.saveVoice(voice)
        editing = false
    }
}
