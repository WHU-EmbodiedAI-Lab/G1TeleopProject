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
        WindowGroup(id: TeleopModel.mainWindowID) {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 660, height: 820)
        .windowResizability(.contentSize)

        ImmersiveSpace(id: TeleopModel.immersiveSpaceID) {
            ImmersiveView()
                .environment(model)
        }
        .immersionStyle(selection: $model.immersionStyle, in: .mixed, .full)
    }
}
