import SwiftUI

enum TactileContext {
    case live
    case playback(recorded: Bool)

    var historical: Bool {
        if case .playback = self { return true }
        return false
    }
}

/// The high byte advances with packets, independently of finger health.
struct TactileStatus: Equatable {
    let word: UInt16
    var packet: UInt16 { word >> 8 }
    var flags: UInt16 { word & 0xff }
    var sustained: Bool { flags == 4 }
    var faulty: Bool { flags != 0 && !sustained }

    var reason: String {
        var messages = [String]()
        if flags & 1 != 0 { messages.append("原始值异常") }
        if flags & 2 != 0 { messages.append("原始数据未更新") }
        if flags & 4 != 0 { messages.append("单通道持续触发超过 10 秒") }
        if flags & 0xf8 != 0 { messages.append(String(format: "未知标志 0x%02X", Int(flags & 0xf8))) }
        return messages.isEmpty ? "正常" : messages.joined(separator: "、")
    }

    var label: String {
        let hex = String(format: "0x%04X", Int(word))
        return "状态 \(hex) · 包序号 \(packet) · " + (sustained ? "持续触发" : faulty ? "异常" : "正常")
    }
}

/// Timeout samples have their own storage and are never promoted into the
/// normal summary or raw channel arrays, even when the reference value is zero.
struct TactileReference {
    let channels: [UInt32]
    var summary: UInt32 { channels[0] }
    var hasSignal: Bool {
        // Direction fields (6...8) are not force or proximity measurements.
        channels[0..<6].contains { $0 != 0 } || channels[9..<12].contains { $0 != 0 }
    }

    init?(_ raw: [Double]) {
        guard let counts = TactileSide.timeoutCounts(raw) else { return nil }
        channels = counts
    }
}

/// One side of one sample. Only the declared source determines the channel
/// layout. A missing measurement never becomes a zero or a motor reading.
struct TactileSide {
    static func timeoutCounts(_ raw: [Double]) -> [UInt32]? {
        guard let first = raw.first else { return nil }
        return Source.capacitive.counts(raw, summary: first)
    }

    enum Source: String {
        case capacitive = "stark_get_touch_status.normal_force1"
        case pressure = "PressureDetailedItem.peak9"
        case simulation
        case legacy

        var meaning: String {
            switch self {
            case .capacitive: return "电容型 · 摘要取法向力 1"
            case .pressure: return "压力型 · 摘要取九点最大值"
            case .simulation: return "模拟百分比"
            case .legacy: return "历史摘要 · 来源未核实"
            }
        }

        var groups: [(name: String, indices: Range<Int>)] {
            switch self {
            case .capacitive:
                return [("法向力", 0..<3), ("切向力", 3..<6), ("切向方向", 6..<9),
                        ("自接近", 9..<11), ("互接近", 11..<12)]
            case .pressure: return [("压力 1–3", 0..<3), ("压力 4–6", 3..<6), ("压力 7–9", 6..<9)]
            default: return []
            }
        }

        func counts(_ raw: [Double], summary: Double) -> [UInt32]? {
            guard self == .capacitive || self == .pressure,
                  raw.count == (self == .capacitive ? 12 : 9),
                  raw.enumerated().allSatisfy({ index, value in
                      index < 9 ? UInt16(exactly: value) != nil : UInt32(exactly: value) != nil
                  }),
                  (self == .capacitive ? raw.first : raw.max()) == summary else { return nil }
            return raw.map { UInt32($0) }
        }
    }

    enum State: String {
        case absent = "未收到数据"
        case invalid = "数据无效"
        case expired = "已过期"
        case available = "有数据"
        case statusOnly = "仅状态"
        case referenceOnly = "仅参考"
    }

    let title: String
    let age: Double?
    let aggregateAge: Bool
    let stamp: Int64?
    let sourceName: String?
    private(set) var source = Source.legacy
    private(set) var state = State.absent
    private(set) var values = [String?](repeating: nil, count: 5)
    private(set) var channels = [[UInt32]?](repeating: nil, count: 5)
    private(set) var invalidFingers = Set<Int>()
    private(set) var statuses = [TactileStatus?](repeating: nil, count: 5)
    private(set) var references = [TactileReference?](repeating: nil, count: 5)
    var hasSample: Bool { state == .available || state == .statusOnly || state == .referenceOnly }
    var sustained: [Int] { statuses.indices.filter { statuses[$0]?.sustained == true } }
    var referenceCount: Int { references.compactMap { $0 }.count }
    var faults: [Int] { statuses.indices.filter { statuses[$0]?.faulty == true } }
    var count: Int { values.compactMap { $0 }.count }

