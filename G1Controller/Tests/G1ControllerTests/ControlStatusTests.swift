import XCTest
@testable import G1Controller

final class ControlStatusTests: XCTestCase {
    private func message(_ s: Snapshot) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(s)) as? [String: Any])
    }

    private func decode(_ body: [String: Any]) throws -> Snapshot {
        try Snapshot.decode(JSONSerialization.data(withJSONObject: body))
    }

    func testOptionalRuntimeFieldsAndLegacyBridge() throws {
        var wire = try message(.preview)
        for key in ["returning", "hold_error_rad", "runtime_ready", "supervision_required", "vision_independent", "mac_stop_only"] { wire.removeValue(forKey: key) }
        let old = try decode(wire)
        XCTAssertNil(old.returning)
        XCTAssertNil(old.holdErrorRad)
        XCTAssertNil(old.runtimeReady)
        XCTAssertNil(old.visionIndependent)
        XCTAssertNil(old.macStopOnly)
        XCTAssertNil(old.supervisionRequired)
        wire["vision_independent"] = true
        wire["mac_stop_only"] = true
        wire["returning"] = false
        wire["hold_error_rad"] = 0.012
        wire["runtime_ready"] = false
        let current = try decode(wire)
        XCTAssertEqual(current.returning, false)
        XCTAssertEqual(current.holdErrorRad, 0.012)
        XCTAssertEqual(current.runtimeReady, false)
        XCTAssertEqual(current.visionIndependent, true)
        XCTAssertEqual(current.macStopOnly, true)
        wire["vision_independent"] = "true"
        XCTAssertThrowsError(try decode(wire))
        wire["vision_independent"] = false
        XCTAssertFalse(try decode(wire).independentVision)
        wire["hold_error_rad"] = NSNull()
        XCTAssertNil(try decode(wire).holdErrorRad)
        wire["hold_error_rad"] = -0.1
        XCTAssertThrowsError(try decode(wire))
    }

    func testOptionalAvailabilityAndRecoveryFields() throws {
        var body = try message(.preview)
        let old = try decode(body)
        XCTAssertNil(old.apiAvailable)
        XCTAssertNil(old.canResume)
        body["api_available"] = true
        body["can_resume"] = false
        let modern = try decode(body)
        XCTAssertEqual(modern.apiAvailable, true)
        XCTAssertEqual(modern.canResume, false)
        XCTAssertFalse(modern.apiOnline)
        body["api_available"] = false
        body["can_resume"] = true
        XCTAssertEqual(try decode(body).canResume, true)
        body["can_resume"] = "true"
        XCTAssertThrowsError(try decode(body))
    }

    func testOnlyConfirmedOrdinaryStopSuggestsHeadsetRecovery() {
        var s = Snapshot.preview
        s.locked = true
        s.mode = .stopped
        s.reason = "mac_stop"
        XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        s.canResume = false
        XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        s.canResume = true
        XCTAssertTrue(s.authorityHint.contains("Vision Pro 点「恢复待命」"))
        s.fatal = true
        XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        s.fatal = false
        for reason in ["maintenance_lock", "writer_failed", "arm_feedback_expired", "tracking_lost"] {
            s.reason = reason
            XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        }
        s.reason = "vision_resume"
        s.mode = .vision
        s.locked = false
        s.canResume = false
        XCTAssertTrue(s.authorityHint.contains("已恢复待命"))
        XCTAssertFalse(s.visionFollowing)
    }

    func testHeadsetStopIsDistinctFromMacStopAndPhysicalHold() throws {
        var s = Snapshot.preview
        s.reason = "vision_stop_emergency"
        XCTAssertNil(s.stopAcknowledgement)
        s.mode = .stopped
        s.locked = true
        s.holdConfirmed = false
        XCTAssertTrue(try XCTUnwrap(s.stopAcknowledgement).contains("Vision Pro"))
        XCTAssertTrue(s.authorityHint.contains("来自 Vision Pro"))
        XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        XCTAssertEqual(s.armActivity, "等待持位反馈")
        s.holdConfirmed = true
        s.canResume = true
        XCTAssertTrue(s.authorityHint.contains("恢复待命"))
        s.restartPending = true
        XCTAssertFalse(s.authorityHint.contains("恢复待命"))
        s.reason = "mac_stop"
        XCTAssertTrue(try XCTUnwrap(s.stopAcknowledgement).contains("来自 Mac"))
        s.reason = "writer_failed"
        XCTAssertNil(s.stopAcknowledgement)
    }

    func testReturnTargetAndCompletionUseReportedHomeSource() throws {
        var wire = try message(.preview)
        wire["returning"] = true
        wire["reason"] = "vision_return"
        XCTAssertFalse(try decode(wire).authorityHint.contains("开机"))
        wire["home_custom"] = false
        XCTAssertTrue(try decode(wire).authorityHint.contains("首次启用前"))
        wire["home_custom"] = true
        var s = try decode(wire)
        XCTAssertTrue(s.armActivity.contains("自定义"))
        XCTAssertTrue(s.authorityHint.contains("自定义"))
        s.returning = false
        s.reason = "vision_home"
        s.holdConfirmed = false
        XCTAssertFalse(s.authorityHint.contains("已回到"))
        s.holdConfirmed = true
        XCTAssertEqual(s.authorityHint, "已回到自定义回位姿态。")
        for reason in ["return_timeout", "vision_return_rejected", "vision_return_unsettled", "vision_return_cancelled"] {
            s.reason = reason
            XCTAssertTrue(s.authorityHint.contains("回位"))
            XCTAssertFalse(s.authorityHint.contains("已回到"))
        }
        wire["home_custom"] = "true"
        XCTAssertThrowsError(try decode(wire))
    }

    func testPauseLostTrackingAndReturnStillReportHoldFeedback() {
        var s = Snapshot.preview
        s.visionOnline = false
        for reason in ["vision_stop", "tracking_lost", "vision_timeout", "vision_home"] {
            s.reason = reason
            XCTAssertEqual(s.armActivity, "双臂持位已确认")
            XCTAssertFalse(s.authorityHint.contains("授权"))
        }
        s.holdConfirmed = false
        XCTAssertEqual(s.armActivity, "等待持位反馈")
        XCTAssertFalse(s.authorityHint.contains("已回到"))
        s.visionOnline = true
        s.visionFollowing = true
        s.reason = "vision_target"
        XCTAssertEqual(s.armActivity, "正在跟随 Vision Pro")
    }

    func testLegacyAPITelemetryWithoutAPIActions() {
        var s = Snapshot.preview
        s.mode = .api
        s.apiOnline = true
        s.reason = "api_target"
        XCTAssertEqual(s.armActivity, "正在接收 API 目标")
        s.apiOnline = false
        s.reason = "api_timeout"
        s.holdConfirmed = false
        XCTAssertEqual(s.armActivity, "等待持位反馈")
        XCTAssertTrue(s.authorityHint.contains("超时"))
        s.holdConfirmed = true
        XCTAssertEqual(s.armActivity, "双臂持位已确认")
        s.mode = .hold
        XCTAssertFalse(s.authorityHint.contains("API"))
    }

    func testReturnAndTrackingStatusAreSeparateFromStop() {
        var s = Snapshot.preview
        s.returning = true
        s.reason = "vision_return"
        s.holdConfirmed = false
        s.runtimeReady = false
        XCTAssertEqual(s.armActivity, "双臂回位中")
        s.returning = false
        s.reason = "return_timeout"
        XCTAssertFalse(s.isReturning)
        XCTAssertTrue(s.authorityHint.contains("回位超时"))
        s.mode = .stopped
        s.locked = true
        s.returning = true
        XCTAssertFalse(s.isReturning)
        XCTAssertTrue(s.authorityHint.contains("回位超时"))
        s.reason = "tracking_lost"
        XCTAssertTrue(s.authorityHint.contains("已停止接收动作"))
    }

    func testStopAcknowledgementDoesNotImplyPhysicalHold() {
        var s = Snapshot.preview
        s.mode = .stopped
        s.locked = true
        s.reason = "mac_stop"
        s.holdConfirmed = false
        XCTAssertTrue(s.authorityHint.contains("已接收急停"))
        XCTAssertEqual(s.armActivity, "等待持位反馈")
        s.ready = false
        XCTAssertEqual(s.armActivity, "关节反馈已过期")
        s.ready = true
        s.active = false
        XCTAssertEqual(s.armActivity, "控制器待命")
        s.active = true
        s.holdConfirmed = true
        XCTAssertEqual(s.armActivity, "双臂持位已确认")
    }

    func testServiceFaultsDoNotSuggestUnavailableMacActions() {
        var s = Snapshot.preview
        s.mode = .stopped
        s.locked = true
        for (reason, message) in [("maintenance_lock", "维护"), ("arm_feedback_expired", "反馈过期"),
                                  ("mac_timeout", "超时"), ("mac_stop", "急停")] {
            s.reason = reason
            XCTAssertTrue(s.authorityHint.contains(message))
            XCTAssertFalse(s.authorityHint.contains("解除锁定"))
        }
    }
}
