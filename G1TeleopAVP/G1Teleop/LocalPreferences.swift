import Foundation

/// 只保存用户选项，连接状态、机器人指令、录制会话和追踪数据不在此类型中。
struct ClientPreferences: Codable, Equatable {
    var displayMode: String?
    var surroundings: Bool?
    var handKeypoints: Bool?
    var following: [String]?
    var visible: [String]?
    var visibleWithVideo: [String]?
    private var previewFPS: Int?
    private var previewQuality: String?
    var sendRate: Double?
    var sendRotations: Bool?
    // Legacy wristFix is ignored. Motion always uses calibrated OpenXR axes.
    var manualHost: String?
    var videoPort: Int?
    var panelPort: Int?

    // 原来的 usbFPS 属于旧的多相机协议。未知档位只回退对应选项，不丢失其他偏好。
    var cameraProfile: CameraProfile {
        get {
            var profile = CameraProfile()
            if let previewFPS, CameraProfile.rates.contains(previewFPS) { profile.fps = previewFPS }
            if let previewQuality, let quality = CameraProfile.Quality(rawValue: previewQuality) {
                profile.quality = quality
            }
            return profile
        }
        set {
            previewFPS = newValue.fps
            previewQuality = newValue.quality.rawValue
        }
    }

    static func port(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(value) else { return nil }
        return value
    }

    static func host(_ text: String) -> String? {
        let host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...253).contains(host.utf8.count) else { return nil }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        for part in parts {
            guard (1...63).contains(part.utf8.count), part.first != "-", part.last != "-",
                  part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        }
        if parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        }
        return host
    }

    static func visibleCameras(_ visible: [String]?, available: [SpatialItem], defaultOn: Bool) -> Set<SpatialItem> {
        guard let visible else { return defaultOn ? Set(available) : [] }
        if visible.isEmpty { return [] } // 保留明确隐藏的选择。只有旧相机名时回退到前向广角。
        let selected = Set(visible.compactMap(SpatialItem.init(rawValue:))).intersection(available)
        return selected.isEmpty && defaultOn ? Set(available) : selected
    }
}

@MainActor
final class LocalPreferences {
    private struct Placement: Codable {
        var center: SIMD3<Float>
        var scale: Float
    }

    private struct Layout: Codable {
        var positions: [String: Placement] = [:]
        var sizes: [String: CGSize] = [:]
    }

    private static let settingsKey = "G1.clientPreferences.v1"
    private static let layoutKey = "G1.windowLayout.v1"
    private let defaults: UserDefaults?
    private(set) var settings: ClientPreferences
    private var layout: Layout
    private var pendingSizeWrite: Task<Void, Never>?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        let decoder = JSONDecoder()
        settings = defaults?.data(forKey: Self.settingsKey)
            .flatMap { try? decoder.decode(ClientPreferences.self, from: $0) } ?? ClientPreferences()
        layout = defaults?.data(forKey: Self.layoutKey)
            .flatMap { try? decoder.decode(Layout.self, from: $0) } ?? Layout()
    }

    static func current() -> LocalPreferences {
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if env["G1_SIM_WINDOW_CHECK"] == "1" || env["G1_SIM_VR_CYCLE_CHECK"] == "1" {
            return LocalPreferences(defaults: nil)
        }
        if env["G1_SIM_PREF_CHECK"]?.isEmpty == false {
            return LocalPreferences(defaults: UserDefaults(suiteName: "G1.simulator.preference-check"))
        }
        #endif
        return LocalPreferences()
    }

    func save(_ next: ClientPreferences) {
        guard next != settings, let data = try? JSONEncoder().encode(next) else { return }
        settings = next
        defaults?.set(data, forKey: Self.settingsKey)
    }

    func placement(for item: SpatialItem) -> (center: SIMD3<Float>, scale: Float)? {
        guard let saved = layout.positions[item.rawValue], Self.valid(saved.center, saved.scale) else { return nil }
        return (saved.center, item == .panel ? 1 : saved.scale)
    }

    func put(_ item: SpatialItem, center: SIMD3<Float>, scale: Float) {
        guard Self.valid(center, scale) else { return }
        layout.positions[item.rawValue] = Placement(center: center, scale: scale)
        saveLayout()
    }

    private static func valid(_ p: SIMD3<Float>, _ scale: Float) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite && p.z < -0.05 &&
            WindowGeometry.cameraScale.contains(scale)
    }

    func size(for item: SpatialItem) -> CGSize? {
        guard let size = layout.sizes[item.rawValue], Self.valid(size, item) else { return nil }
        return size
    }

    func put(_ item: SpatialItem, size: CGSize) {
        guard Self.valid(size, item), size != layout.sizes[item.rawValue] else { return }
        layout.sizes[item.rawValue] = size
        pendingSizeWrite?.cancel()
        pendingSizeWrite = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.flushSizes()
        }
    }

    func flushSizes() {
        guard let pendingSizeWrite else { return }
        pendingSizeWrite.cancel()
        self.pendingSizeWrite = nil
        saveLayout()
    }

    private static func valid(_ size: CGSize, _ item: SpatialItem) -> Bool {
        if item == .panel { return (904...1148).contains(size.width) && (180...600).contains(size.height) }
        return (320...1600).contains(size.width) && (180...1100).contains(size.height)
    }

    private func saveLayout() {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        defaults?.set(data, forKey: Self.layoutKey)
    }

    func resetLayout() {
        pendingSizeWrite?.cancel()
        pendingSizeWrite = nil
        layout = Layout()
        defaults?.removeObject(forKey: Self.layoutKey)
    }
}
