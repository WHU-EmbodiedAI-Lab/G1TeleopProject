import Foundation

extension Snapshot {
    static func armLabel(_ name: String?) -> String {
        guard let name else { return "双臂" }
        let labels = ["shoulder_pitch": "肩俯仰", "shoulder_roll": "肩侧摆", "shoulder_yaw": "肩旋转",
                      "elbow": "肘关节", "wrist_roll": "腕滚转", "wrist_pitch": "腕俯仰", "wrist_yaw": "腕偏航"]
        for (axis, title) in labels {
            if name == "left_" + axis + "_joint" { return "左" + title }
            if name == "right_" + axis + "_joint" { return "右" + title }
        }
        return "双臂"
    }

    // The robot supplies the limits and the two worst joints independently.
    // Do not infer an axis from the chosen task or a single measured pose.
    private var holdIssue: String? {
        var details = [String]()
        if let value = holdErrorRad, let limit = holdErrorLimitRad, value > limit {
            details.append(Self.armLabel(holdErrorJoint) + String(format: "偏差 %.4f rad，上限 %.4f rad", value, limit))
        }
        if let value = holdSpeedRadS, let limit = holdSpeedLimitRadS, value > limit {
            details.append(Self.armLabel(holdSpeedJoint) + String(format: "速度 %.4f rad/s，上限 %.4f rad/s", value, limit))
        }
        if !details.isEmpty { return "持位未通过。" + details.joined(separator: "。") + "。" }
        guard !holdConfirmed else { return nil }
        if let value = holdErrorRad {
            return "等待持位确认。" + Self.armLabel(holdErrorJoint) + String(format: "最大偏差 %.4f rad。", value)
        }
        return "等待双臂持位确认。"
    }

    // Reused by both buttons and the last read immediately before a launch.
    func vlaStartIssue(age: TimeInterval) -> String? {
        if simulation { return "模拟状态不能启动实机 VLA。" }
        if locked || fatal == true { return authorityHint }
        if restartPending == true { return "机载服务正在重启。" }
        if visionFollowing || isReturning { return "头显跟随或回位中，暂不能交接控制。" }
        if moving == true || reason == "api_move" { return "双臂正在摆位，请等待结束。" }
        if apiOnline { return "正在接收 API 目标。" }
        if activationPending == true { return "正在启用双臂控制器。" }
        if runtimeReady == false { return "请先启用双臂控制器。" }
        guard (0..<0.9).contains(age), ready, let ms = feedbackAgeMs, (0..<150).contains(ms) else {
            return "关节反馈或机载状态已过期，等待刷新。"
        }
        guard validRuntime != nil, (1..<(1 << 53)).contains(epoch), sample > 0, q?.count == 14,
              runtimeReady == true, active == true else { return "双臂控制器尚未就绪。" }
        if let holdIssue { return holdIssue }
        guard apiAvailable == true, mode == .vision || mode == .api else {
            return "机载端暂未允许 API 接管。"
        }
        return nil
    }
}

struct VlaResponse: Decodable {
    let accepted: Bool
    let error: String?
    let firstStepRad: Double?
    let firstStepLimitRad: Double?
    let selectedJoint: String?
    let selectedDeltaRad: Double?
    let limitRad: Double?
    let step: Int?

    // Skipped predictions carry timing and an event, without an accepted field.
    static func timing(_ line: String) -> String? {
        struct Timing: Decodable {
            let modelMs, cycleMs: Double
            let ageMs: Double?
            let event: String?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let row = try? decoder.decode(Timing.self, from: Data(line.utf8)),
              row.modelMs >= 0, row.cycleMs >= 0, (row.ageMs ?? 0) >= 0 else { return nil }
        var summary = String(format: "推理 %.0f ms · 整轮 %.0f ms", row.modelMs, row.cycleMs)
        if let age = row.ageMs {
            summary += String(format: " · 观测延迟 %.0f ms", age)
        }
        if row.event == "expired_prediction_discarded" {
            summary += " · 已跳过过期预测，继续取样"
        }
        return summary
    }

    static func failure(_ line: String, state: Snapshot?) -> String? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Self.self, from: Data(line.utf8)), !response.accepted else { return nil }
        let code = response.error?.split(separator: " ").first.map(String.init) ?? ""
        if let message = FrontCalibration.message(for: code) { return message }
        switch code {
        case "api_unavailable":
            return state?.vlaStartIssue(age: 0) ?? "机载端拒绝 API 接管，请复核双臂持位和控制权。"
        case "invalid_finger": return "手指目标超出标定范围，请检查手指标定与模型输出。"
        case "target_too_far":
            if let value = response.selectedDeltaRad, let limit = response.limitRad, abs(value) > limit {
                let step = response.step.flatMap { (0..<16).contains($0) ? "第\($0 + 1)步" : nil } ?? "待执行目标"
                return step + Snapshot.armLabel(response.selectedJoint) +
                    String(format: "偏差 %.4f rad，超过上限 %.4f rad。", abs(value), limit)
            }
            if let value = response.firstStepRad, let limit = response.firstStepLimitRad, value > limit {
                return String(format: "模型首步偏差 %.4f rad，超过上限 %.4f rad。", value, limit)
            }
            return "待执行的双臂目标偏差过大，请核对当前姿态和目标。"
        case "locked": return "机载端已停止接收动作。"
        case "stale_epoch", "stale_runtime": return "机载控制权或服务已变更。"
        case "inference_busy": return "PC2 已有推理任务在运行，请等待该任务结束。"
        case "insufficient_memory": return "PC2 可用内存不足，启动模型需要至少 8 GiB 可用内存。"
        case "supervisor_unavailable": return "无法建立机载推理进程的断线保护，已取消启动。请检查 SSH 连接和机载启动程序。"
        case "model_unavailable", "initialization_failed": return "无法初始化模型，请核对部署文件和推理环境。"
        case "inference_failed": return "模型推理失败，请核对设备状态和执行器日志。"
        case "invalid_ack": return "机载端未确认接收目标。"
        case "request_failed": return "请求机载接口失败，请检查连接。"
        case "invalid_observation": return "机载观测数据无效。"
        case "model_reset_pending": return "双手复位尚未完成，请确认手指无阻挡后重新摆位。"
        case "horizon_elapsed": return "此预测已过期，未执行该动作。"
        case "stale_sample": return "模型观测已过期。"
        case "hand_feedback_expired": return "灵巧手反馈已过期。"
        case "camera_unavailable": return "前向相机尚未就绪。"
        default:
            guard code.range(of: "^[a-z_]{1,48}$", options: .regularExpression) != nil else {
                return "模型执行失败，请展开底部日志查看详情。"
            }
            return "机载端拒绝模型目标（" + code + "）。"
        }
    }
}
