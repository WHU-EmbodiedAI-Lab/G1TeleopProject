import Foundation

/// Mac-side ceilings also apply to authenticated loopback clients. PC2
/// enforces its own bounds and the exact limits on every accepted request.
struct ManualDriveLimits {
    static let linearKey = "g1.manual.speedMS"
    static let turnKey = "g1.manual.turnDegS"
    static let travelKey = "g1.manual.deepseekDistanceM"
    static let defaultTravel = 0.20
    let speed: ManualDriveSpeed
    let maxTravel: Double

    init(linear: Double, turn: Double, travel: Double) {
        speed = ManualDriveSpeed(linear: min(0.30, max(0.06, (linear * 100).rounded() / 100)),
                                 turn: min(35, max(7, turn.rounded())))
        maxTravel = min(1, max(0.05, (travel * 20).rounded() / 20))
    }

    init(defaults: UserDefaults = .standard) {
        self.init(linear: defaults.object(forKey: Self.linearKey) as? Double ?? ManualDriveSpeed().linear,
                  turn: defaults.object(forKey: Self.turnKey) as? Double ?? ManualDriveSpeed().turn,
                  travel: defaults.object(forKey: Self.travelKey) as? Double ?? Self.defaultTravel)
    }

    func checkedRequest(_ data: Data) -> Data? {
        struct Request: Decodable {
            let speedMS, turnDegS, maxTravelM: Double
        }
        // Validate exactly what is forwarded, including for repeated JSON keys.
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = try? JSONSerialization.data(withJSONObject: object),
              let request = try? decoder.decode(Request.self, from: body),
              (0.06...speed.linear).contains(request.speedMS),
              (7...speed.turn).contains(request.turnDegS),
              (0.05...maxTravel).contains(request.maxTravelM) else { return nil }
        return body
    }
}

/// One natural-language instruction with operator-selected hard limits.
/// The API key and the model reply never pass through the Mac.
struct DeepSeekCommand {
    let instruction: String
    let speed: ManualDriveSpeed
    let maxTravel: Double

    func fields(for state: ManualStatus) -> [String: Any]? {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state.canRequestDeepSeek, !text.isEmpty, text.utf8.count <= 512,
              !text.utf8.contains(where: { $0 < 32 || $0 == 127 }),
              (0.05...1).contains(maxTravel),
              (0.06...0.30).contains(speed.linear), speed.linear <= (state.maxSpeedMS ?? 0.30),
              (7...35).contains(speed.turn), speed.turn <= (state.maxTurnDegS ?? 35) else { return nil }
        return ["instruction": text, "speed_m_s": speed.linear,
                "turn_deg_s": speed.turn, "max_travel_m": maxTravel]
    }
}

extension ManualStatus {
    var deepSeekNotice: String {
        switch deepseekState {
        case "pending": return "DeepSeek 正在解析指令，可随时取消。"
        case "moving": return "正在执行 DeepSeek 移动指令。"
        case "completed": return "本次移动已结束。"
        case "cancelled": return "已取消本次指令。"
        case "rejected": return "指令被拒绝，请检查距离上限和动作描述。"
        case "failed": return "DeepSeek 请求失败，请检查机载配置和网络。"
        case "expired": return "指令已过期，已取消本次请求。"
        case "travel_limit": return "已达到单次距离上限，已请求停步。"
        case "stopped": return "已停止本次指令。"
        default: break
        }
        if deepseekAvailable != true { return "机载端未启用 DeepSeek。" }
        if headFollow == true { return "请先在 Vision Pro 关闭跟随移动。" }
        return "指令文本将发送给 DeepSeek。请核对限速与限距，清场后再执行。"
    }
}