    init(_ point: TapePoint?, left: Bool, simulated: Bool, context: TactileContext) {
        title = left ? "左手" : "右手"
        let readings = left ? point?.touchLeft : point?.touchRight
        let raw = left ? point?.touchRawLeft : point?.touchRawRight
        let reportedWords = left ? point?.touchStatusLeft : point?.touchStatusRight
        let timeout = left ? point?.touchTimeoutLeft : point?.touchTimeoutRight
        let sideAge = left ? point?.touchLeftAgeMs : point?.touchRightAgeMs
        aggregateAge = sideAge == nil && (readings != nil || reportedWords != nil) && point?.touchAgeMs != nil
        age = sideAge ?? (aggregateAge ? point?.touchAgeMs : nil)
        stamp = left ? point?.touchLeftNs : point?.touchRightNs
        sourceName = Self.name(point?.touchSource, left: left)
        if let age, !(0..<250).contains(age) {
            state = age.isFinite && age >= 250 ? .expired : .invalid
            return
        }
        guard readings != nil || raw != nil || reportedWords != nil else { return }
        state = .invalid
        guard readings == nil || readings?.count == 5, context.historical || age != nil else { return }
        let kind = sourceName.flatMap(Source.init(rawValue:)) ?? .legacy
        let unit = point?.touchUnit
        switch kind {
        case .simulation:
            guard simulated, unit == "%" else { return }
        case .capacitive, .pressure:
            guard !simulated, unit == "raw_count",
                  raw?.count == 5 || (raw == nil && (context.historical || reportedWords != nil)) else { return }
        case .legacy:
            guard context.historical, reportedWords == nil else { return }
        }
        let words = kind == .capacitive ? reportedWords : nil
        if let words {
            guard words.count == 5 else { return }
            statuses = words.map { $0.map(TactileStatus.init(word:)) }
        }
        source = kind
        for i in 0..<5 {
            if words != nil {
                guard let status = statuses[i] else { continue }
                if status.sustained {
                    if readings?[i] == nil, raw?[i] == nil,
                       let timeout, timeout.count == 5, let row = timeout[i] {
                        references[i] = TactileReference(row)
                    }
                    continue
                }
                guard !status.faulty else { continue }
            }
            guard let value = readings?[i], value.isFinite else { continue }
            switch kind {
            case .simulation:
                if (0...100).contains(value) { values[i] = String(format: "%.1f%%", value) }
            case .legacy:
                values[i] = UInt32(exactly: value).map { String($0) } ?? String(value)
            case .capacitive, .pressure:
                guard let summary = UInt16(exactly: value), raw != nil || context.historical
                else { invalidFingers.insert(i); continue }
                if let raw {
                    guard let row = raw[i], let counts = kind.counts(row, summary: value) else {
                        invalidFingers.insert(i)
                        continue
                    }
                    channels[i] = counts
                }
                values[i] = String(summary)
            }
        }
        if count > 0 { state = .available }
        else if referenceCount > 0 { state = .referenceOnly }
        else if statuses.contains(where: { $0 != nil }) { state = .statusOnly }
    }

    static func name(_ source: String?, left: Bool) -> String? {
        guard let source = source?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty else { return nil }
        if !source.contains("=") { return source }
        let key = left ? "left" : "right"
        let matches = source.split(separator: ",").compactMap { pair -> String? in
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == key ? parts[1] : nil
        }
        return matches.count == 1 ? matches.first : nil
    }

    var ageLabel: String {
        guard let age, age.isFinite, age >= 0 else { return "时效未知" }
        // Avoid rounding a still valid 249.999 ms sample to the expiry limit.
        let text = age < 250 && age >= 249.95 ? "<250 ms" : String(format: "%.1f ms", age)
        return (aggregateAge ? "合并最大 " : "") + text
    }
}

/// The overview and the optional raw channels always reference the same sample.
/// The selected finger survives a brief interruption or a timeline seek.
struct TactileReadings: View {
    private static let fingers = ["拇指", "食指", "中指", "无名指", "小指"]
    private let left: TactileSide
    private let right: TactileSide
    private let context: TactileContext
    @State private var finger = 1

