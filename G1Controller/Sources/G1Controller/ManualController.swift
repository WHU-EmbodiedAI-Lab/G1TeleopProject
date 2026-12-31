import Foundation
import Combine

struct ManualJoint: Identifiable, Decodable {
    let id: Int
    let key, label, group: String
    let minDeg, maxDeg: Double
    let actualDeg, targetDeg: Double?
    let writable: Bool
}

struct ManualStatus: Decodable {
    enum Confirmation: Hashable { case ordinary, suspended, grounded }
    let runtimeId: Int
    let epoch, sample: UInt64
    let mode, authority: String
    // Older services may still supply feedback. Do not fall back to their
    // two-step power-mode commands if the direct protocol is unavailable.
    let pendingMode: String?
    let retakeAvailable: Bool?
    let retakeMode, retakeReason: String?
    let directModes, modeControlV2, standbyReady, lockedStance: Bool?
    let visionOwnsMode, canTakeoverVision: Bool?
    let preflight: String?
    let rollDeg, pitchDeg: Double?
    var standingCheck: String {
        let pose = rollDeg.flatMap { roll in
            pitchDeg.map { pitch in String(format: "横滚 %.1f° · 俯仰 %.1f°", roll, pitch) }
        } ?? "等待机身姿态"
        if let preflight, preflight != "ready" {
            if preflight == "unsafe_posture" {
                return pose + "　当前 PC2 仍在执行旧版站立角度预检，请更新机载服务。"
            }
            return pose + "　" + Self.explain(preflight)
        }
        if standbyReady == true && lockedStance == true {
            return pose + "　屈膝站姿预检通过，请核对双脚着地。"
        }
        return pose + (standbyReady == true ? "　传感器预检通过，请核对双脚着地。" : "　等待机载预检。")
    }
    let joints: [ManualJoint]
    let moving, locked, ready, mobileReady, switching, lowLevel, hardwareKnown, lowActive: Bool
    let fsm: Int
    let remainingM, remainingDeg: Double
    let jogSupported, jogging: Bool?
    let speedControl: Bool?
    let maxSpeedMS, maxTurnDegS: Double?
    let remainingLateralM, xM, yM, yawDeg: Double?
    let waistHold: Bool?
    let waistErrorDeg: Double?
    let vlaSupported, vlaEnabled, vlaActive: Bool?
    let upperSupported, upperReady, sportSupported, visionFollowing, headFollow: Bool?
    let deepseekAvailable, deepseekPending: Bool?
    let deepseekState: String?
    let travelM: Double?
    static let upperModes = ["upper", "mobile", "full"]
    static let gaitModes = ["mobile", "sport"]
    var controlsUpper: Bool { Self.upperModes.contains(mode) }
    var controlsGait: Bool { Self.gaitModes.contains(mode) }
    var deepSeekBusy: Bool {
        deepseekPending == true || deepseekState == "pending" || deepseekState == "moving"
    }
    var gaitReady: Bool {
        controlsGait && ready && mobileReady && hardwareKnown && !lowLevel && !lowActive && !locked &&
        !switching && modelPositioning != true && (mode == "sport" || waistHold == true)
    }
    var canDriveBase: Bool { gaitReady && headFollow != true && !deepSeekBusy }
    var canRequestDeepSeek: Bool {
        canDriveBase && !moving && jogging != true && deepseekAvailable == true && speedControl == true
    }
    let modelPositioning, modelPositioned: Bool?
    let modelPoseReady, modelPoseWarning: Bool?
    let modelPoseSkipped: [Int]?
    let modelPosePhase: String?
    let modelPoseJoint: Int?
    // Latched independently of a missed pose target. The server keeps the
    // manual lease and no longer accepts commands for these finger axes.
    let fingerFaults: [Int]?
    let fingerFaultValue, fingerFaultLimit: Double?
    let fingerFaultPausedVla: Bool?
    let fingerStopSupported, smoothExitSupported: Bool?
    let releasePhase: String?
    let releaseWeight: Double?
    var releaseNote: String? {
        guard switching && !locked else { return nil }
        switch releasePhase {
        case "align": return "正在缓慢回到接管前的双臂姿态，请保持路径畅通。"
        case "settle": return "正在等待双臂稳定，随后逐步交还控制权。"
        case "blend":
            let percent = Int(((1 - min(1, max(0, releaseWeight ?? 1))) * 100).rounded(.down))
            return "正在逐步交还原厂控制 · 已交还 \(percent)%"
        default: return nil
        }
    }
    var hasFingerFault: Bool { fingerFaults?.isEmpty == false }
    func fingerIsolated(_ id: Int) -> Bool { fingerFaults?.contains(id) == true }
    let feedbackIssue, gaitIssue: String?
    let feedbackJoint: Int?
    let feedbackValue, feedbackLimit: Double?
    let gaitReason: String
    private let reason: String
    var emergencyStopActive: Bool {
        reason == "mac_stop" || reason == "vision_stop_emergency" || retakeReason == "retake_emergency"
    }
    // The new owner must renew through alignment. A normal SDK release
    // also has switching=true and a non-off mode, but has revoked the lease.
    var smoothing: Bool { switching && gaitReason == "handoff_smoothing" }
    var inSession: Bool { pendingMode != nil || (mode != "off" && (!switching || smoothing)) }
    // Display only. Pose mismatch must not revoke a grant or block dispatch.
    var readyFor12000: Bool {
        !hasFingerFault && modelPositioning != true && modelPoseWarning != true && modelPoseSkipped?.isEmpty != false &&
            (modelPoseReady ?? modelPositioned ?? false)
    }
    private func jointName(_ id: Int) -> String {
        let name: String
        switch id {
        case 29, 35: name = id == 29 ? "左拇指弯曲" : "右拇指弯曲"
        case 30, 36: name = id == 30 ? "左拇指辅助旋转" : "右拇指辅助旋转"
        default: name = joints.first { $0.id == id }?.label ?? "关节"
        }
        return "\(name)（#\(id)）"
    }
    var fingerWarning: String? {
        guard let ids = fingerFaults, !ids.isEmpty, mode != "off", !switching, !locked else { return nil }
        let axes = ids.map { jointName($0) }.joined(separator: "、")
        var text = axes + "跟踪异常，已隔离。"
        if ids.count == 1, let value = fingerFaultValue, let limit = fingerFaultLimit {
            text += String(format: "行程偏差 %.2f%%，限值 %.2f%%。", value * 100, limit * 100)
        }
        if fingerFaultPausedVla == true { text += "上肢 VLA 已暂停。" }
        if ready { text += waistHold == true ? "保留双臂与腰部持位控制。" : "仍在手动接管中。" }
        return text + "请检查手指和反馈。"
    }
    func poseNotice(compareStart: Bool) -> String? {
        guard !hasFingerFault else { return nil }
        let skipped = (modelPoseSkipped ?? []).filter { (29...40).contains($0) }
        if !skipped.isEmpty {
            let names = skipped.map { jointName($0) }.joined(separator: "、")
            return names + "未到位，暂不跟随模型。其余关节可继续工作。"
        }
        guard modelPositioning != true else { return nil }
        // The model normally leaves the initial pose as soon as it moves.
        // Once dispatched, only report a warning retained by PC2.
        if modelPoseWarning == true { return "摆位时部分关节未到位，可继续使用 VLA。" }
        guard compareStart, vlaEnabled != true, vlaActive != true, manualVlaIssue == nil,
              modelPoseReady != nil || modelPositioned != nil, !readyFor12000 else { return nil }
        let axis = modelPoseJoint.flatMap { (15...40).contains($0) ? jointName($0) : nil }
        return (axis ?? "双臂或双手") + "未到起始姿态，可继续使用 VLA。发指令后仍会检查首步偏差。"
    }
    private var poseProgress: String {
        let phase: String
        switch modelPosePhase {
        case "hands": phase = "正在复位双手"
        case "arms": phase = "正在摆回双臂"
        case "settling": phase = "正在确认双臂和双手已稳定"
        default: phase = "正在摆回 12000 起始姿态"
        }
        guard let id = modelPoseJoint, (15...40).contains(id),
              let axis = joints.first(where: { $0.id == id }),
              let actual = axis.actualDeg, let target = axis.targetDeg else {
            return phase + "，移动已暂停。"
        }
        let positions = id < 29
            ? String(format: "实测 %.1f°，目标 %.1f°", actual, target)
            : String(format: "实测 %.1f%%，目标 %.1f%%", actual / axis.maxDeg * 100, target / axis.maxDeg * 100)
        return phase + " · " + jointName(id) + positions
    }
    var trackingFailure: String? {
        guard reason == "manual_tracking_error" else { return nil }
        guard let id = feedbackJoint, (0...40).contains(id),
              let value = feedbackValue, let limit = feedbackLimit else { return Self.explain(reason) }
        let error = id < 29
            ? String(format: "偏差 %.1f°，限值 %.1f°", value * 180 / .pi, limit * 180 / .pi)
            : String(format: "行程偏差 %.1f%%，限值 %.1f%%", value * 100, limit * 100)
        return "关节跟踪异常 · " + jointName(id) + error + "。请检查是否受阻及反馈是否正常。"
    }
    var manualVlaIssue: String? {
        guard controlsUpper, !locked, !switching, !emergencyStopActive else {
            return "请先接管「仅上肢」「移动 + 上肢」或「全身控制」。"
        }
        guard visionFollowing != true, headFollow != true else { return "请先在 Vision Pro 暂停跟随。" }
        guard vlaSupported == true, mode == "mobile" || upperSupported == true else {
            return "当前 PC2 版本不支持此模式的上肢 VLA。"
        }
        if hasFingerFault { return Self.explain("finger_fault") }
        if fingerStopSupported == nil { return "请先更新 PC2 控制服务和灵巧手驱动，再使用上肢 VLA。" }
        if modelPositioning == true { return "正在摆回模型起始姿态，请等待摆位完成。" }
        if mode == "mobile" {
            guard gaitReady else { return "请等待原厂步态和腰部三轴持位就绪。" }
        } else {
            // Full control only holds the lower body in low-level mode.
            let controllerReady = lowLevel ? lowActive : mode == "upper" && fsm == 501 && mobileReady
            guard ready, hardwareKnown, upperReady == true, controllerReady else {
                return "请等待上肢控制和关节反馈就绪。"
            }
        }
        guard joints.count == 41, joints[15...].allSatisfy({ $0.actualDeg?.isFinite == true }) else {
            return "请等待双臂和双手的完整反馈。"
        }
        if fingerStopSupported != true { return Self.explain("finger_stop_unavailable") }
        return nil
    }
    func confirmation(for requested: String) -> Confirmation {
        if Self.gaitModes.contains(requested) && !mobileReady { return .grounded }
        if requested == "full" || (requested == "upper" && (lowLevel ? modeControlV2 == true : fsm != 501)) {
            return .suspended
        }
        return .ordinary
    }
    var hardware: String {
        if !hardwareKnown { return "等待运动服务反馈" }
        if lowLevel { return lowActive ? "低层控制 · 无步态平衡" : "低层待机 · 未使能" }
        let name = [0: "零力矩", 1: "阻尼", 4: "锁定站立", 501: "常规步态"][fsm] ?? "运动服务"
        return "原厂\(name) · FSM " + (fsm >= 0 ? String(fsm) : "待确认")
    }
    // A gait fault can precede a latched feedback fault. Report that sequence
    // separately from the latest FSM, which may have recovered by this point.
    private var gaitFault: String? {
        switch gaitIssue {
        case "mode_unknown": "未能确认原厂运动模式"
        case "fsm_changed": "原厂步态发生变化"
        case "odometry_unavailable": "里程计反馈失效"
        case "waist_deviation": "腰部持位偏差增大"
        case "gait_lost": "常规步态就绪信号丢失"
        default: nil
        }
    }
    private var lockDetail: String {
        let fault: String
        if reason == "waist_tracking_error", let id = feedbackJoint,
           let axis = joints.first(where: { $0.id == id }), let value = feedbackValue, let limit = feedbackLimit {
            fault = axis.label + String(format: "偏差 %.2f°，超过 %.2f°，请核查腰部。", value * 180 / .pi, limit * 180 / .pi)
        } else if reason == "invalid_feedback" {
            let joint = feedbackJoint.flatMap { id in
                joints.first { $0.id == id && (15...28).contains(id) }.map { "\($0.label)（\(id)）" }
            } ?? "双臂关节"
            switch feedbackIssue {
            case "arm_speed": fault = joint + "角速度超限。"
            case "arm_jump": fault = joint + "相邻两帧角度变化过大。"
            case "arm_range": fault = joint + "角度超出范围。"
            case "feedback_time": fault = "关节反馈超时或时间戳异常。"
            default: fault = Self.explain(reason)
            }
        } else {
            fault = Self.explain(reason)
        }
        if let gaitFault, ["invalid_feedback", "waist_tracking_error", "waist_feedback_invalid"].contains(reason) {
            return "此前" + gaitFault + "。随后" + fault
        }
        return fault
    }
    var poseInterrupted: Bool { reason == "pose_interrupted" }
    var detail: String {
        if let releaseNote { return releaseNote }
        if let trackingFailure { return (locked ? "控制已锁定 · " : "") + trackingFailure }
        if locked { return "控制已锁定 · " + lockDetail }
        if smoothing { return Self.explain(gaitReason) }
        if modelPositioning == true { return poseProgress }
        if poseInterrupted { return "摆位已中断，请核对站姿和双手反馈后重新摆位。" }
        if controlsGait, !switching, !ready, let gaitFault {
            return gaitFault + "，已请求停步。请松开按键并检查状态。"
        }
        if reason == "gait_lost", let gaitFault {
            return gaitFault + (switching ? "，正在交还控制权。" : "，已退出手动控制。")
        }
        if !switching && mode == "off" && reason == "stand_not_level" && standbyReady == true {
            return "上次切换因站姿中止，现在可重新申请。"
        }
        if reason.hasPrefix("transition_") || reason == "handoff_interrupted" ||
           ["hold_unsettled", "recording_busy", "unsafe_posture", "stand_not_level", "balance_not_stable", "odometry_unavailable", "not_stationary", "unsupported_fsm", "ground_required",
            "gait_lost", "waist_tracking_error", "waist_feedback_invalid", "manual_tracking_error", "manual_expired", "hand_feedback_expired",
            "low_authority_lost"].contains(reason) { return Self.explain(reason) }
        if switching {
            if pendingMode != nil { return Self.explain(gaitReason) }
            return "正在交还控制权"
        }
        if gaitReason == "service_released" && mode != "off" { return ready ? "关节控制已就绪" : "正在确认控制权" }
        // The last move can have been interrupted even if the current
        // session still owns the joints. Only reason reports an actual exit.
        if controlsGait && gaitReason == "not_stationary" {
            return "移动未启动，请松开按键，待机器人站稳后再操作。"
        }
        if controlsGait && ["gait_lost", "odometry_invalid"].contains(gaitReason) {
            return ready && mobileReady
                ? "上次移动已中止，原厂步态仍就绪。请松开按键，待机器人站稳后再操作。"
                : "移动已中止，等待原厂步态和里程计反馈。"
        }
        if !["ready","low_level",""].contains(gaitReason) { return Self.explain(gaitReason) }
        if mode == "off" { return authority == "api" ? "当前控制源为 VLA / API" : "手动控制待命" }
        if mode == "sport" { return gaitReady ? "原厂步态已就绪" : "正在确认步态控制权" }
        return ready ? "关节控制已就绪" : "正在确认控制权"
    }
    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let s = try decoder.decode(Self.self, from: data)
        guard s.mode == "off" || s.controlsUpper || s.controlsGait, s.joints.count == 41,
              s.travelM.map({ $0.isFinite && $0 >= 0 }) ?? true,
              s.pendingMode.map({ (upperModes.contains($0) || gaitModes.contains($0)) && s.switching && !s.ready }) ?? true,
              s.joints.enumerated().allSatisfy({ i, j in
                  i == j.id && j.minDeg.isFinite && j.maxDeg.isFinite && j.minDeg < j.maxDeg &&
                      (!j.writable || (j.actualDeg != nil && s.ready && !s.switching && s.controlsUpper &&
                                       (s.mode == "full" || i >= 15)))
              }) else { throw LinkError.invalid }
        return s
    }
    static func explain(_ key: String) -> String {
        switch key {
        case "manual_owned": "另一个客户端正在手动控制。"
        case "vla_active", "vla_enabled", "vla_busy": "请先停止上肢 VLA。"
        case "vla_unavailable", "vla_not_ready": "请核对上肢接管状态和双手反馈。"
        case "invalid_instruction": "请用一行文字描述动作，最多 512 字节。"
        case "deepseek_unavailable": "PC2 尚未配置 DeepSeek。"
        case "deepseek_busy": "DeepSeek 指令尚未结束，请先停止移动。"
        case "travel_limit": "已达到单次移动距离上限，请核对实际位置。"
        case "model_positioning": "双臂和双手正在摆位，请等待完成。"
        case "retake_unsupported": "当前机载版本或控制模式不支持重新接管。"
        case "retake_busy": "请先停止移动和其他任务，等待控制权交接完成。"
        case "retake_emergency": "急停生效，重新接管不能解除急停。"
        case "retake_fault": "机载故障尚未恢复，请先核查机器人。"
        case "retake_unstable": "请等机器人站稳、关节静止且反馈稳定后再接管。"
        case "retake_mode_required": "请先选择可接管的模式。"
        case "controller_busy", "manual_busy": "当前动作或控制权交接尚未结束。请核对头显跟随、回位和 VLA 状态。"
        case "hold_settling": "正在补偿双臂重力，等待持位稳定。"
        case "hold_unsettled": "双臂持位尚未稳定。请等待停稳并检查关节偏差后再切换。"
        case "recording_busy": "请先结束机载录制，等数据保存和转换完成后再切换。"
        case "manual_inactive", "manual_expired": "手动控制已超时，目标已取消。请重新选择模式。"
        case "switch_rejected", "switch_cancelled", "switch_unconfirmed", "restore_unconfirmed", "release_unconfirmed":
            "未确认控制权交接，请保持支撑并核对机载状态。"
        case "manual_writer_failed", "manual_feedback_expired", "arm_sdk_release_failed":
            "未确认关节控制输出，请立即核查真机。"
        case "gait_worker_failed": "原厂运动服务连接失败。"
        case "manual_handoff": "正在交接控制权"
        case "handoff_wait_lease": "正在确认手动会话"
        case "handoff_wait_still": "正在等待静止和关节反馈稳定。"
        case "handoff_smoothing": "正在平滑对齐关节与实测姿态。请保持支撑，等待控制就绪。"
        case "handoff_interrupted": "关节对齐已中断，请核对姿态、关节反馈和运动服务。"
        case "handoff_tracking_error": "交接中关节持位偏差超限，请保持支撑并检查关节和反馈。"
        case "arm_release": "正在交还双臂控制权"
        case "restoring_service": "正在恢复原厂运动服务"
        case "enter_damping": "正在进入阻尼模式，请保持支撑。"
        case "stand_up": "机器人正在站立，请继续防倒保护。"
        case "settle_stand": "正在确认站立姿态，暂未启用平衡。"
        case "stand_level_wait": "已锁定站立，正在核对机身和双脚姿态。请继续扶稳。"
        case "stand_not_level": "锁定站姿未通过检查，尚未启用常规步态。请核对双脚着地和机身姿态。"
        case "balance_not_stable": "已进入原厂常规步态，尚未确认平衡稳定。请保持防倒保护。"
        case "enter_regular": "正在启用原厂常规步态"
        case "confirm_regular": "正在核对常规步态和里程计"
        case "release_service": "正在退出原厂运动服务"
        case "confirm_low": "正在确认低层控制权"
        case "unsafe_posture": "切换中检测到机身倾斜过大，已停止后续步骤。请核对姿态及支撑。"
        case "unsupported_fsm": "当前原厂状态不支持直接交接，请先核查机器人。"
        case "ground_required": "请先确认已摆好可站立姿势、双脚平稳着地并有防倒保护。"
        case "transition_cancelled": "切换已取消，请保持支撑并核对当前状态。"
        case "transition_timeout": "机载切换超时，请核对当前原厂模式和支撑。"
        case "transition_rejected": "原厂服务拒绝切换，请核对当前模式和机身姿态。"
        case "transition_failed": "未完成模式切换，请保持支撑并检查机载反馈。"
        case "transition_feedback_lost": "切换时反馈中断，请保持支撑并核查真机。"
        case "transition_lease_lost": "控制会话已过期，切换中止。请核对机载状态。"
        case "transition_arm_release_failed": "未确认双臂已交还控制权，请核查真机。"
        case "support_required": "请先确认机器人已独立支撑。"
        case "stale_epoch", "stale_sample", "replay": "机载状态已更新。请核对最新角度后重新操作。"
        case "hand_feedback_expired": "双手反馈不完整，已暂停手动控制。"
        case "finger_fault": "异常手指已隔离，暂不能执行 VLA 或模型摆位。"
        case "finger_stop_unavailable": "机载灵巧手驱动未确认支持单指停止，请检查驱动和双手反馈。"
        case "manual_tracking_error": "关节未跟上目标，已停止继续调角。"
        case "invalid_feedback": "双臂关节反馈异常，请现场核查。"
        case "waist_tracking_error": "腰部偏离持位目标，请保持防倒保护并核查腰部。"
        case "waist_feedback_invalid": "腰部关节反馈异常，请保持防倒保护并检查反馈。"
        case "angle_out_of_range", "lower_out_of_range": "关节角度超出允许范围。"
        case "feedback_unavailable", "not_ready", "mode_unknown": "等待最新关节和控制权反馈。"
        case "not_stationary": "请等各关节静止后再切换。"
        case "switching": "正在交接控制权，请稍候。"
        case "gait_not_ready": "常规步态尚未就绪，请核对原厂状态与里程计。"
        case "fsm_not_ready": "尚未启用常规步态"
        case "damp_required": "未确认进入阻尼模式，请保持独立支撑。"
        case "service_restored": "原厂服务已恢复"
        case "service_released": "原厂控制权已释放"
        case "moving": "正在执行移动指令"
        case "jogging": "按住移动中，松开即停。"
        case "invalid_jog": "点动方向无效，请松开后重新操作。"
        case "jog_expired": "点动输入已过期，请松开后重新操作。"
        case "jog_busy": "请先等机器人停止，再开始点动。"
        case "invalid_move": "请检查移动目标，平移距离最多 1 米，转角最多 90°。"
        case "invalid_speed": "移动或转向速度超出机载范围，请重新设置。"
        case "move_done": "移动指令已完成"
        case "move_stopped": "移动已停止"
        case "move_stalled", "move_timeout", "move_deviation": "移动未达到目标，已停止继续行走。"
        case "odometry_unavailable", "odometry_invalid": "里程计无有效反馈，请检查机载状态。"
        case "low_authority_lost": "机载控制权已变化，请现场核查。"
        case "gait_lost": "未能确认原厂步态就绪，已退出手动控制。"
        case "velocity_failed", "stop_unconfirmed": "未确认运动服务已停止，请立即核查机器人。"
        case "mac_stop", "vision_stop_emergency": "急停生效"
        case "locked": "机载控制已锁定。"
        case "not_found": "当前 PC2 版本不支持手动控制。"
        case "offline": "未连接到 PC2 控制接口。"
        default: "机载反馈 · " + key
        }
    }
}

