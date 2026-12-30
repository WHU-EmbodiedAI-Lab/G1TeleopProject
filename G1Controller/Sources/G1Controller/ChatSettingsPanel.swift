import SwiftUI

/// Edits stay local until Save. An existing credential is never put back into a text field.
struct ChatSettingsPanel: View {
    @ObservedObject var chat: ChatModel
    @Binding var editing: Bool
    @State private var api = ChatSettings()
    @State private var key = ""
    @State private var removeKey = false
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("DeepSeek 对话设置").font(.headline)
                Spacer()
                Button("恢复默认参数") { api = ChatSettings() }
                Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
            }.padding(.horizontal, 18).padding(.vertical, 12)
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).padding(.bottom, 8)
            }
            Divider()
            Form {
                Section("账户") {
                    LabeledContent("官方接口", value: ChatAPI.endpoint.absoluteString)
                    SecureField("API Key", text: $key, prompt: Text(chat.hasKey ? "已存入钥匙串，留空保留" : "粘贴密钥"))
                        .disabled(removeKey)
                    if chat.hasKey {
                        Toggle("保存时删除已存的 API Key", isOn: $removeKey)
                    }
                    Text("密钥存入本机钥匙串。消息通过 HTTPS 发往 DeepSeek，当前对话记录仅保存在内存中。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("模型与采样") {
                    Picker("模型", selection: $api.model) {
                        ForEach(ChatSettings.models, id: \.self) { Text($0).tag($0) }
                    }
                    Toggle("思考模式", isOn: $api.thinking)
                    if api.thinking {
                        Picker("推理强度", selection: $api.reasoningEffort) {
                            ForEach(ChatSettings.efforts, id: \.self) { Text($0).tag($0) }
                        }
                    } else {
                        parameter("温度", value: $api.temperature, range: 0...2, step: 0.05)
                    }
                    if let range = api.topPRange {
                        parameter("Top P", value: $api.topP, range: range, step: 0.01)
                    }
                    Text("仅显示当前模型与思考模式支持的采样参数。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("上下文与输出") {
                    VStack(alignment: .leading) {
                        Text("系统提示词")
                        TextEditor(text: $api.systemPrompt).frame(minHeight: 72).font(.body)
                    }
                    TextField("最大回复长度（1–393216 tokens）", value: $api.maxTokens, format: .number.grouping(.never))
                    Stepper("保留最近 \(api.historyTurns) 轮对话", value: $api.historyTurns, in: 0...50)
                    TextField("请求超时（5–1800 秒）", value: $api.timeout, format: .number.grouping(.never))
                    Toggle("流式显示回复", isOn: $api.stream)
                    Toggle("显示 Token 用量", isOn: $api.showUsage)
                    Toggle("首轮生成对话标题", isOn: $api.title)
                    if !api.usesWeb { Toggle("仅输出 JSON 对象", isOn: $api.jsonOutput) }
                    Toggle("高等级内容安全检查", isOn: $api.strictSafety)
                    VStack(alignment: .leading) {
                        Text("停止序列（可选，每行一条，最多 16 条）")
                        TextEditor(text: $api.stop).frame(minHeight: 50).font(.body)
                    }
                }
                advanced
            }.formStyle(.grouped)
        }
        .disabled(saving)
        .onAppear { api = chat.preferences.api }
        .onChange(of: api.topPRange, initial: true) { _, range in
            if let range { api.topP = max(api.topP, range.lowerBound) }
        }
    }

    @ViewBuilder private var advanced: some View {
        if api.model == "deepseek-flash" {
            Section("DeepSeek 网络工具") {
                Toggle("联网搜索", isOn: $api.webSearch)
                Toggle("读取网页链接", isOn: $api.readURLs)
                    .disabled(api.thinking && api.webSearch)
                Text("由 DeepSeek 访问公开网页，可能额外计费。启用后暂停 JSON 格式与概率统计。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        Section("高级参数") {
            TextField("用户标识（可选）", text: $api.userID, prompt: Text("避免填写个人信息"))
            if !api.usesWeb {
                Toggle("统计输出 Token 的对数概率", isOn: $api.logprobs)
                if api.logprobs {
                    Stepper("候选 Token 数量  \(api.topLogprobs)", value: $api.topLogprobs, in: 0...20)
                    Text("显示平均对数概率和候选概率覆盖率。两项指标都不能衡量答案是否正确。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func parameter(_ name: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        HStack {
            Slider(value: value, in: range, step: step) { Text(name) }
            Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                .monospacedDigit().frame(width: 45, alignment: .trailing)
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await chat.save(api, newKey: key, removeKey: removeKey)
                key = ""
                editing = false
            } catch { issue = error.localizedDescription }
        }
    }
}
