// The operator clicks one specific operation. Identity includes the source
// session and hardware state but not the sample, which advances while idle.
struct ManualModeRequest: Hashable {
    let runtimeId: Int
    let epoch: UInt64
    let source, target: String
    let lowLevel: Bool
    let fsm: Int
    let takeover: Bool
    let modeControlV2: Bool
    let confirmation: ManualStatus.Confirmation

    var title: String {
        switch confirmation {
        case .ordinary: return takeover ? "从头显接管" : "直接切换"
        case .grounded: return takeover ? "确认着地，站立并接管" : "确认着地并站立"
        case .suspended: return takeover ? "确认悬挂并接管" : "确认悬挂并切换"
        }
    }

    var fields: [String: Any] {
        var result: [String: Any] = ["mode": target, "direct": true]
        if takeover { result["takeover"] = true }
        if confirmation != .ordinary { result["supported"] = true }
        if confirmation == .grounded { result["grounded"] = true }
        return result
    }
}

// Bind a cancel click to the pending transition it displayed. PC2 can
// complete entry without changing epoch, so an epoch alone isn't enough.
struct ManualExitRequest: Hashable {
    let runtime: Int
    let epoch: UInt64
    let mode: String
    let pendingMode: String?
    let modeControlV2: Bool
    let returnArms: Bool

    var fields: [String: Any] {
        var fields: [String: Any] = ["mode": "off"]
        if pendingMode != nil && modeControlV2 { fields["cancel_pending"] = true }
        return fields
    }
}

enum ManualModeAction: Hashable {
    case change(ManualModeRequest)
    case current
    case blocked(String)

    var issue: String? {
        if case let .blocked(text) = self { return text }
        return nil
    }
    var request: ManualModeRequest? {
        if case let .change(request) = self { return request }
        return nil
    }
}

extension ManualStatus {
    var activityBlocker: String? {
        if visionFollowing == true || headFollow == true { return "请先在头显暂停跟随。" }
        if moving || jogging == true { return "请先停止移动并等机器人停稳。" }
        if deepSeekBusy { return Self.explain("deepseek_busy") }
        if vlaActive == true || vlaEnabled == true { return Self.explain("vla_busy") }
        if modelPositioning == true { return Self.explain("model_positioning") }
        return nil
    }

    func exitRequest(ownsSession: Bool) -> ManualExitRequest? {
        guard ownsSession, inSession, !locked, !emergencyStopActive, visionOwnsMode != true,
              pendingMode != nil || (!switching && activityBlocker == nil) else { return nil }
        return ManualExitRequest(runtime: runtimeId, epoch: epoch, mode: mode, pendingMode: pendingMode,
                                 modeControlV2: modeControlV2 == true,
                                 returnArms: smoothExitSupported == true && !lowLevel && controlsUpper)
    }

    func modeAction(for target: String, externalOwner: Bool) -> ManualModeAction {
        guard Self.upperModes.contains(target) || target == "sport", directModes == true,
              target != "sport" || sportSupported == true else {
            return .blocked("请更新 PC2 控制服务后再切换此模式。")
        }
        if locked || emergencyStopActive { return .blocked(Self.explain("locked")) }
        if switching || pendingMode != nil { return .blocked(smoothing ? detail : Self.explain("switching")) }
        if !hardwareKnown { return .blocked(Self.explain("mode_unknown")) }
        if let issue = activityBlocker { return .blocked(issue) }
        if mode != "off" && !ready { return .blocked("正在等待当前模式就绪，请核对机载反馈。") }

        // Never turn another Mac or API session into an implicit transfer.
        if externalOwner || visionOwnsMode == true {
            guard externalOwner, visionOwnsMode == true, mode != "off" else {
                return .blocked(Self.explain("manual_owned"))
            }
            let legacyModes = ["upper", "mobile"]
            if modeControlV2 != true && !(legacyModes.contains(mode) && legacyModes.contains(target)) {
                return .blocked("旧版 PC2 只允许在两种上肢模式间从头显接管。请更新机载服务。")
            }
            guard canTakeoverVision == true else {
                return .blocked("请暂停头显跟随并停稳，等待 PC2 允许接管。")
            }
        } else if target == mode {
            return .current
        }
        let confirmation = confirmation(for: target)
        if confirmation == .grounded && standbyReady != true { return .blocked(standingCheck) }
        return .change(ManualModeRequest(runtimeId: runtimeId, epoch: epoch, source: mode, target: target,
                                         lowLevel: lowLevel, fsm: fsm, takeover: externalOwner,
                                         modeControlV2: modeControlV2 == true,
                                         confirmation: confirmation))
    }
}
