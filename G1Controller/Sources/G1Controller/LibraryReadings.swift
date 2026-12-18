import SwiftUI

/// Read only the selected recording's sample. Never substitute current device
/// feedback, neutral joint angles or motor position for missing touch data.
struct LibraryReadings: View {
    let playhead: LibraryPlayhead
    let tape: Tape

    var body: some View {
        LibraryReadout(sample: playhead.sample, tape: tape)
    }
}

private struct LibraryReadout: View {
    let sample: TapePoint?
    let tape: Tape
    @AppStorage("g1.library.radians") private var radians = false
    @State private var showExtras = false

    private var joints: [Double]? {
        guard let values = sample?.joints, values.count == 29 else { return nil }
        return values
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LibraryHandReadings(motors: RecordedHandPositions(sample), recorded: tape.handCount > 0)
                .equatable()
            HStack(spacing: 8) {
                Label("关节角", systemImage: "figure.stand").font(.headline)
                Text(jointStatus).font(.caption).foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(1)
                Spacer(minLength: 4)
                Picker("角度单位", selection: $radians) {
                    Text("度").tag(false)
                    Text("弧度").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                .frame(width: 110)
            }
            jointTable
            TactileReadings(point: sample, simulated: tape.simulated,
                            context: .playback(recorded: tape.touchCount > 0 || (tape.touchStatusCount ?? 0) > 0))
                .padding(10)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary, lineWidth: 0.75))
            DisclosureGroup(isExpanded: $showExtras) {
                extras
            } label: {
                Text("采样信息").font(.callout.weight(.medium))
            }
            Divider()
        }
    }

    private var jointStatus: String {
        guard let joints else { return tape.jointCount == 0 ? "未录制关节角" : "此时无关节采样" }
        let count = joints.filter(\.isFinite).count
        return "\(count) 轴 · 采样 " + LibraryTime.string(sample?.t ?? 0, precise: true)
    }

    private var jointTable: some View {
        VStack(spacing: 7) {
            HStack(alignment: .top, spacing: 13) {
                paired("双臂", labels: JointList.arms, pairs: LibraryAxisPair.arms)
                Divider()
                paired("双腿", labels: JointList.names, pairs: LibraryAxisPair.legs)
            }
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 6) {
                Text("腰部").foregroundStyle(.secondary)
                ForEach(0..<3, id: \.self) { index in
                    HStack(spacing: 5) {
                        Text(["偏航", "滚转", "俯仰"][index]).foregroundStyle(.secondary)
                        reading(12 + index).frame(maxWidth: 78)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .font(.callout).monospacedDigit()
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary, lineWidth: 0.75))
    }

    private func paired(_ title: String, labels: [String], pairs: [LibraryAxisPair]) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text(title).frame(width: 56, alignment: .leading)
                Text("左").frame(maxWidth: .infinity, alignment: .trailing)
                Text("右").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            ForEach(pairs) { pair in
                HStack(spacing: 8) {
                    Text(labels[pair.row]).frame(width: 56, alignment: .leading)
                    reading(pair.left).id(pair.left)
                    reading(pair.right).id(pair.right)
                }
                .frame(height: 17).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func reading(_ index: Int) -> some View {
        let value = joints?[index]
        let limits = Part.axes.indices.contains(index) ? Part.axes[index].limits : nil
        let angle = value.flatMap { $0.isFinite ? $0 : nil }
        return LibraryAngle(index: index, angle: angle, limits: limits, radians: radians).equatable()
    }

    private var extras: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let sample {
                let stamp = LibraryTime.string(sample.t, precise: true)
                let mode = sample.mode.flatMap(Mode.init(rawValue:))?.title ?? sample.mode ?? "—"
                Text("采样时间 \(stamp)  ·  模式 \(mode)  ·  设备计数 \(sample.tick.map { String($0) } ?? "—")")
                Text("反馈延迟 \(age(sample.feedbackAgeMs))  ·  手部 \(age(sample.handAgeMs))  ·  触觉 \(age(sample.touchAgeMs))")
            } else {
                Text("当前时间点没有传感器采样。").foregroundStyle(.secondary)
            }
        }
        .font(.caption).monospacedDigit()
        .padding(.vertical, 6)
    }

    private func age(_ ms: Double?) -> String {
        guard let ms, ms.isFinite, ms >= 0 else { return "—" }
        return String(format: "%.0f ms", ms)
    }
}

/// SDK indices uniquely identify each cell, including the two columns of
/// the same joint and the two tables visible side by side.
struct LibraryAxisPair: Identifiable {
    let row: Int
    let left: Int
    let right: Int
    var id: Int { left }

