import XCTest
@testable import G1Controller

/// Synthetic messages, responses and SSE frames only. No sockets or credentials.
final class ChatAPITests: XCTestCase {
    private let dummy = String(repeating: "X", count: 32)
    private let history = [ChatTurn(user: "第一问", assistant: "第一答"), ChatTurn(user: "第二问", assistant: "第二答")]

    private func body(_ settings: ChatSettings) throws -> [String: Any] {
        let request = try ChatAPI.request(to: " 请前进 ", history: history, settings: settings, apiKey: dummy)
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(dummy))
        XCTAssertEqual(request.url?.absoluteString, "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + dummy)
        XCTAssertEqual(request.timeoutInterval, TimeInterval(settings.timeout))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPlainChatKeepsOnlyCompleteRecentPairsAndHasNoControlFields() throws {
        var settings = ChatSettings()
        settings.historyTurns = 1
        settings.systemPrompt = "提示"
        let payload = try body(settings)
        XCTAssertEqual(Set(payload.keys), ["model", "messages", "stream", "thinking", "temperature", "max_tokens"])
        XCTAssertEqual(payload["messages"] as? [[String: String]], [
            ["role": "system", "content": "提示"],
            ["role": "user", "content": "第二问"],
            ["role": "assistant", "content": "第二答"],
            ["role": "user", "content": "请前进"]
        ])
        settings.historyTurns = 0
        settings.systemPrompt = ""
        XCTAssertEqual(try body(settings)["messages"] as? [[String: String]], [["role": "user", "content": "请前进"]])
        XCTAssertEqual(try JSONDecoder().decode(ChatSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testSamplingOnlyWhereTheModelAcceptsIt() throws {
        var settings = ChatSettings()
        settings.topP = 0.4
        XCTAssertNil(try body(settings)["top_p"])
        settings.thinking = true
        settings.reasoningEffort = "max"
        let flash = try body(settings)
        XCTAssertEqual(flash["thinking"] as? [String: String], ["type": "enabled"])
        XCTAssertEqual(flash["reasoning_effort"] as? String, "max")
        XCTAssertEqual(flash["top_p"] as? Double, 0.95)
        XCTAssertNil(flash["temperature"])
        settings.model = "deepseek-v4-pro"
        XCTAssertNil(try body(settings)["top_p"])
        settings.thinking = false
        let pro = try body(settings)
        XCTAssertEqual(pro["top_p"] as? Double, 0.4)
        XCTAssertEqual(pro["temperature"] as? Double, settings.temperature)
        XCTAssertNil(pro["reasoning_effort"])
    }

    func testAdvancedPreferencesAndBounds() throws {
        var settings = ChatSettings()
        settings.stop = "第一条\r\n\n第二条"
        settings.jsonOutput = true
        settings.strictSafety = true
        settings.stream = false
        settings.timeout = 30
        settings.maxTokens = 393216
        let payload = try body(settings)
        XCTAssertEqual(payload["stop"] as? [String], ["第一条", "第二条"])
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertEqual(payload["response_format"] as? [String: String], ["type": "json_object"])
        XCTAssertEqual(payload["safety_check"] as? [String: String], ["level": "high"])
        XCTAssertEqual(payload["max_tokens"] as? Int, 393216)
        XCTAssertTrue((payload["messages"] as? [[String: String]])?.first?["content"]?.contains("JSON") == true)

        settings.stop = String(repeating: "句", count: 171)
        XCTAssertThrowsError(try settings.validate())
        settings.stop = String(repeating: "abc\n", count: 17)
        XCTAssertThrowsError(try settings.validate())
        settings.stop = ""
        settings.historyTurns = -1
        XCTAssertThrowsError(try settings.validate())
        settings.historyTurns = 1
        settings.maxTokens += 1
        XCTAssertThrowsError(try settings.validate())
        settings.maxTokens = 1
        settings.temperature = .nan
        XCTAssertThrowsError(try settings.validate())
        settings.temperature = 0.8
        settings.model = "unlisted"
        XCTAssertThrowsError(try settings.validate())
    }

    func testCredentialsInputAndHTTPFailures() throws {
        for key in ["", " ", dummy + "\nother", dummy + "注"] {
            XCTAssertThrowsError(try ChatAPI.request(to: "你好", history: [], settings: .init(), apiKey: key)) {
                XCTAssertFalse($0.localizedDescription.contains(self.dummy))
            }
        }
        XCTAssertThrowsError(try ChatAPI.request(to: " \n", history: [], settings: .init(), apiKey: dummy))
        for code in [302, 400, 401, 402, 403, 422, 429, 503] {
            let response = try XCTUnwrap(HTTPURLResponse(url: ChatAPI.endpoint, statusCode: code,
                                                        httpVersion: nil, headerFields: ["Location": dummy]))
            XCTAssertThrowsError(try ChatAPI.check(response)) {
                XCTAssertFalse($0.localizedDescription.contains(self.dummy))
            }
        }
        let other = try XCTUnwrap(URL(string: "https://example.invalid/chat/completions"))
        let wrongHost = try XCTUnwrap(HTTPURLResponse(url: other, statusCode: 200, httpVersion: nil, headerFields: nil))
        XCTAssertThrowsError(try ChatAPI.check(wrongHost))
    }

    func testNonstreamingRequiresCompletedVisibleText() throws {
        let body = #"{"choices":[{"message":{"reasoning_content":"hidden","content":"你好"},"finish_reason":"stop"}]}"#
        XCTAssertEqual(try ChatAPI.readReply(Data(body.utf8)), "你好")
        for invalid in [body.replacingOccurrences(of: "你好", with: "  "),
                        body.replacingOccurrences(of: "stop", with: "length"),
                        body.replacingOccurrences(of: "stop", with: "tool_calls"),
                        #"{"error":{"message":"private"}}"#] {
            XCTAssertThrowsError(try ChatAPI.readReply(Data(invalid.utf8))) {
                XCTAssertFalse($0.localizedDescription.contains("private"))
            }
        }
    }

    private static func stream(_ lines: [String]) -> AsyncStream<String> {
        AsyncStream { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
    }

    @MainActor func testStreamingSkipsReasoningAndKeepalives() async throws {
        let lines = Self.stream([
            ": keep-alive", "",
            #"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_content":"hidden"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"你好"}}]}"#,
            #"data: {"choices":[{"delta":{"content":" G1"}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"total_tokens":22}}"#,
            "data: [DONE]"
        ])
        var visible = [String]()
        let result = try await ChatAPI.readStream(lines) { visible.append($0) }
        XCTAssertEqual(visible, ["你好", " G1"])
        XCTAssertEqual(result, "你好 G1")
    }

    @MainActor func testTrailingUsageIsMetadataOnlyAndStillRequiresCompletion() async throws {
        let last = #"data: {"choices":[{"delta":{"content":"回答"},"finish_reason":"stop"}]}"#
        let usage = #"data: {"choices":[],"usage":{"total_tokens":12}}"#
        let done = "data: [DONE]"
        var metadata = ChatDetails()
        let result = try await ChatAPI.readStream(Self.stream([last, usage, done]), onDetails: { metadata = $0 }) { _ in }
        XCTAssertEqual(result, "回答")
        XCTAssertEqual(metadata.totalTokens, 12)
        for invalid in [[usage, last, done], [last, usage], [last, usage, last, done], [last, usage, usage, done]] {
            do {
                _ = try await ChatAPI.readStream(Self.stream(invalid)) { _ in }
                XCTFail("Unexpected completion")
            } catch {}
        }
    }

    func testPartialOrFailedStreamsCannotTriggerPlayback() async {
        let first = #"data: {"choices":[{"delta":{"content":"部分内容"}}]}"#
        let stop = #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#
        for lines in [[first], [first, stop], [first, "data: [DONE]"], [first, "data: invalid"],
                      [first, stop.replacingOccurrences(of: "stop", with: "length"), "data: [DONE]"],
                      [first, stop.replacingOccurrences(of: "stop", with: "content_filter"), "data: [DONE]"],
                      [first, #"data: {"error":{"message":"private"}}"#]] {
            do {
                _ = try await ChatAPI.readStream(Self.stream(lines)) { _ in }
                XCTFail("A partial answer must not be accepted.")
            } catch { XCTAssertFalse(error.localizedDescription.contains("private")) }
        }
    }

    func testCancelledStreamDiscardsBufferedText() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let text = #"data: {"choices":[{"delta":{"content":"已经取消"},"finish_reason":"stop"}]}"#
            return try await ChatAPI.readStream(Self.stream([text, "data: [DONE]"])) { _ in XCTFail("Late text") }
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled reply must not complete.")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testOptionalDetailsPreferencesAndCompatibility() throws {
        var settings = ChatSettings()
        settings.userID = "team_42"
        settings.title = true
        settings.showUsage = true
        settings.logprobs = true
        settings.topLogprobs = 20
        let payload = try body(settings)
        XCTAssertEqual(payload["user_id"] as? String, "team_42")
        XCTAssertEqual(payload["top_logprobs"] as? Int, 20)
        XCTAssertEqual(payload["logprobs"] as? Bool, true)
        XCTAssertEqual(payload["stream_options"] as? [String: Bool], ["include_usage": true])
        XCTAssertNil(payload["title"])
        let first = try ChatAPI.request(to: "你好", history: [], settings: settings, apiKey: dummy)
        let firstBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(first.httpBody)) as? [String: Any])
        XCTAssertEqual(firstBody["title"] as? [String: Bool], ["enabled": true])

        settings.stream = false
        settings.logprobs = false
        XCTAssertNil(try body(settings)["stream_options"])
        XCTAssertNil(try body(settings)["top_logprobs"])
        settings.topLogprobs = 21
        XCTAssertThrowsError(try settings.validate())
        settings.topLogprobs = 0
        settings.userID = String(repeating: "号", count: 171)
        XCTAssertThrowsError(try settings.validate())
    }

    func testWebToolsAreServerOnlyAndMutuallyExclusiveWithJSONAndLogprobs() throws {
        var settings = ChatSettings()
        settings.jsonOutput = true
        settings.logprobs = true
        settings.topLogprobs = 2
        settings.webSearch = true
        settings.readURLs = true
        XCTAssertTrue(settings.usesWeb)
        let web = try body(settings)
        XCTAssertEqual(web["tools"] as? [[String: String]], [["type": "deepseek_web_search"], ["type": "deepseek_read_url"]])
        XCTAssertNil(web["logprobs"])
        XCTAssertNil(web["top_logprobs"])
        XCTAssertNil(web["response_format"])
        let messages = try XCTUnwrap(web["messages"] as? [[String: String]])
        XCTAssertFalse(messages[0]["content"]?.contains("JSON") == true)
        settings.webSearch = false
        XCTAssertEqual(try body(settings)["tools"] as? [[String: String]], [["type": "deepseek_read_url"]])
        settings.model = "deepseek-v4-pro"
        XCTAssertFalse(settings.usesWeb)
        XCTAssertNil(try body(settings)["tools"])
        XCTAssertEqual(try body(settings)["top_logprobs"] as? Int, 2)
    }

    func testNonstreamingWebContextIsOpaqueAndOnlyReplayedForWebConversations() throws {
        let data = Data(#"""
        {"choices":[{"finish_reason":"stop","message":{
            "content":"回答","title":"主题","reasoning_content":"hidden",
            "server_tool_calls":[{"index":0,"calls":[{"type":"deepseek_read_url","kind":"read_link","signature":"opaque"}]}],
            "annotations":[{"url_citation":{"url":"https://example.org/news"}},
                {"url_citation":{"url":"https://example.org/news"}},{"url_citation":{"url":"file:///tmp/sample"}}]
        }}],"usage":{"total_tokens":123}}
        """#.utf8)
        var details = ChatDetails()
        let answer = try ChatAPI.readReply(data, details: &details)
        XCTAssertEqual(answer, "回答")
        XCTAssertEqual(details.title, "主题")
        XCTAssertEqual(details.totalTokens, 123)
        XCTAssertEqual(details.citations, ["https://example.org/news"])
        let turn = ChatTurn(user: "网页", assistant: answer, details: details)
        var settings = ChatSettings()
        for enable in [false, true] {
            settings.readURLs = enable
            let req = try ChatAPI.request(to: "然后呢", history: [turn], settings: settings, apiKey: dummy)
            let json = String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self)
            XCTAssertEqual(json.contains("opaque"), enable)
            XCTAssertEqual(json.contains("server_tool_calls"), enable)
            XCTAssertFalse(json.contains("hidden"))
        }
    }

    @MainActor func testStreamAggregatesOnlyContentProbabilitiesAndFinalMetadata() async throws {
        let events = Self.stream([
            #"data: {"choices":[{"delta":{"reasoning_content":"hidden"},"logprobs":{"reasoning_content":[{"logprob":-3}]}}]}"#,
            #"data: {"choices":[{"delta":{"content":"你"},"logprobs":{"content":[{"logprob":-0.1,"top_logprobs":[{"logprob":-0.1}]}]}}]}"#,
            #"data: {"choices":[{"delta":{"content":"好"},"logprobs":{"content":[{"logprob":-0.3},{"logprob":-9999}]}}]}"#,
            #"data: {"choices":[{"delta":{"title":"问候"},"finish_reason":"stop"}],"usage":{"total_tokens":31}}"#,
            "data: [DONE]"
        ])
        var metadata = ChatDetails()
        let answer = try await ChatAPI.readStream(events, onDetails: { metadata = $0 }) { _ in }
        XCTAssertEqual(answer, "你好")
        XCTAssertEqual(metadata.title, "问候")
        XCTAssertEqual(metadata.totalTokens, 31)
        XCTAssertEqual(try XCTUnwrap(metadata.meanLogprob), -0.2, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(metadata.meanTopMass), exp(-0.1), accuracy: 1e-7)
    }

    @MainActor func testServerToolProgressIsNotSpoken() async throws {
        let events = Self.stream([
            #"data: {"choices":[{"delta":{},"server_tool_event":{"type":"call_started"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"已检索"}}]}"#,
            #"data: {"choices":[{"delta":{"server_tool_calls":[{"calls":[{"type":"deepseek_web_search"}]}],"annotations":[{"url_citation":{"url":"https://example.org"}}]},"finish_reason":"stop"}]}"#,
            "data: [DONE]"
        ])
        var metadata = ChatDetails()
        var visible = [String]()
        let answer = try await ChatAPI.readStream(events, onDetails: { metadata = $0 }) { visible.append($0) }
        XCTAssertEqual(answer, "已检索")
        XCTAssertEqual(visible, ["已检索"])
        XCTAssertEqual(metadata.citations, ["https://example.org"])
    }
}
