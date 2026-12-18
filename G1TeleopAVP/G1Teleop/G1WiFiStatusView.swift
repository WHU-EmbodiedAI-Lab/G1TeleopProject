//
//  G1WiFiStatusView.swift
//  G1Teleop
//

import SwiftUI
#if !targetEnvironment(simulator)
import CoreLocation
import NetworkExtension
#endif

/// SSID 是可选信息。实际连接以 PC2 的服务响应为准。
struct G1WiFiStatusView: View {
    private static let defaultSSID = "g1_robot_pc2"
    @AppStorage("G1.configuredSSID") private var configuredSSID = Self.defaultSSID
    @State private var editing = false
    @State private var draftProfile = ""

    #if targetEnvironment(simulator)
    @State private var draftInput = ""
    @State private var input = ProcessInfo.processInfo.environment["G1_SIM_SSID"] ?? ""
    private var name: String { input }
    private var source: String { "模拟 Wi-Fi" }
    #else
    @Environment(\.scenePhase) private var phase
    @State private var location: CLLocationManager?
    @State private var canRequest = false
    @State private var notice = "系统未返回当前 Wi-Fi 名称。"
    @State private var detected = ""
    private var name: String { detected }
    private var source: String { "当前 Wi-Fi" }
    private var canReadName: Bool {
        Bundle.main.object(forInfoDictionaryKey: "G1WiFiAccess") as? String == "YES"
    }
    #endif

    // SSID 的大小写和空格均有意义，按 UTF-8 字节精确匹配。
    private var matches: Bool {
        !name.isEmpty && name.utf8.elementsEqual(configuredSSID.utf8)
    }

    private var validProfile: Bool {
        !draftProfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draftProfile.utf8.count <= 32
    }

    var body: some View {
        #if targetEnvironment(simulator)
        details
        #else
        if canReadName { details }
        #endif
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("\(source)  \(name.isEmpty ? "未获取" : name)", systemImage: "wifi")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("核对与设置") {
                    draftProfile = configuredSSID
                    #if targetEnvironment(simulator)
                    draftInput = input
                    #endif
                    editing = true
                }
                .fixedSize()
                .popover(isPresented: $editing) { settings }
            }
            HStack {
                if name.isEmpty {
                    Label("名称不可用", systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                } else if matches {
                    Label("匹配已配置的 G1 Wi-Fi", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("与 G1 配置不符", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text("G1 配置  \(configuredSSID)").foregroundStyle(.secondary)
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            #if targetEnvironment(simulator)
            HStack {
                Button("模拟 G1 Wi-Fi") { input = configuredSSID }
                Button("模拟其他 Wi-Fi") {
                    input = configuredSSID == "Office" ? "Guest" : "Office"
                }
            }
            .controlSize(.small)
            #else
            if detected.isEmpty {
                HStack {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                    if canRequest {
                        Button("授权读取") { location?.requestWhenInUseAuthorization() }
                    }
                }
            }
            #endif
        }
        #if !targetEnvironment(simulator)
        .task(id: phase) { await monitorWiFi() }
        #endif
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核对 Wi-Fi 名称").font(.headline)
            #if targetEnvironment(simulator)
            Text("模拟器使用测试名称，不读取 Mac 的 Wi-Fi。")
            TextField("模拟 Wi-Fi 名称", text: $draftInput)
            #else
            if !detected.isEmpty {
                Text("当前 Wi-Fi  \(detected)")
            }
            #endif
            Divider()
            Text("G1 Wi-Fi 配置").font(.headline)
            TextField("G1 Wi-Fi 名称", text: $draftProfile)
            if validProfile {
                Text("仅保存 G1 名称用于比对，区分大小写和空格，不切换网络。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("请填写 G1 名称，最长 32 个 UTF-8 字节。")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("恢复默认") { draftProfile = Self.defaultSSID }
                Spacer()
                Button("取消") { editing = false }
                Button("保存") {
                    configuredSSID = draftProfile
                    #if targetEnvironment(simulator)
                    input = draftInput
                    #endif
                    editing = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(!validProfile)
            }
        }
        .textFieldStyle(.roundedBorder)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .padding(24)
        .frame(width: 420)
    }

    #if !targetEnvironment(simulator)
    /// 仅在启用 Wi-Fi entitlement 的真机构建中请求授权，不采集坐标。
    private func monitorWiFi() async {
        detected = ""
        guard phase == .active,
              Bundle.main.object(forInfoDictionaryKey: "G1WiFiAccess") as? String == "YES"
        else { return }

        let manager = CLLocationManager()
        location = manager
        while !Task.isCancelled {
            canRequest = manager.authorizationStatus == .notDetermined
            if manager.authorizationStatus == .authorizedWhenInUse,
               manager.accuracyAuthorization == .fullAccuracy {
                let ssid = await NEHotspotNetwork.fetchCurrent()?.ssid
                guard !Task.isCancelled else { return }
                detected = ssid ?? ""
                notice = "系统未返回名称，局域网检测仍可使用。"
            } else {
                detected = ""
                notice = canRequest ? "读取名称需要精确位置授权。"
                                    : "可在系统设置中授权读取名称。"
            }
            try? await Task.sleep(for: .seconds(4))
        }
    }
    #endif
}
