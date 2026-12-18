import Foundation

extension Snapshot {
    var independentVision: Bool { visionIndependent == true && mode == .vision }

    var isReturning: Bool {
        !locked && (returning ?? (reason == "vision_return"))
    }

    var stopAcknowledgement: String? {
        guard locked else { return nil }
        switch reason {
        case "vision_stop_emergency": return "机载端已接收急停（来自 Vision Pro）"
        case "mac_stop": return "机载端已接收急停（来自 Mac）"
        default: return nil
        }
    }

    private var returnTarget: String {
        switch homeCustom {
        case true: "自定义回位姿态"
        case false: "本次开机首次启用前的姿态"
        case nil: "目标姿态"
        }
    }

    var validRuntime: Int? {
        guard let runtimeId, (1..<(1 << 53)).contains(runtimeId) else { return nil }
        return runtimeId
    }

    // Report motion and hold confirmation independently of stop acceptance.
    var armActivity: String {
        if !ready { return "关节反馈已过期" }
        if isReturning { return homeCustom == true ? "双臂正回到自定义姿态" : "双臂回位中" }
        if active == false { return visionFollowing ? "等待控制器就绪" : "控制器待命" }
        if mode == .vision && trackingHold == true {
            return holdConfirmed ? "追踪中断 · 持位已确认" : "追踪中断 · 等待持位"
        }
        if visionFollowing && trackingRecovery == true { return "平滑恢复跟随中" }
        if visionFollowing {
            if runtimeReady == false { return "控制器初始化中" }
            return reason == "vision_start" ? "等待跟随目标" : "正在跟随 Vision Pro"
        }
        if apiOnline { return "正在接收 API 目标" }
        if holdConfirmed { return "双臂持位已确认" }
        return "等待持位反馈"
    }

    var authorityHint: String {
        if reason == "arm_feedback_expired" { return "机载关节反馈过期，请现场核验双臂状态。" }
        if reason == "maintenance_lock" { return "机载端处于维护停机状态，请现场核查。" }
        if reason == "mac_timeout" { return "机载端报告连接超时，已停止接收动作。" }
        if fatal == true { return "控制器异常，请现场核验并安排维护。" }
        if reason == "return_timeout" { return "回位超时，未确认到达\(returnTarget)。请现场核验双臂状态。" }
        if locked {
            if reason == "tracking_lost" { return "头显追踪中断，已停止接收动作。" }
            if let stopAcknowledgement {
                if canResume == true && ready && restartPending != true {
                    return "\(stopAcknowledgement)。可在 Vision Pro 点「恢复待命」，跟随需重新启动。"
                }
                return "\(stopAcknowledgement)，双臂状态以实测反馈为准。"
            }
            return "机载端已停止接收动作，请现场核查。"
        }
        if isReturning { return "双臂正在回到\(returnTarget)。" }
        if !ready { return "等待有效关节反馈。" }
        if runtimeReady == false && (active == true || visionFollowing) { return "机载程序正在初始化。" }
        switch mode {
        case .hold:
            if active == false { return "控制器尚未启用。" }
            return holdConfirmed ? "双臂正在持位。" : "等待双臂持位反馈。"
        case .vision:
            if trackingHold == true {
                return visionFollowing ? "短暂丢帧，双臂停止追赶旧目标。追踪稳定后将平滑恢复。" :
                    "跟随已暂停，恢复追踪后请在头显重新准备双手。"
            }
            if visionFollowing {
                if trackingRecovery == true { return "已恢复追踪，双臂正在从暂停位置逐渐跟随。" }
                return independentVision ? "Vision Pro 正在独立跟随。断开 Mac 不会中断跟随。" : "正在跟随 Vision Pro。"
            }
            switch reason {
            case "vision_resume": return "Vision Pro 已恢复待命。重新准备双手后可启动跟随。"
            case "api_timeout": return "上一个 API 目标已超时。"
            case "vision_home":
                return holdConfirmed ? "已回到\(returnTarget)。" : "回位指令已结束，等待持位确认。"
            case "vision_return_rejected": return "机载端未接受回位请求。"
            case "vision_return_unsettled": return "双臂未停稳，未开始回位。"
            case "vision_return_cancelled": return "已取消回位。"
            case "vision_stop": return "头显跟随已暂停。"
            case "tracking_lost": return "头显追踪曾中断，跟随已暂停。"
            case "vision_timeout", "ik_timeout", "stale_ik": return "跟随目标已过期。"
            default: return independentVision ? "Vision Pro 可独立遥操，无需保持 Mac 连接。" : "等待头显发起跟随。"
            }
        case .api:
            if apiOnline { return "正在接收 API 目标。" }
            return reason == "api_timeout" ? "上一个 API 目标已超时。" : "暂无 API 目标。"
        case .stopped: return "机载端已停止接收动作。"
        }
    }
}
