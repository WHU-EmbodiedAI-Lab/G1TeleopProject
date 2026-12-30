import Foundation

/// Only these non-credential preferences may be saved in UserDefaults.
struct ChatSettings: Codable, Equatable, Sendable {
    static let models = ["deepseek-flash", "deepseek-v4-pro"]
    static let efforts = ["low", "high", "max"]
    var model = "deepseek-flash"
    var thinking = false
    var reasoningEffort = "high"
    var temperature = 0.7
    var topP = 1.0
    var maxTokens = 2048
    var historyTurns = 6
    var timeout = 90
    var systemPrompt = "你是 G1 的对话助手。请用自然、简短、适合朗读的中文回答。你只能对话，不能控制机器人或确认动作已执行。"
    var stream = true
    var stop = ""
    var jsonOutput = false
    var strictSafety = false
    var userID = ""
    var title = false
    var showUsage = false
    var logprobs = false
    var topLogprobs = 0
    var webSearch = false
    var readURLs = false

    var usesWeb: Bool { model == "deepseek-flash" && (webSearch || readURLs) }

    // https://api-docs.deepseek.com/guides/thinking_mode/
    var topPRange: ClosedRange<Double>? {
        switch (model, thinking) {
        case ("deepseek-flash", true): return 0.95...1
        case ("deepseek-v4-pro", false): return 0.01...1
        default: return nil
        }
    }

    fileprivate var stops: [String] { stop.split(whereSeparator: \.isNewline).map(String.init) }

    func validate() throws {
        guard Self.models.contains(model), Self.efforts.contains(reasoningEffort),
              (0...2).contains(temperature), (0.01...1).contains(topP),
              (1...393216).contains(maxTokens), (0...50).contains(historyTurns),
              (5...1800).contains(timeout) else { throw ChatFailure.settings }
        guard userID.utf8.count <= 512 else { throw ChatFailure.userID }
        guard (0...20).contains(topLogprobs) else { throw ChatFailure.logprobs }
        guard stops.count <= 16, stops.allSatisfy({ $0.utf8.count <= 512 }) else { throw ChatFailure.stops }
    }
}

struct ChatTurn: Equatable, Sendable {
    let user: String
    let assistant: String
    var details = ChatDetails()
}

struct ChatDetails: Equatable, Sendable {
    var title: String?
    var totalTokens: Int?
    var meanLogprob: Double?
    var meanTopMass: Double?
    var citations: [String] = []
    // Opaque web context is held in memory, never displayed, spoken or persisted.
    fileprivate var webContext: Data?
}

private enum ChatFailure: LocalizedError {
    case key, settings, stops, userID, logprobs, empty, invalid, truncated, filtered, timedOut, network, http(Int)

    var errorDescription: String? {
        switch self {
        case .key: return "请在对话设置中填写有效的 DeepSeek API Key。"
        case .settings: return "请检查模型、采样参数、回复长度、历史轮数和超时设置。"
        case .stops: return "停止序列最多 16 行，每行不超过 512 个 UTF-8 字节。"
        case .userID: return "用户标识不应超过 512 个 UTF-8 字节。"
        case .logprobs: return "候选词元数量应在 0 到 20 之间。"
        case .empty: return "请输入对话内容。"
        case .invalid: return "未收到完整的 DeepSeek 文本回复，请重试。"
        case .truncated: return "已达到长度上限，请增加最大回复长度或减少历史轮数。"
        case .filtered: return "DeepSeek 未通过内容审核，请调整对话内容。"
        case .timedOut: return "DeepSeek 请求超时，请检查网络或增加超时时间。"
        case .network: return "连接 DeepSeek 失败，请检查网络。"
        case .http(300...399): return "已拒绝 DeepSeek 的重定向请求。"
        case .http(401), .http(403): return "DeepSeek 拒绝访问，请检查 API Key 和权限。"
        case .http(402): return "DeepSeek 账户余额不足。"
        case .http(429): return "DeepSeek 请求过于频繁，请稍后重试。"
        case .http(400), .http(422): return "DeepSeek 拒绝请求，请检查参数和上下文长度。"
        case .http(let code): return "DeepSeek 服务返回 HTTP \(code)，请稍后重试。"
        }
    }
}