struct ManualDriveSpeed: Equatable {
    var linear = 0.15
    var turn = 17.0

    func fields(for state: ManualStatus) -> [String: Double] {
        guard state.speedControl == true else { return [:] }
        return ["speed_m_s": linear, "turn_deg_s": turn]
    }
}

@MainActor final class ManualController: ObservableObject {
    @Published private(set) var status: ManualStatus?
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var serverState = ""
    @Published private(set) var connected = false
    @Published private(set) var jogging = false
    var driveSpeed = ManualDriveSpeed()
    private weak var console: Console?
    private let server = ManualHTTPServer()
    private var runtime: Int?
    private var generation = 0
    private var visible = false
    private var client = ManualController.newClient()
    private var ownedEpoch: UInt64?
    private var renewedSample: UInt64?
    private var lastRenewal: ContinuousClock.Instant?
    private struct VlaGrant {
        let link: RobotLink
        let client, mode: String
        let runtime: Int
        let epoch, sample: UInt64
    }
    private var grant: VlaGrant?
    private var grantConfirmedAt: ContinuousClock.Instant?
    private static let stopWarning = "未确认上肢 VLA 已停止，仍在续约关节控制。请核查机载状态。"
    @Published private(set) var releasingVla = false
    var externalOwner: Bool {
        guard let status, status.inSession else { return false }
        return !owns(status)
    }
    func retakeBlocker(for mode: String) -> String? {
        guard connected, let s = status, runtime == s.runtimeId else {
            return "请先连接 PC2，等待最新控制状态。"
        }
        if s.emergencyStopActive { return ManualStatus.explain("retake_emergency") }
        if s.visionOwnsMode == true { return "请暂停头显跟随并停稳，再点目标模式接管。" }
        if busy || jogging || s.activityBlocker != nil || s.switching ||
           releasingVla || console?.manualBlocked != false {
            return ManualStatus.explain("retake_busy")
        }
        guard s.retakeAvailable == true else {
            return ManualStatus.explain(s.retakeReason ?? "retake_unsupported")
        }
        if mode == "full" {
            // Only transfer an already running, explicitly advertised full
            // session. Retake must never activate low-level control.
            guard s.retakeMode == "full", s.mode == "full", externalOwner,
                  s.hardwareKnown, s.lowLevel, s.lowActive, !s.locked else {
                return ManualStatus.explain("retake_unsupported")
            }
            return nil
        }
        guard ["mobile", "upper", "sport"].contains(mode), s.retakeMode == nil || s.retakeMode == mode else {
            return ManualStatus.explain("retake_mode_required")
        }
        guard s.hardwareKnown, mode != "sport" || s.sportSupported == true,
              s.confirmation(for: mode) == .ordinary || (mode == "upper" && s.lowLevel && s.lowActive) else {
            return ManualStatus.explain("retake_unstable")
        }
        return nil
    }
    private var polling: Task<Void, Never>?
    private var reading = false
    private var jogAxes = (forward: 0, left: 0, turn: 0)
    private var jogTask: Task<Void, Never>?
    private var jogRelease: (link: RobotLink, body: Data)?
    private static func newClient() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
    init(console: Console) { self.console = console }
    func start() {
        server.start(handler: { [weak self] path, body in
            guard let self else { return Self.offline }
            if path == "/v1/manual/deepseek" {
                guard let checked = ManualDriveLimits().checkedRequest(body) else {
                    return (409, Data(#"{"error":"operator_limit"}"#.utf8))
                }
                return await self.forward(path, checked)
            }
            return await self.forward(path, body)
        }, onState: { [weak self] in self?.serverState = $0 })
        // Polling belongs to the authenticated connection, not to a SwiftUI
        // view. A hidden panel must not drop the lease of an active owner.
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await self?.read()
                try? await Task.sleep(for: .milliseconds(140))
            }
        }
    }
    private static var offline: (Int, Data) { (503, Data(#"{"error":"offline"}"#.utf8)) }
    private func forward(_ path: String, _ body: Data) async -> (Int, Data) {
        guard !Task.isCancelled, let console, let link = console.manualTransport else { return Self.offline }
        let blocked: Bool
        switch path {
        case "/v1/manual/status", "/v1/manual/stop", "/v1/manual/estop":
            blocked = false
        case "/v1/manual/keepalive":
            // A VLA process can still be unwinding after its grant is gone.
            // The holder's heartbeat is independent of action permissions.
            blocked = console.awaitingStop || console.resuming
        case "/v1/manual/jog", "/v1/manual/move", "/v1/manual/hold", "/v1/manual/deepseek":
            blocked = console.manualMotionBlocked
        default:
            blocked = console.manualBlocked
        }
        if blocked {
            return (409, Data(#"{"error":"controller_busy"}"#.utf8))
        }
        guard let reply = try? await link.manualRequest(path, body: body),
              console.manualTransport?.connectionID == link.connectionID else { return Self.offline }
        return reply
    }

    func online(runtime new: Int?, locked: Bool, snapshot: Snapshot? = nil) {
        if new != runtime {
            invalidate()
            runtime = new
        }
        if locked && ownedEpoch != nil { revoke() }
        if connected != (new != nil) { connected = new != nil }
        // The ordinary Mac status channel is independent of joint reads.
        // Bridge a slow GET or a busy UI command with a newer live sample,
        // preserving PC2's original sample freshness and ownership checks.
        guard !locked, let snapshot, snapshot.mode == .manual, !snapshot.simulation,
              snapshot.ready, !snapshot.locked, snapshot.validRuntime == runtime,
              let epoch = UInt64(exactly: snapshot.epoch), let sample = UInt64(exactly: snapshot.sample),
              let age = snapshot.feedbackAgeMs, (0..<150).contains(age),
              lastRenewal.map({ ContinuousClock.now - $0 >= .milliseconds(190) }) ?? true else { return }
        renewLease(epoch: epoch, sample: sample)
    }
    func revoke() {
        if console?.manualVlaBusy == true { console?.stopN17() }
        stopJog()
        generation += 1
        ownedEpoch = nil
        renewedSample = nil
        lastRenewal = nil
        client = Self.newClient()
        busy = false
        status = nil
    }
    func invalidate() {
        revoke()
        runtime = nil
        connected = false
        message = ""
    }
    func end() {
        polling?.cancel()
        polling = nil
        invalidate()
        server.stop()
        serverState = ""
    }
    // Only the visible controller can originate keyboard, slider and button
    // input. Navigation cancels held keys, never the joint hold or its lease.
    func showPage(_ page: Page, from previous: Page) {
        if page != previous { stopJog() }
        visible = page.hostsManualControl
    }
    func disappear() {
        stopJog()
        visible = false
    }
    func refresh() { Task { [weak self] in await self?.read() } }
    var dashboardMobileIssue: String? {
        guard visible, connected, let console, console.page == .dashboard || console.page == nil,
              let snapshot = console.snapshot, let s = status, runtime == s.runtimeId,
              snapshot.validRuntime == s.runtimeId, s.epoch == UInt64(exactly: snapshot.epoch) else {
            return "正在同步 PC2 控制状态。"
        }
        if snapshot.locked || s.locked { return snapshot.authorityHint }
        if externalOwner { return "其他会话正在控制机器人，请在手动控制中核对接管状态。" }
        if busy || s.switching || s.pendingMode != nil { return "正在交接上肢控制权。" }
        guard s.hardwareKnown, !s.lowLevel, s.fsm == 501, s.mobileReady else {
            return "请先在手动控制中切换到「移动 + 上肢」，等待原厂常规步态就绪。"
        }
        guard s.vlaSupported == true, s.directModes == true else { return "请更新 PC2 服务以使用上肢 VLA。" }
        guard !console.manualBlocked, !console.armActivationPending, !releasingVla,
              !snapshot.visionFollowing, !snapshot.isReturning, !snapshot.apiOnline, snapshot.mode == .vision,
              snapshot.ready, !snapshot.simulation, snapshot.runtimeReady == false,
              snapshot.fatal != true, snapshot.restartPending != true, snapshot.activationPending != true,
              s.mode == "off", !s.moving, !s.lowActive else { return "请等待控制器回到待命状态。" }
        guard s.standbyReady == true else { return s.standingCheck }
        return nil
    }

    func claimDashboardMobile(epoch: UInt64) {
        guard dashboardMobileIssue == nil, let s = status, s.epoch == epoch else { return }
        // Already in regular gait. Never ask for a mode or power transition
        // from this shortcut, even if the gait changes in flight.
        submit("mode", ["mode": "mobile"])
    }
    private func identifiers(_ s: ManualStatus) -> [String: Any] {
        ["runtime_id": s.runtimeId, "epoch": s.epoch, "sample": s.sample, "client": client]
    }
    func owns(_ s: ManualStatus) -> Bool {
        connected && !s.locked && s.visionOwnsMode != true && runtime == s.runtimeId && ownedEpoch == s.epoch && s.inSession
    }
    var canRequestModelPose: Bool {
        guard visible, let s = status, owns(s), s.manualVlaIssue == nil,
              s.modelPositioning == false, !s.moving, !s.deepSeekBusy, !jogging, !busy, !releasingVla,
              s.vlaEnabled == false, grant == nil, console?.manualBlocked == false,
              console?.uses12000Pose == true else { return false }
        return true
    }
    func requestModelPose(epoch: UInt64) {
        guard canRequestModelPose, status?.epoch == epoch else { return }
        submit("pose", ["preset": "checkpoint-12000"])
    }
    func holdPose() {
        guard let s = status, owns(s), s.modelPositioning == true || s.deepSeekBusy ||
              s.headFollow == true || (s.moving && s.jogging != true) else { return }
        submit("hold", [:])
    }
    func manualVlaIssue(runtime: Int, epoch: Int) -> String? {
        guard let s = status, owns(s), s.runtimeId == runtime, s.epoch == UInt64(exactly: epoch) else {
            return "请先接管上肢。"
        }
        if let issue = s.manualVlaIssue { return issue }
        if busy { return "正在更新手动控制状态，请稍候。" }
        if grant != nil || releasingVla || s.vlaEnabled == true {
            return "请等待上一轮上肢 VLA 停止。"
        }
        return nil
    }
    private func acceptStatus(_ s: ManualStatus, started: ContinuousClock.Instant) {
        let changedFault = status?.epoch != s.epoch || status?.fingerFaults != s.fingerFaults
        status = s
        if message == Self.stopWarning && (!owns(s) || s.vlaEnabled == false) { message = "" }
        if let warning = s.fingerWarning {
            if changedFault { console?.reportFingerFault(warning) }
            // Cancel in-flight dispatch and inference, never the operator's
            // lease. PC2 has already discarded the trajectory and grant.
            if console?.manualVlaBusy == true { console?.stopN17() }
            return
        }
        guard let console, console.manualVlaBusy, console.vlaPhase != .stopping else { return }
        // Ignore a poll initiated before the enable acknowledgement. It
        // cannot tell us whether the grant has since been withdrawn.
        let lostGrant = grantConfirmedAt.map { started >= $0 && s.vlaEnabled != true } ?? false
        if !owns(s) || s.manualVlaIssue != nil || lostGrant {
            console.manualVlaLost(s.manualVlaIssue ?? "上肢 VLA 控制权已变更。")
        }
    }

    // Grant only at dispatch. No path here changes the manual epoch or
    // refreshes manual/jog deadlines. The connection's heartbeat stays active.
    func authorizeVla(runtime: Int, epoch: Int, profile: String?) async throws {
        guard !Task.isCancelled, let link = console?.manualTransport, let s = status else { throw LinkError.invalid }
        if let issue = manualVlaIssue(runtime: runtime, epoch: epoch) { throw LinkError.refused(issue) }
        var fields = identifiers(s)
        fields["enabled"] = true
        if let profile { fields["profile"] = profile }
        let body = try JSONSerialization.data(withJSONObject: fields)
        // A cancelled request may already have reached PC2. Retain all
        // identifiers needed to revoke it even after local ownership is lost.
        grant = VlaGrant(link: link, client: client, mode: s.mode, runtime: runtime, epoch: s.epoch, sample: s.sample)
        let (code, data) = try await link.manualRequest("/v1/manual/vla", body: body)
        guard code == 200 else { throw LinkError.refused(errorText(code, data)) }
        let ack = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard !Task.isCancelled, ack?["accepted"] as? Bool == true,
              ack?["runtime_id"] as? Int == runtime, ack?["mode"] as? String == s.mode,
              (ack?["epoch"] as? NSNumber)?.uint64Value == s.epoch else { throw LinkError.invalid }
        // The first synchronized camera/hand observation must be newer than
        // this grant. The normal jog and keepalive loops run during this wait.
        try await Task.sleep(for: .milliseconds(160))
        let (statusCode, response) = try await link.manualRequest("/v1/manual/status", body: Data())
        guard !Task.isCancelled, statusCode == 200, let now = try? ManualStatus.decode(response),
              owns(now), now.runtimeId == runtime, now.epoch == s.epoch, now.sample > s.sample,
              now.mode == s.mode, now.vlaEnabled == true, now.manualVlaIssue == nil,
              grant?.client == client, console?.manualTransport?.connectionID == link.connectionID else {
            throw LinkError.invalid
        }
        grantConfirmedAt = ContinuousClock.now
    }
    func releaseVla() {
        guard let old = grant else { return }
        let wasConfirmed = grantConfirmedAt != nil
        grant = nil
        grantConfirmedAt = nil
        releasingVla = true
        let latest = status.flatMap { $0.epoch == old.epoch && $0.runtimeId == old.runtime ? $0.sample : nil }
        let fields: [String: Any] = ["runtime_id": old.runtime, "epoch": old.epoch,
                                     "sample": max(latest ?? old.sample, old.sample),
                                     "client": old.client, "enabled": false]
        Task(priority: .high) { [weak self] in
            guard let self else { return }
            defer { self.releasingVla = false }
            // Retry only this grant, never a broad stop. The sample is fixed
            // so a delayed retry cannot revoke a later grant in the same epoch.
            if let body = try? JSONSerialization.data(withJSONObject: fields) {
                for attempt in 0..<3 {
                    if attempt > 0 {
                        try? await Task.sleep(for: .milliseconds(80))
                        guard self.sameSession(as: old) else { return }
                    }
                    if let (code, data) = try? await old.link.manualRequest("/v1/manual/vla", body: body),
                       code == 200, let ack = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       ack["accepted"] as? Bool == true, ack["mode"] as? String == old.mode,
                       ack["runtime_id"] as? Int == old.runtime,
                       (ack["epoch"] as? NSNumber)?.uint64Value == old.epoch { return }
                    guard self.sameSession(as: old) else { return }
                    // If an enable was cancelled in flight, a negative status
                    // may predate it. In that case still require the POST.
                    if wasConfirmed,
                       let (code, data) = try? await old.link.manualRequest("/v1/manual/status", body: Data()),
                       code == 200, let current = try? ManualStatus.decode(data) {
                        guard current.runtimeId == old.runtime, current.epoch == old.epoch,
                              current.inSession, !current.locked else { return }
                        if current.vlaEnabled == false { return }
                    }
                }
            }
            guard self.sameSession(as: old) else { return }
            self.message = Self.stopWarning
            self.console?.record(Self.stopWarning, warning: true)
        }
    }
    private func sameSession(as old: VlaGrant) -> Bool {
        client == old.client && runtime == old.runtime && ownedEpoch == old.epoch &&
        console?.manualTransport?.connectionID == old.link.connectionID
    }
    private func errorText(_ code: Int, _ data: Data) -> String {
        if code == 404 { return ManualStatus.explain("not_found") }
        if code == 401 || code == 403 { return "机载 API 凭据无效，请重新连接。" }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let key = object?["error"] as? String ?? "HTTP \(code)"
        let joint = (object?["joint"] as? Int).flatMap { id in status?.joints.first { $0.id == id } }
        return (joint.map { $0.label + " · " } ?? "") + ManualStatus.explain(key)
    }
    private func read() async {
        guard !reading, !busy, !jogging, connected, let runtime, !Task.isCancelled else { return }
        let ticket = generation
        reading = true
        defer { reading = false }
        let started = ContinuousClock.now
        let (code, data) = await forward("/v1/manual/status", Data())
        guard ticket == generation, !busy, connected, !Task.isCancelled else { return }
        guard code == 200, let s = try? ManualStatus.decode(data), s.runtimeId == runtime else {
            status = nil
            if console?.manualVlaBusy == true { console?.stopN17() }
            message = code == 200 ? "关节状态无效，请检查机载版本。" : errorText(code, data)
            return
        }
        if status == nil && !message.contains("停止") { message = "" }
        acceptStatus(s, started: started)
        // PC2 holds the same epoch across the transition. While pending, mode
        // is still off and only this client may renew or release its request.
        guard owns(s) else {
            ownedEpoch = nil
            renewedSample = nil
            lastRenewal = nil
            return
        }
        renewLease(epoch: s.epoch, sample: s.sample)
    }
    private func renewLease(epoch: UInt64, sample: UInt64) {
        guard connected, let runtime, ownedEpoch == epoch, sample > (renewedSample ?? 0),
              let link = console?.manualTransport else { return }
        let owner = client
        let fields: [String: Any] = ["runtime_id": runtime, "epoch": epoch, "sample": sample, "client": owner]
        guard let body = try? JSONSerialization.data(withJSONObject: fields) else { return }
        renewedSample = sample
        lastRenewal = ContinuousClock.now
        // Don't let a delayed acknowledgement stall subsequent status reads.
        // Nothing here can claim an epoch, send a target, or renew a jog.
        Task(priority: .high) { [weak self] in
            guard let self, self.client == owner, self.runtime == runtime, self.ownedEpoch == epoch,
                  self.renewedSample == sample, self.console?.manualTransport?.connectionID == link.connectionID else { return }
            let reply = await self.forward("/v1/manual/keepalive", body)
            if reply.0 != 200, self.client == owner, self.runtime == runtime, self.ownedEpoch == epoch,
               self.renewedSample == sample, !self.busy {
                self.message = self.errorText(reply.0, reply.1)
            }
        }
    }
    private func submit(_ action: String, _ fields: [String: Any]) {
        guard !busy, visible, let s = status, s.runtimeId == runtime else { return }
        let exiting = action == "mode" && fields["mode"] as? String == "off"
        guard !s.switching || (exiting && s.pendingMode != nil) else { return }
        let retaking = action == "retake"
        if retaking {
            guard let mode = fields["mode"] as? String, retakeBlocker(for: mode) == nil else { return }
        } else if s.locked {
            return
        } else if (action != "mode" || exiting) && !owns(s) {
            message = ManualStatus.explain("manual_owned")
            return
        }
        var payload = identifiers(s)
        let takingOver = retaking || (action == "mode" && fields["takeover"] as? Bool == true)
        let nextClient = takingOver ? Self.newClient() : client
        payload["client"] = nextClient
        payload.merge(fields) { _, fresh in fresh }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        busy = true
        message = ""
        generation += 1
        let ticket = generation
        Task { [weak self] in
            guard let self, self.generation == ticket else { return }
            let (code, data) = await self.forward("/v1/manual/" + action, body)
            guard self.generation == ticket else { return }
            if code != 200 {
                self.message = self.errorText(code, data)
            } else if action == "mode" || retaking {
                let ack = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let target = (ack?["pending_mode"] as? String) ?? (ack?["mode"] as? String)
                let requested = fields["mode"] as? String
                self.renewedSample = nil
                self.lastRenewal = nil
                // A smooth exit can retain the mode until the blend finishes.
                // Its acknowledgement must still retire the previous epoch.
                if ack?["accepted"] as? Bool == true, ack?["runtime_id"] as? Int == s.runtimeId,
                   let epoch = (ack?["epoch"] as? NSNumber)?.uint64Value, epoch > 0, epoch != s.epoch,
                   exiting ? (target == "off" || target == s.mode) : target == requested {
                    self.client = nextClient
                    self.ownedEpoch = exiting ? nil : epoch
                } else {
                    self.ownedEpoch = nil
                    self.message = "机载回执与请求不一致，请确认机器人当前模式。"
                }
            }
            try? await Task.sleep(for: .milliseconds(45))
            guard self.generation == ticket else { return }
            self.busy = false
            await self.read()
        }
    }
    func retake(_ mode: String, epoch: UInt64) {
        guard status?.epoch == epoch else { return }
        // PC2 handles alignment. Never replay a target or a held key press.
        submit("retake", ["mode": mode])
    }
    var exitRequest: ManualExitRequest? {
        guard visible, !busy, !jogging, !releasingVla, let s = status,
              console?.manualBlocked == false else { return nil }
        return s.exitRequest(ownsSession: owns(s))
    }
    func exitMode(_ request: ManualExitRequest) {
        guard request == exitRequest else { return }
        submit("mode", request.fields)
    }
    func modeAction(for target: String) -> ManualModeAction {
        guard connected, let s = status, s.runtimeId == runtime, let console else {
            return .blocked("请连接 PC2 并等待关节反馈。")
        }
        if busy { return .blocked(ManualStatus.explain("switching")) }
        if console.exitControl != nil { return .blocked("请先确认或取消退出接管。") }
        if let r = console.snapshot?.recorder, r.recording || r.flushing || r.converting == true {
            return .blocked(ManualStatus.explain("recording_busy"))
        }
        if console.awaitingStop || console.resuming || console.snapshot?.locked == true {
            return .blocked("请先核对急停或故障状态。")
        }
        if console.vlaBusy || releasingVla { return .blocked(ManualStatus.explain("vla_busy")) }
        if console.poseMoving || console.poseConfirmation != nil || console.snapshot?.isReturning == true {
            return .blocked("请先结束摆位或回位。")
        }
        if console.armActivationPending || console.snapshot?.activationPending == true {
            return .blocked("正在启用双臂，请等待机载反馈。")
        }
        if jogging { return .blocked("请先松开方向键并等机器人停稳。") }
        return s.modeAction(for: target, externalOwner: externalOwner)
    }
    func changeMode(_ request: ManualModeRequest) {
        // Only the button that advertised this exact operation can authorize
        // it. A poll may refresh the sample, never the operator's consent.
        guard visible, console?.page == .manual else { return }
        let current = modeAction(for: request.target)
        guard current == .change(request) else {
            message = current.issue ?? ManualStatus.explain("stale_epoch")
            return
        }
        submit("mode", request.fields)
    }
    func setJoint(_ id: Int, degrees: Double) {
        guard degrees.isFinite, status?.controlsUpper == true, status?.visionFollowing != true,
              status?.fingerIsolated(id) != true, status?.modelPositioning != true, status?.vlaEnabled != true,
              !releasingVla, console?.vlaBusy == false,
              status?.joints.first(where: { $0.id == id })?.writable == true else { return }
        submit("joint", ["joint": id, "angle_deg": degrees])
    }
    func move(distance: Double, yaw: Double, lateral: Double = 0) {
        guard !jogging, let s = status, s.canDriveBase, !s.moving,
              hypot(distance, lateral) <= 1, abs(yaw) <= 90,
              distance != 0 || lateral != 0 || yaw != 0 else { return }
        var fields = driveSpeed.fields(for: s)
        fields["distance_m"] = distance
        fields["yaw_deg"] = yaw
        if s.jogSupported == true { fields["lateral_m"] = lateral }
        else if lateral != 0 { return }
        submit("move", fields)
    }

    func sendDeepSeek(_ command: DeepSeekCommand, epoch: UInt64) {
        guard !jogging, let s = status, owns(s), s.epoch == epoch,
              console?.manualMotionBlocked == false, let fields = command.fields(for: s) else { return }
        submit("deepseek", fields)
    }

    private func canJog(_ s: ManualStatus) -> Bool {
        visible && connected && runtime == s.runtimeId && ownedEpoch == s.epoch &&
        s.jogSupported == true && s.canDriveBase &&
        console?.manualMotionBlocked == false
    }

    // Called only on changes to held keys or buttons. A new press starts a new
    // ID. No status change, ordinary keepalive or network retry can start one.
    func setJog(forward: Int, left: Int, turn: Int) {
        guard forward != 0 || left != 0 || turn != 0,
              (-1...1).contains(forward), (-1...1).contains(left), (-1...1).contains(turn),
              let s = status, canJog(s) else {
            stopJog()
            return
        }
        jogAxes = (forward, left, turn)
        guard !jogging, !busy, !s.moving else { return }
        generation += 1 // Discard any earlier ordinary GET still in flight.
        message = ""
        jogging = true
        let started = ContinuousClock.now
        jogTask = Task { [weak self] in await self?.runJog(started: started) }
    }

    func stopJog() {
        guard jogging else { return }
        jogTask?.cancel()
        jogTask = nil
        jogging = false
        jogAxes = (0, 0, 0)
        // A cancelled POST can have reached PC2. Send the matching stop on
        // the original connection even if the local session is being revoked.
        if let release = jogRelease {
            jogRelease = nil
            Task(priority: .high) {
                _ = try? await release.link.manualRequest("/v1/manual/jog", body: release.body)
            }
        }
    }

    private func runJog(started: ContinuousClock.Instant) async {
        // Hold the selected limits for the entire key press, including chords.
        let speed = driveSpeed
        var id: UInt64?
        var previous: UInt64 = 0
        var deadline = started + .milliseconds(190)
        // One in-flight GET / POST pair at a time. Successful jog packets also
        // renew this panel's manual lease. PC2 expires jog input independently.
        while !Task.isCancelled && ContinuousClock.now < deadline {
            let cycle = ContinuousClock.now
            let (code, data) = await forward("/v1/manual/status", Data())
            guard !Task.isCancelled else { return }
            guard code == 200, let s = try? ManualStatus.decode(data), s.runtimeId == runtime else {
                status = nil
                if console?.manualVlaBusy == true { console?.stopN17() }
                message = code == 200 ? "点动反馈无效，请核对机载状态。" : errorText(code, data)
                stopJog()
                return
            }
            guard ContinuousClock.now < deadline, s.sample >= previous else { break }
            acceptStatus(s, started: cycle)
            guard canJog(s), id == nil ? !s.moving : s.jogging == true,
                  let link = console?.manualTransport else { break }
            if s.sample == previous {
                try? await Task.sleep(for: .milliseconds(15))
                continue
            }
            previous = s.sample
            let jogID = id ?? s.sample
            id = jogID
            var fields = identifiers(s)
            fields["jog_id"] = jogID
            func payload(_ forward: Int, _ left: Int, _ turn: Int) -> Data? {
                fields["forward"] = forward
                fields["left"] = left
                fields["turn"] = turn
                return try? JSONSerialization.data(withJSONObject: fields)
            }
            // The priority release stays independent of any optional speed fields.
            guard let zero = payload(0, 0, 0) else { break }
            for (key, value) in speed.fields(for: s) { fields[key] = value }
            guard let command = payload(jogAxes.forward, jogAxes.left, jogAxes.turn),
                  ContinuousClock.now < deadline else { break }
            jogRelease = (link, zero)
            deadline = ContinuousClock.now + .milliseconds(190)
            let reply = await forward("/v1/manual/jog", command)
            guard !Task.isCancelled else { return }
            guard reply.0 == 200 else {
                message = errorText(reply.0, reply.1)
                stopJog()
                return
            }
            guard let ack = (try? JSONSerialization.jsonObject(with: reply.1)) as? [String: Any],
                  ack["accepted"] as? Bool == true, ack["mode"] as? String == s.mode,
                  ack["runtime_id"] as? Int == s.runtimeId,
                  (ack["epoch"] as? NSNumber)?.uint64Value == s.epoch else { break }
            try? await Task.sleep(until: cycle + .milliseconds(70), clock: .continuous)
        }
        guard !Task.isCancelled else { return }
        message = "点动反馈中断或控制状态已变化，请核对机器人并松开按键。"
        stopJog()
    }
    func emergencyStop() { console?.stop() }
}
