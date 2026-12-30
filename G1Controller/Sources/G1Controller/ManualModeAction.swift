// The operator clicks one specific operation. Identity includes the source
// session and hardware state but not the sample, which advances while idle.
struct ManualModeRequest: Hashable {
    let runtimeId: Int
    let epoch: UInt64
    let source, target: String
    let lowLevel: Bool
    let fsm: Int
    let takeover: Bool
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
    func modeAction(for target: String, externalOwner: Bool) -> ManualModeAction {
        guard Self.upperModes.contains(target) || target == "sport", directModes == true,
              target != "sport" || sportSupported == true else {
            return .blocked("请更新 PC2 控制服务后再切换此模式。")
        }
        if locked || emergencyStopActive { return .blocked(Self.explain("locked")) }
        if switching || pendingMode != nil { return .blocked(Self.explain("switching")) }
        if !hardwareKnown { return .blocked(Self.explain("mode_unknown")) }
        if visionFollowing == true || headFollow == true { return .blocked("请先在头显暂停跟随。") }
        if moving || jogging == true { return .blocked("请先停止移动并等机器人停稳。") }
        if deepSeekBusy { return .blocked(Self.explain("deepseek_busy")) }
        if vlaActive == true || vlaEnabled == true { return .blocked(Self.explain("vla_busy")) }
        if modelPositioning == true { return .blocked(Self.explain("model_positioning")) }

        // A paused headset can explicitly hand off upper/mobile. Never turn
        // another Mac or API session into an implicit ownership transfer.
        if externalOwner || visionOwnsMode == true {
            guard externalOwner, visionOwnsMode == true, ["upper", "mobile"].contains(mode) else {
                return .blocked(Self.explain("manual_owned"))
            }
            guard ["upper", "mobile"].contains(target) else {
                return .blocked("请先从头显接管上肢，再切换全身模式。")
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
                                         confirmation: confirmation))
    }
}