/// Chat uses its own credential and has no access to local tools or PC2 control sessions.
enum ChatAPI {
    typealias Delta = @MainActor @Sendable (String) -> Void
    typealias Details = @MainActor @Sendable (ChatDetails) -> Void
    static let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!

    static func request(to text: String, history: [ChatTurn], settings: ChatSettings, apiKey: String) throws -> URLRequest {
        try settings.validate()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...512).contains(key.utf8.count),
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ChatFailure.key }
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw ChatFailure.empty }
        var messages = [[String: Any]]()
        var prompt = settings.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.jsonOutput && !settings.usesWeb { prompt += "\n请仅输出合法的 JSON 对象。" }
        if !prompt.isEmpty { messages.append(["role": "system", "content": prompt]) }
        for turn in history.suffix(settings.historyTurns) {
            messages.append(["role": "user", "content": turn.user])
            var assistant: [String: Any] = ["role": "assistant", "content": turn.assistant]
            if settings.usesWeb, let context = turn.details.webContext {
                assistant["server_tool_calls"] = try JSONSerialization.jsonObject(with: context)
            }
            messages.append(assistant)
        }
        messages.append(["role": "user", "content": question])
        var body: [String: Any] = [
            "model": settings.model, "messages": messages, "max_tokens": settings.maxTokens,
            "stream": settings.stream, "thinking": ["type": settings.thinking ? "enabled" : "disabled"]
        ]
        if settings.thinking { body["reasoning_effort"] = settings.reasoningEffort }
        else { body["temperature"] = settings.temperature }
        if let range = settings.topPRange { body["top_p"] = max(settings.topP, range.lowerBound) }
        if !settings.stops.isEmpty { body["stop"] = settings.stops }
        if !settings.userID.isEmpty { body["user_id"] = settings.userID }
        if settings.title && history.isEmpty { body["title"] = ["enabled": true] }
        if settings.stream && settings.showUsage { body["stream_options"] = ["include_usage": true] }

        // The service executes these tools. It rejects JSON output or logprobs with web tools.
        // https://api-docs.deepseek.com/guides/web_tools/
        if settings.usesWeb {
            var tools = [[String: String]]()
            if settings.webSearch { tools.append(["type": "deepseek_web_search"]) }
            if settings.readURLs { tools.append(["type": "deepseek_read_url"]) }
            body["tools"] = tools
        } else {
            if settings.jsonOutput { body["response_format"] = ["type": "json_object"] }
            if settings.logprobs {
                body["logprobs"] = true
                body["top_logprobs"] = settings.topLogprobs
            }
        }
        if settings.strictSafety { body["safety_check"] = ["level": "high"] }

        var request = URLRequest(url: endpoint, timeoutInterval: TimeInterval(settings.timeout))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(settings.stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func reply(to text: String, history: [ChatTurn], settings: ChatSettings, apiKey: String,
                      onDelta: @escaping Delta) async throws -> String {
        try await reply(to: text, history: history, settings: settings, apiKey: apiKey,
                        onDetails: { _ in }, onDelta: onDelta)
    }

    static func reply(to text: String, history: [ChatTurn], settings: ChatSettings, apiKey: String,
                      onDetails: @escaping Details, onDelta: @escaping Delta) async throws -> String {
        try Task.checkCancellation()
        let request = try request(to: text, history: history, settings: settings, apiKey: apiKey)
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let publish: Details = { details in
                    guard !Task.isCancelled else { return }
                    var visible = details
                    if !settings.showUsage { visible.totalTokens = nil }
                    onDetails(visible)
                }
                if settings.stream {
                    let (bytes, response) = try await session.bytes(for: request)
                    try check(response)
                    return try await readStream(bytes.lines, onDetails: publish, onDelta: onDelta)
                }
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                try check(response)
                var details = ChatDetails()
                let answer = try readReply(data, details: &details)
                await publish(details)
                try Task.checkCancellation()
                return answer
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch {
            // Do not expose raw HTTP bodies or networking error metadata to the UI or logs.
            try Task.checkCancellation()
            if let failure = error as? ChatFailure { throw failure }
            if (error as? URLError)?.code == .timedOut { throw ChatFailure.timedOut }
            throw ChatFailure.network
        }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw ChatFailure.invalid }
        guard http.statusCode == 200 else { throw ChatFailure.http(http.statusCode) }
    }

    // Accumulate metadata separately from display text. Server tools can include opaque
    // signed fields, so preserve their complete dictionaries instead of rebuilding them.
    private struct Response {
        typealias Object = [String: Any]
        var details = ChatDetails()
        var finished = false
        var tokenCount = 0
        var massCount = 0

        mutating func consume(_ data: Data, stream: Bool) throws -> String {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? Object,
                  object["error"] == nil, let choices = object["choices"] as? [Object] else { throw ChatFailure.invalid }
            // An optional final usage-only event carries no text to speak.
            if stream, finished, choices.isEmpty, details.totalTokens == nil,
               let usage = object["usage"] as? Object, let count = usage["total_tokens"] as? Int, count >= 0 {
                details.totalTokens = count
                return ""
            }
            guard !finished, choices.count == 1, let choice = choices.first else { throw ChatFailure.invalid }
            switch choice["finish_reason"] as? String {
            case nil: break
            case "stop": finished = true
            case "length": throw ChatFailure.truncated
            case "content_filter": throw ChatFailure.filtered
            default: throw ChatFailure.invalid
            }
            guard let message = choice[stream ? "delta" : "message"] as? Object else {
                if stream && !finished && choice["server_tool_event"] != nil { return "" }
                throw ChatFailure.invalid
            }
            if let usage = object["usage"] as? Object { details.totalTokens = usage["total_tokens"] as? Int }
            if let title = message["title"] as? String { details.title = title }
            if let logprobs = choice["logprobs"] as? Object, let tokens = logprobs["content"] as? [Object] {
                for item in tokens {
                    // DeepSeek uses -9999 as a sentinel when the chosen token is outside the top 20.
                    if let value = item["logprob"] as? Double, value > -9999, value <= 0 {
                        tokenCount += 1
                        let mean = details.meanLogprob ?? 0
                        details.meanLogprob = mean + (value - mean) / Double(tokenCount)
                    }
                    if let top = item["top_logprobs"] as? [Object], !top.isEmpty {
                        let mass = top.compactMap { $0["logprob"] as? Double }.reduce(0) { $0 + exp($1) }
                        massCount += 1
                        let mean = details.meanTopMass ?? 0
                        details.meanTopMass = mean + (min(1, mass) - mean) / Double(massCount)
                    }
                }
            }
            if let annotations = message["annotations"] as? [Object] {
                for annotation in annotations {
                    guard let citation = annotation["url_citation"] as? Object,
                          let text = citation["url"] as? String, let url = URL(string: text),
                          ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil,
                          url.user == nil, url.password == nil, !details.citations.contains(text) else { continue }
                    details.citations.append(text)
                }
            }
            if let steps = message["server_tool_calls"] as? [Object], !steps.isEmpty {
                for step in steps {
                    guard let calls = step["calls"] as? [Object], calls.allSatisfy({
                        ["deepseek_web_search", "deepseek_read_url"].contains($0["type"] as? String)
                    }) else { throw ChatFailure.invalid }
                }
                details.webContext = try JSONSerialization.data(withJSONObject: steps)
            }
            // Only visible content goes into deltas and speech.
            return message["content"] as? String ?? ""
        }
    }

    static func readReply(_ data: Data) throws -> String {
        var details = ChatDetails()
        return try readReply(data, details: &details)
    }

    static func readReply(_ data: Data, details: inout ChatDetails) throws -> String {
        var response = Response()
        let text = try response.consume(data, stream: false)
        guard response.finished, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ChatFailure.invalid }
        details = response.details
        return text
    }

    static func readStream<Lines: AsyncSequence>(_ lines: Lines, onDetails: Details = { _ in },
                                                 onDelta: Delta) async throws -> String
        where Lines.Element == String {
        var answer = ""
        var response = Response()
        for try await line in lines {
            try Task.checkCancellation()
            if line.isEmpty || line.hasPrefix(":") { continue } // SSE keepalive
            guard line.hasPrefix("data:") else { throw ChatFailure.invalid }
            let data = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            if data == "[DONE]" {
                guard response.finished, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw ChatFailure.invalid }
                await onDetails(response.details)
                try Task.checkCancellation()
                return answer
            }
            let text = try response.consume(Data(data.utf8), stream: true)
            if !text.isEmpty {
                answer += text
                await onDelta(text)
            }
        }
        // A broken stream must never trigger speech playback of a partial answer.
        try Task.checkCancellation()
        throw ChatFailure.invalid
    }
}