    static let arms = (0..<7).map { LibraryAxisPair(row: $0, left: 15 + $0, right: 22 + $0) }
    static let legs = (0..<6).map { LibraryAxisPair(row: $0, left: $0, right: 6 + $0) }
}

struct RecordedHandPositions: Equatable {
    let left: [Double]?
    let right: [Double]?

    init(_ sample: TapePoint?) {
        func valid(_ values: [Double]?) -> [Double]? {
            guard let values, values.count == 6, values.allSatisfy({ (0...1).contains($0) }),
                  sample?.handAgeMs.map({ (0..<250).contains($0) }) != false else { return nil }
            return values
        }
        left = valid(sample?.handLeft)
        right = valid(sample?.handRight)
    }

    func label(recorded: Bool) -> String {
        switch (left, right) {
        case (nil, nil): return recorded ? "此时无有效电机采样" : "未录制电机位置"
        case (nil, _): return "位置 0–1 · 左手无数据"
        case (_, nil): return "位置 0–1 · 右手无数据"
        default: return "归一化位置 0–1"
        }
    }
}

private struct LibraryHandReadings: View, Equatable {
    let motors: RecordedHandPositions
    let recorded: Bool
    private static let names = ["拇指弯曲", "拇指辅助", "食指", "中指", "无名指", "小指"]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("灵巧手电机", systemImage: "hand.point.up.left").font(.headline)
                Text(motors.label(recorded: recorded)).font(.caption).foregroundStyle(.secondary)
            }
            if motors.left != nil || motors.right != nil {
                LibraryMatrix(labels: Self.names) { left, index in
                    if let value = (left ? motors.left : motors.right)?[index] {
                        Text(String(format: "%.3f", value))
                            .fontWeight(.medium).minimumScaleFactor(0.75)
                            .accessibilityLabel((left ? "左手" : "右手") + Self.names[index])
                            .accessibilityValue(String(format: "%.3f", value))
                    } else {
                        Text("—").foregroundStyle(.secondary).accessibilityLabel("无数据")
                    }
                }
            }
        }
    }
}

private struct LibraryAngle: View, Equatable {
    let index: Int
    let angle: Double?
    let limits: [Double]?
    let radians: Bool

    private var text: String {
        if let angle { return radians ? String(format: "%.3f", angle) : angle.angle }
        return "—"
    }

    private var position: Double? {
        guard let angle, let limits, limits.count == 2, limits[1] > limits[0] else { return nil }
        return (angle - limits[0]) / (limits[1] - limits[0])
    }

    var body: some View {
        let text = self.text
        let outside = position.map { !(0...1).contains($0) } ?? false
        let tint = outside ? Color.orange : Color.accentColor
        HStack(spacing: 5) {
            if let position {
                GeometryReader { proxy in
                    let width = max(0, proxy.size.width - 3)
                    Capsule().fill(tint.opacity(0.14)).frame(height: 3)
                        .frame(maxHeight: .infinity)
                    Capsule().fill(tint.opacity(0.82)).frame(width: 3, height: 8)
                        .offset(x: width * min(1, max(0, position)))
                }
                .frame(maxWidth: 32, maxHeight: 8)
            } else {
                Spacer(minLength: 0)
            }
            Text(text).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.75)
                .frame(width: 53, alignment: .trailing)
                .foregroundStyle(outside ? Color.orange : angle == nil ? Color.secondary : .primary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .help("SDK 关节 \(index) · " + (angle == nil ? "无数据" : text + (radians ? " rad" : "")) +
              (outside ? " · 超出模型行程" : ""))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("关节 \(index)")
        .accessibilityValue(angle == nil ? "无数据" : text)
    }
}

private struct LibraryMatrix<Cell: View>: View {
    let labels: [String]
    @ViewBuilder let cell: (Bool, Int) -> Cell

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Color.clear.frame(width: 34, height: 1)
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index]).frame(maxWidth: .infinity)
                }
            }.font(.caption).foregroundStyle(.secondary)
            ForEach([true, false], id: \.self) { left in
                HStack(spacing: 6) {
                    Text(left ? "左手" : "右手").foregroundStyle(.secondary).frame(width: 34)
                    ForEach(labels.indices, id: \.self) { index in
                        cell(left, index).frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .font(.callout).monospacedDigit().lineLimit(1)
        .padding(.vertical, 8).padding(.horizontal, 10)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary, lineWidth: 0.75))
    }
}
