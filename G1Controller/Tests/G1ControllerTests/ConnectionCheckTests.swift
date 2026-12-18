import XCTest
@testable import G1Controller

/// No test resumes a URLSession task. All responses are synthetic in-memory data.
final class ConnectionCheckTests: XCTestCase {
    private static let legacy = Data("""
        {"proc":"running","ready":true,"paused":true,"following":false,
         "recording":false,"hb_age":0.07,"hb":{"READY":true,"PAUSED":false,
         "START":false,"RECORD_RUNNING":false,"STOP":false}}
        """.utf8)

    private func state(_ edits: (inout [String: Any]) -> Void) throws -> Data {
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.legacy) as? [String: Any])
        edits(&obj)
        return try JSONSerialization.data(withJSONObject: obj)
    }

    func testRequestIsUnauthenticatedFixedGET() throws {
        for (host, expected) in [("pc2.local", "pc2.local"), ("192.0.2.12", "192.0.2.12"),
                                 ("2001:db8::12", "[2001:db8::12]")] {
            let request = try XCTUnwrap(LauncherHTTP.request(host: host))
            XCTAssertEqual(request.url?.absoluteString, "http://\(expected):8099/state")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.url?.user)
            XCTAssertNil(request.url?.password)
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-G1-Vision-Power"))
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
            XCTAssertLessThanOrEqual(request.timeoutInterval, 3)
        }
        let options = LauncherHTTP.configuration()
        XCTAssertNil(options.urlCache)
        XCTAssertNil(options.httpCookieStorage)
        XCTAssertNil(options.urlCredentialStorage)
        XCTAssertFalse(options.httpShouldSetCookies)
        XCTAssertFalse(options.waitsForConnectivity)
        XCTAssertEqual(options.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertLessThanOrEqual(options.timeoutIntervalForResource, 3)
    }

    func testMonitoringAndMalformedTargetsAreDisabled() {
        for bad in ["", " pc2", "pc2:9000", "pc2/cmd", "http://pc2", "a@pc2",
                    "pc2?c=start", "pc2#state", "300.0.0.1", "pc2\n", "../"] {
            XCTAssertNil(LauncherHTTP.request(host: bad))
            XCTAssertNil(LauncherCheck.target(host: bad, monitoring: false, connecting: false))
        }
        XCTAssertNil(LauncherCheck.target(host: "pc2", monitoring: true, connecting: false))
        XCTAssertNil(LauncherCheck.target(host: "pc2", monitoring: false, connecting: true))
        XCTAssertEqual(LauncherCheck.target(host: "pc2", monitoring: false, connecting: false), "pc2")
    }

    func testRedirectPolicyDoesNotFollowALocation() throws {
        let original = try XCTUnwrap(LauncherHTTP.request(host: "pc2.invalid"))
        let location = try XCTUnwrap(URL(string: "http://other.invalid/cmd"))
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(original.url), statusCode: 302,
                                                    httpVersion: "HTTP/1.1",
                                                    headerFields: ["Location": location.absoluteString]))
        let session = URLSession(configuration: LauncherHTTP.configuration())
        defer { session.invalidateAndCancel() }
        let suspended = session.dataTask(with: original)
        let decision = expectation(description: "No redirected request")
        LauncherHTTPPolicy().urlSession(session, task: suspended, willPerformHTTPRedirection: response,
                                         newRequest: URLRequest(url: location)) { redirected in
            XCTAssertNil(redirected)
            decision.fulfill()
        }
        wait(for: [decision], timeout: 0.2)
        XCTAssertEqual(suspended.state, .suspended)
        XCTAssertEqual(LauncherReport.interpret(status: 302, data: Self.legacy), .redirect)
    }

    func testLegacyPausedIsNotPhysicalConfirmation() {
        let result = LauncherReport.interpret(status: 200, data: Self.legacy)
        XCTAssertTrue(result.caution)
        XCTAssertTrue(result.summary.contains("未检测到新版控制桥"))
        XCTAssertTrue(result.summary.contains("部署"))
        XCTAssertTrue(result.detail.contains("已就绪"))
        XCTAssertTrue(result.detail.contains("头显跟随已暂停"))
        XCTAssertTrue(result.detail.contains("未录制"))
        XCTAssertTrue(result.detail.contains("70 ms"))
        XCTAssertFalse(result.detail.contains("持位"))
        XCTAssertFalse(result.detail.contains("已连接"))
    }

    func testStopOnlyMarkerWithoutLegacyFlag() throws {
        let payload = try state { $0["hb"] = ["MAC_STOP_ONLY": true] }
        XCTAssertFalse(LauncherReport.interpret(status: 200, data: payload).caution)
        let stale = try state { $0["hb"] = ["MAC_STOP_ONLY": true]; $0["hb_age"] = 3 }
        XCTAssertEqual(LauncherReport.interpret(status: 200, data: stale), .stale)
    }

    func testMarkerOnlyCountsInCurrentHeartbeat() throws {
        let modern = try state {
            $0["hb"] = ["G1_SUPERVISED": true, "STOP": false]
            $0["recording"] = true
            $0["following"] = true
            $0["paused"] = false
        }
        let result = LauncherReport.interpret(status: 200, data: modern)
        XCTAssertFalse(result.caution)
        XCTAssertTrue(result.summary.contains("控制桥标记"))
        XCTAssertFalse(result.summary.contains("已连接"))
        XCTAssertTrue(result.detail.contains("录制中"))
        XCTAssertTrue(result.detail.contains("跟随中"))
        for age in [2.0, 999.0] {
            let stale = try state { $0["hb_age"] = age; $0["hb"] = ["G1_SUPERVISED": true] }
            XCTAssertEqual(LauncherReport.interpret(status: 200, data: stale), .stale)
        }
        let misplaced = try state { $0["G1_SUPERVISED"] = true }
        XCTAssertEqual(LauncherReport.interpret(status: 200, data: misplaced),
                       LauncherReport.interpret(status: 200, data: Self.legacy))
        let stop = try state { $0["hb"] = ["G1_SUPERVISED": true, "STOP": true] }
        XCTAssertTrue(LauncherReport.interpret(status: 200, data: stop).summary.contains("停止"))
    }

    func testRestrictedStatusNeverImpliesOfflineOrUsesPrivateBody() {
        for code in [401, 403] {
            let result = LauncherReport.interpret(status: code, data: Self.legacy)
            XCTAssertEqual(result, .restricted)
            XCTAssertFalse(result.summary.contains("离线"))
            XCTAssertFalse(result.detail.contains("已就绪"))
        }
        let error = LauncherReport.interpret(status: 503, data: Data("private-log-detail".utf8))
        XCTAssertFalse(error.detail.contains("private-log-detail"))
    }

    func testInactiveServiceDoesNotReuseHeartbeatFlags() throws {
        for proc in ["starting", "stopped", "error"] {
            let data = try state { $0["proc"] = proc; $0["hb"] = ["G1_SUPERVISED": true] }
            let result = LauncherReport.interpret(status: 200, data: data)
            XCTAssertFalse(result.detail.contains("已就绪"))
            XCTAssertFalse(result.summary.contains("控制桥标记"))
        }
    }

    func testInvalidBodiesAreNotReportedAsReachable() throws {
        for data in [Data(), Data("{}".utf8), Data(repeating: 0x20, count: LauncherHTTP.limit + 1),
                     try state { $0["hb_age"] = -1 }, try state { $0["paused"] = 1 },
                     try state { $0["hb"] = ["G1_SUPERVISED": "yes"] },
                     try state { $0["proc"] = "unknown" }] {
            XCTAssertEqual(LauncherReport.interpret(status: 200, data: data), .invalid)
        }
    }

    @MainActor func testProbeIsIdleUntilRequestedAndDoesNotCacheSuccessOnFailure() async throws {
        let check = LauncherCheck()
        XCTAssertFalse(check.checking)
        XCTAssertNil(check.result)
        XCTAssertNil(check.completed)
        let rejected = check.start(host: "bad/path") { _ in
            XCTFail("Malformed address reached the reader")
            return (200, Self.legacy)
        }
        XCTAssertNil(rejected)
        for code in [URLError.Code.timedOut, .notConnectedToInternet, .networkConnectionLost, .userAuthenticationRequired] {
            let first = try XCTUnwrap(check.start(host: "pc2.invalid") { request in
                XCTAssertEqual(request.url?.path, "/state")
                return (200, Self.legacy)
            })
            await first.value
            XCTAssertNotNil(check.completed)
            XCTAssertTrue(check.result?.detail.contains("70 ms") == true)
            let later = try XCTUnwrap(check.start(host: "pc2.invalid") { _ in throw URLError(code) })
            XCTAssertNil(check.result)
            XCTAssertNil(check.completed)
            XCTAssertTrue(check.checking)
            XCTAssertNil(check.start(host: "pc2.invalid") { _ in
                XCTFail("A second request must not be started")
                return (200, Self.legacy)
            })
            await later.value
            XCTAssertFalse(check.checking)
            XCTAssertNotNil(check.completed)
            let expected: LauncherReport = code == .timedOut ? .timeout :
                code == .userAuthenticationRequired ? .restricted : .unavailable
            XCTAssertEqual(check.result, expected)
        }
    }

    @MainActor func testClearPreventsLateResponseFromRepopulatingState() async throws {
        let check = LauncherCheck()
        let old = try XCTUnwrap(check.start(host: "first.invalid") { _ in
            try? await Task.sleep(for: .milliseconds(30))
            return (200, Self.legacy)
        })
        check.clear()
        let latest = try XCTUnwrap(check.start(host: "second.invalid") { _ in (403, Data()) })
        await latest.value
        await old.value
        XCTAssertEqual(check.result, .restricted)
        check.clear()
        XCTAssertNil(check.result)
        XCTAssertNil(check.completed)
        XCTAssertFalse(check.checking)
    }
}
