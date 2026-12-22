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

    // In regular gait PC2 writes through the arm SDK. The low-level
    // controller and the ordinary API hold must stay disengaged here.
    // Ownership, waist hold and all 12 fingers are checked by ManualController.
    func mobileVlaStartIssue(age: TimeInterval) -> String? {
        if simulation || locked || fatal == true || restartPending == true { return authorityHint }
        guard mode == .manual, active == true, !visionFollowing, !isReturning, !apiOnline,
              activationPending != true, moving != true else {
            return "请先在「手动控制」接管移动 + 上肢，等摆位完成后再操作。"
        }
        guard (0..<0.9).contains(age), validRuntime != nil, (1..<(1 << 53)).contains(epoch),
              sample > 0, ready, q?.count == 14, let ms = feedbackAgeMs, (0..<150).contains(ms) else {
            return "关节反馈或机载状态已过期，等待刷新。"
        }
        return nil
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

/// Only the warm model for this exact controller session can unlock dispatch.
struct VlaReady: Decodable {
    let mode, side: String
    let epoch, runtimeId: Int
    let controlProfile: String?
    let prompt: String?
    let instructionActive: Bool?

    static func parse(_ line: String, side: String, epoch: Int, runtime: Int) -> VlaReady? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let row = try? decoder.decode(Self.self, from: Data(line.utf8)),
              row.mode == "ready", row.side == side, row.epoch == epoch, row.runtimeId == runtime else { return nil }
        return row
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
            if state?.mode == .manual { return "移动模式的上肢控制授权不可用，请检查手动会话和腰部持位。" }
            return state?.vlaStartIssue(age: 0) ?? "机载端拒绝 API 接管，请复核双臂持位和控制权。"
        case "vla_disabled", "vla_not_enabled", "vla_not_authorized":
            return "上肢 VLA 授权已撤销，请检查手动控制状态。"
        case "vla_profile_mismatch": return "模型与本次授权不匹配，请核对模型目录。"
        case "finger_fault": return ManualStatus.explain(code)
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
        case "invalid_model_path": return "模型目录无效，请在「VLA 任务」中填写绝对路径或以 ~/ 开头的路径。"
        case "invalid_instruction": return "模型指令编码无效，请检查指令内容和分词器。"
        case "instruction_table_unavailable": return "当前推理设备缺少与模型匹配的语言词向量表，请先安装语言资源。"
        case "instruction_incompatible": return "此模型不支持自定义指令，请改用兼容的 N1.7 模型，或留空使用模型默认指令。"
        case "model_unavailable": return "无法读取所选目录下的 manifest.json 或 stage_c.pt，请检查模型路径及权限。"
        case "model_incompatible": return "所选模型与推理设备或格式不匹配。Mac 需要 MPS 版本，PC2 需要 CUDA 版本。"
        case "model_side_mismatch": return "模型与任务选择的左右手不一致，请检查模型目录。"
        case "model_stats_invalid": return "模型统计参数 n17_stats.json 无效，请核对模型导出文件。"
        case "dispatch_failed", "invalid_dispatch": return "执行器未接收指令，请重新启动模型。"
        case "invalid_expectation", "invalid_arguments": return "启动参数不匹配，请检查两端执行器的版本。"
        case "initialization_failed": return "无法初始化模型，请核对部署文件和推理环境。"
        case "inference_failed": return "模型推理失败，请核对设备状态和执行器日志。"
        case "invalid_ack": return "机载端未确认接收目标。"
        case "request_failed": return "请求机载接口失败，请检查连接。"
        case "invalid_observation": return "机载观测数据无效。"
        case "model_reset_pending": return "双手复位尚未完成，请确认手指无阻挡后重新摆位。"
        case "horizon_elapsed": return "此预测已过期，未执行该动作。"
        case "stale_sample": return "模型观测已过期。"
        case "hand_feedback_expired": return "灵巧手反馈已过期。"
        case "camera_unavailable": return "模型所需的相机尚未就绪。"
        case "camera_unsynchronized", "camera_sync_failed", "wrist_camera_unavailable":
            return "未取得同步的头部和双腕图像，请核对三路相机。"
        default:
            guard code.range(of: "^[a-z_]{1,48}$", options: .regularExpression) != nil else {
                return "模型执行失败，请展开底部日志查看详情。"
            }
            return "机载端拒绝模型目标（" + code + "）。"
        }
    }
}
