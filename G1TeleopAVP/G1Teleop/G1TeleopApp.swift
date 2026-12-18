//
//  G1TeleopApp.swift
//  G1Teleop
//

import SwiftUI

@main
struct G1TeleopApp: App {
    @State private var model = TeleopModel()

    init() {
        // 不接终端时 stdout 默认块缓冲，日志会攒到最后才吐出来，
        // 现场排障（devicectl --console）看不到实时状态，这里关掉缓冲。
        setvbuf(stdout, nil, _IONBF, 0)
    }

    var body: some Scene {
        // 配置页始终使用同一个值，反复从沉浸空间唤起时复用已有窗口。
        WindowGroup(id: TeleopModel.mainWindowID, for: String.self) { _ in
            ContentView()
                .environment(model)
        } defaultValue: { TeleopModel.mainWindowID }
        .defaultSize(width: 660, height: 820)
        .windowResizability(.contentSize)

        TeleopWindowGroup(item: .front, model: model)
        TeleopWindowGroup(item: .panel, model: model)

        ImmersiveSpace(id: TeleopModel.immersiveSpaceID) {
            ImmersiveView()
                .environment(model)
        }
        .immersionStyle(selection: $model.immersionStyle, in: .mixed, .full)
    }
}