    init(point: TapePoint?, simulated: Bool, context: TactileContext) {
        self.context = context
        left = TactileSide(point, left: true, simulated: simulated, context: context)
        right = TactileSide(point, left: false, simulated: simulated, context: context)
    }

    private var count: Int { left.count + right.count }
    private var hardware: Bool {
        [left, right].contains { $0.source == .capacitive || $0.source == .pressure }
    }

    private var faults: Int { left.faults.count + right.faults.count }
    private var sustained: Int { left.sustained.count + right.sustained.count }
    private var referenceCount: Int { left.referenceCount + right.referenceCount }

    private var status: String {
        if hardware {
            let missing = sustained - referenceCount
            return "有效 \(count)/10 · 参考 \(referenceCount) · 其他异常 \(faults)" +
                (missing > 0 ? " · 仅状态 \(missing)" : "")
        }
        if count > 0 {
            let unit = left.source == .simulation || right.source == .simulation ? "模拟百分比" : "历史摘要"
            return "\(unit) · \(count)/10 有值"
        }
        if left.hasSample || right.hasSample { return "已收到状态，暂无有效读数" }
        if left.state == .expired || right.state == .expired { return "触觉数据已过期" }
        if left.state == .invalid || right.state == .invalid { return "未收到有效触觉数据" }
        switch context {
        case .live: return "未收到触觉数据"
        case .playback(let recorded): return recorded ? "此时无触觉采样" : "未录制触觉"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("指尖触觉", systemImage: "hand.tap").font(.headline)
                Spacer()
                Text(status).font(.caption).foregroundStyle(faults > 0 || sustained > 0 ? Color.orange : .secondary)
            }
            if left.hasSample || right.hasSample {
                HStack(spacing: 5) {
                    VStack(spacing: 5) {
                        Text("手指").foregroundStyle(.secondary)
                        Text("左手").foregroundStyle(.blue)
                        Text("右手").foregroundStyle(.teal)
                    }.fontWeight(.medium).frame(width: 34)
                    ForEach(Self.fingers.indices, id: \.self) { i in
                        if hardware {
                            Button { finger = i } label: { column(i) }
                                .buttonStyle(.plain)
                                .help("查看" + Self.fingers[i] + "的原始通道")
                        } else {
                            column(i)
                        }
                    }
                }
                .font(.callout).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                if sustained > 0 { sustainedReport }
                if faults > 0 {
                    faultReport(left)
                    faultReport(right)
                }
                if hardware {
                    HStack {
                        Text(Self.fingers[finger] + " · 原始通道").fontWeight(.medium)
                        Spacer()
                        Text("点选上方手指切换 · 计数未经力学校准").foregroundStyle(.secondary)
                    }.font(.caption)
                }
                HStack(alignment: .top, spacing: 14) {
                    details(left)
                    Divider()
                    details(right)
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func referenceNames(signal: Bool?) -> String {
        [left, right].compactMap { side -> String? in
            let names = side.sustained.filter { side.references[$0]?.hasSignal == signal }
                .map { Self.fingers[$0] }
            return names.isEmpty ? nil : side.title + names.joined(separator: "、")
        }.joined(separator: "，")
    }

    private var sustainedReport: some View {
        let active = referenceNames(signal: true)
        let quiet = referenceNames(signal: false)
        let missing = referenceNames(signal: nil)
        return VStack(alignment: .leading, spacing: 3) {
            Text("持续触发超过 10 秒 · 仅参考").fontWeight(.semibold).foregroundStyle(.orange)
            if !active.isEmpty { Text(active + "有压力或接近信号，请检查是否被遮挡或受压。") }
            if !quiet.isEmpty { Text(quiet + "的压力和接近通道均为零，请检查传感器基线。") }
            if !missing.isEmpty { Text(missing + "仅有状态字，无可用参考读数。") }
        }
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 9).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private func faultReport(_ side: TactileSide) -> some View {
        // Group matching flags, not the full words: packets can differ.
        let groups = Dictionary(grouping: side.faults, by: { side.statuses[$0]?.flags ?? 0 })
        ForEach(groups.keys.sorted(), id: \.self) { flags in
            let indices = groups[flags] ?? []
            let names = indices.map { Self.fingers[$0] }.joined(separator: "、")
            let reason = TactileStatus(word: flags).reason
            Text(side.title + names + " · " + reason)
                .font(.caption.weight(.medium)).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func column(_ index: Int) -> some View {
        let background = hardware && finger == index ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.055)
        let lhs = spokenValue(left, index)
        let rhs = spokenValue(right, index)
        return VStack(spacing: 5) {
            Text(Self.fingers[index]).fontWeight(.medium)
            value(left, index)
            value(right, index)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 5)
        .background(background, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.fingers[index])
        .accessibilityValue("左手 " + lhs + "，右手 " + rhs)
    }

    private func spokenValue(_ side: TactileSide, _ index: Int) -> String {
        if let ref = side.references[index] { return "持续触发，仅参考 " + String(ref.summary) }
        if let status = side.statuses[index], status.flags != 0 { return status.reason }
        return side.values[index] ?? "无数据"
    }

    @ViewBuilder private func value(_ side: TactileSide, _ index: Int) -> some View {
        if let ref = side.references[index] {
            Text("参考 " + String(ref.summary)).fontWeight(.bold).foregroundStyle(.orange)
        } else if side.statuses[index]?.sustained == true {
            Text("持续触发").foregroundStyle(.orange)
        } else if let status = side.statuses[index], status.faulty {
            Text("异常").foregroundStyle(.orange).help(status.reason)
        } else {
            Text(side.values[index] ?? "—")
                .foregroundStyle(side.values[index] == nil ? Color.secondary : .primary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(forceTint(side.values[index]) ?? Color.clear,
                            in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// Green to yellow to red with contact force. Zero or missing readings
    /// stay untinted.
    private func forceTint(_ text: String?) -> Color? {
        guard let text, let value = Double(text.replacingOccurrences(of: "%", with: "")),
              value > 0 else { return nil }
        let ratio = min(max(value / 100.0, 0), 1)
        if ratio < 0.34 { return Color.green.opacity(0.14 + 0.30 * ratio / 0.34) }
        if ratio < 0.67 { return Color.yellow.opacity(0.18 + 0.32 * (ratio - 0.34) / 0.33) }
        return Color.red.opacity(0.22 + 0.36 * (ratio - 0.67) / 0.33)
    }

    private func details(_ side: TactileSide) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(side.title).fontWeight(.semibold)
                Spacer()
                if side.hasSample || side.state == .expired {
                    Text(side.ageLabel).monospacedDigit().foregroundStyle(.secondary)
                        .help(side.stamp.map { "机载单调时钟 \($0) ns" } ?? "未记录机载采样时刻")
                }
            }
            if side.hasSample {
                Text(side.source.meaning).fontWeight(.medium)
                if let name = side.sourceName {
                    Text(name).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.75).help(name).textSelection(.enabled)
                }
                if let status = side.statuses[finger] {
                    Text(status.label).monospacedDigit()
                        .foregroundStyle(status.flags != 0 ? Color.orange : .secondary)
                }
                if let reference = side.references[finger] {
                    Text("持续触发 · 仅参考  " + String(reference.summary))
                        .fontWeight(.bold).monospacedDigit().foregroundStyle(.orange)
                }
                if let row = side.channels[finger] ?? side.references[finger]?.channels {
                    Grid(horizontalSpacing: 4, verticalSpacing: 3) {
                        ForEach(side.source.groups, id: \.name) { group in
                            GridRow {
                                Text(group.name).foregroundStyle(.secondary).gridColumnAlignment(.leading)
                                ForEach(group.indices, id: \.self) { i in
                                    Text(String(row[i])).frame(maxWidth: .infinity, alignment: .trailing)
                                        .lineLimit(1).minimumScaleFactor(0.75)
                                }
                            }
                        }
                    }.monospacedDigit().textSelection(.enabled)
                } else if side.statuses[finger]?.sustained == true {
                    Text("此指未记录可用的参考通道").foregroundStyle(.secondary)
                } else if side.statuses[finger]?.faulty == true {
                    Text("异常指无有效通道读数").foregroundStyle(.secondary)
                } else if side.source == .capacitive || side.source == .pressure {
                    Text(side.invalidFingers.contains(finger) ? "该指通道无效" :
                            (side.values[finger] == nil ? "该指无数据" : "此采样仅有摘要"))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(side.state == .absent && context.historical ? "此侧无记录" : side.state.rawValue)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
