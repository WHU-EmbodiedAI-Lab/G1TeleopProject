#if targetEnvironment(simulator)
import Foundation

extension TeleopModel {
    /// 由 tools/test_preference_restart.sh 分四次启动，只操作专用测试域。
    func runPreferenceCheck(_ phase: String) {
        let follow: Set<SpatialItem> = [.panel, .front]
        let center = SIMD3<Float>(-0.42, 0.25, -1.2)
        let size = CGSize(width: 720, height: 410)
        func check(_ condition: Bool, _ description: String) -> Bool {
            if !condition { print("[Prefs] FAIL \(phase) \(description)") }
            return condition
        }
        guard check(!robotFollowing && !robotRecording && !followIntentActive && !isConnected, "inactive") else { return }
        switch phase {
        case "write":
            guard check(ClientPreferences.host("pc2.local") != nil && ClientPreferences.host(" 192.168.1.6 ") == "192.168.1.6", "host"),
                  check(["", "pc2/path", "someone@pc2", "pc2?", "0.0.0.256"].allSatisfy { ClientPreferences.host($0) == nil }, "reject invalid host"),
                  check(["", "0", "-1", "65536"].allSatisfy { ClientPreferences.port($0) == nil }, "reject invalid port") else { return }
            restoreDisplayDefaults()
            displayMode = .ego
            showsSurroundings = false
            cameras.visible = [.front]
            followingWindows = follow
            showHandKeypoints = true
            sendRateHz = 60
            sendRotations = true
            // Seed a previous installation that bypassed wrist alignment.
            let defaults = UserDefaults(suiteName: "G1.simulator.preference-check")
            let key = "G1.clientPreferences.v1"
            guard let data = defaults?.data(forKey: key),
                  var old = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                print("[Prefs] FAIL legacy settings")
                return
            }
            old["wristFix"] = "none"
            defaults?.set(try? JSONSerialization.data(withJSONObject: old), forKey: key)
            savePlacement(for: .front, center: center, scale: 1.2)
            preferences.put(.front, size: size)
        case "read":
            guard let data = try? JSONEncoder().encode(preferences.settings),
                  check(!String(decoding: data, as: UTF8.self).contains("wristFix"), "ignore legacy axes") else { return }
            prepareImmersion()
            guard check(displayMode == .ego && !showsSurroundings && showHandKeypoints, "display"),
                  check(cameras.visible == [.front], "cameras"),
                  check(followingWindows == follow && attachedItems == [.front, .panel], "follow"),
                  check(savedPlacement(for: .front)?.center == center && savedPlacement(for: .front)?.scale == 1.2, "placement"),
                  check(preferences.size(for: .front) == size, "size") else { return }
            displayMode = .passThrough
            guard check(cameras.visible.isEmpty, "passthrough") else { return }
            displayMode = .ego
            guard check(cameras.visible == [.front], "previous cameras") else { return }
            cameras.visible.removeAll()
        case "hidden":
            guard check(cameras.visible.isEmpty, "hidden") else { return }
            displayMode = .passThrough
            displayMode = .immersive
            guard check(cameras.visible.isEmpty, "explicitly hidden") else { return }
            restoreLayout()
            guard check(preferences.size(for: .front) == nil && savedPlacement(for: .front) == nil, "reset layout"),
                  check(followingWindows == follow && showHandKeypoints && cameras.visible == Set(cameras.available), "recover") else { return }
            restoreDisplayDefaults()
        case "reset":
            guard check(displayMode == .immersive && !showsSurroundings && !showHandKeypoints, "display defaults"),
                  check(followingWindows.isEmpty && cameras.visible == Set(cameras.available), "windows"),
                  check(preferences.size(for: .front) == nil && savedPlacement(for: .front) == nil, "layout defaults"),
                  check(sendRateHz == 60 && sendRotations, "preserve motion settings") else { return }
        default:
            print("[Prefs] FAIL unknown phase")
            return
        }
        print("[Prefs] PASS \(phase)")
    }
}
#endif
