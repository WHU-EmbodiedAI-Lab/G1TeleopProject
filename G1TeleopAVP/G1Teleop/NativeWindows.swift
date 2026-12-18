import SwiftUI

extension SpatialItem {
    var sceneID: String { "teleop-window-" + rawValue }
    var sceneSize: CGSize {
        switch self {
        case .panel: CGSize(width: 904, height: 336)
        case .front: CGSize(width: 636, height: 360)
        }
    }
}

/// 前向画面和控制面板各使用独立系统窗口。窗口栏、关闭按钮、调整大小和动态缩放都由 visionOS 提供。
struct TeleopWindowGroup: Scene {
    let item: SpatialItem
    let model: TeleopModel

    private var restoration: SceneRestorationBehavior {
        if #available(visionOS 26.0, *) { return .disabled }
        return .automatic
    }

    var body: some Scene {
        WindowGroup(item.name, id: item.sceneID, for: UUID.self) { $ticket in
            NativeWindowContent(item: item, ticket: ticket)
                .environment(model)
        }
        .defaultSize(width: item.sceneSize.width, height: item.sceneSize.height)
        .windowResizability(.contentSize)
        .restorationBehavior(restoration)
        .defaultWindowPlacement { _, context in
            var size = model.preferences.size(for: item) ?? item.sceneSize
            if item == .panel { size.height = max(size.height, item.sceneSize.height) }
            let windows = context.windows
            func find(_ other: SpatialItem) -> WindowProxy? {
                windows.first { $0.id == other.sceneID }
            }
            switch item {
            case .panel:
                if let front = find(.front) { return WindowPlacement(.below(front), size: size) }
            case .front:
                if let panel = find(.panel) { return WindowPlacement(.above(panel), size: size) }
            }
            return WindowPlacement(nil, size: size)
        }
    }
}

private struct NativeWindowContent: View {
    let item: SpatialItem
    let ticket: UUID?
    @Environment(TeleopModel.self) private var model
    @Environment(\.dismissWindow) private var dismiss
    @Environment(\.openWindow) private var open
    #if targetEnvironment(simulator)
    @State private var instance = UUID()
    #endif

    private var belongsToSpace: Bool {
        guard let ticket, model.isImmersive, !model.leavingVR else { return false }
        return model.windows.owns(item, ticket: ticket)
    }

    var body: some View {
        ZStack {
            if !belongsToSpace {
                Color.clear
            } else if item == .panel {
                ImmersivePanel()
            } else {
                VideoContents()
                    .frame(minWidth: 320, idealWidth: item.sceneSize.width, maxWidth: 1600,
                           minHeight: 180, idealHeight: item.sceneSize.height, maxHeight: 1100)
            }
        }
        .overlay {
            if belongsToSpace && model.showHandKeypoints && !model.showsSurroundings {
                WindowHandOverlay(hands: model.windowHands)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { measuredSize in
            guard belongsToSpace, let ticket, model.windows.isCurrent(item, ticket: ticket) else { return }
            model.preferences.put(item, size: measuredSize)
        }
        .onAppear {
            #if targetEnvironment(simulator)
            model.windows.instances[instance] = item
            #endif
            guard belongsToSpace, let ticket, model.windows.appeared(item, ticket: ticket) else {
                // 冷启动恢复的旧窗口或上一次请求的迟到回调。
                if !model.isImmersive && !model.mainWindowVisible {
                    open(id: TeleopModel.mainWindowID, value: TeleopModel.mainWindowID)
                }
                dismiss()
                return
            }
        }
        .onChange(of: belongsToSpace) { _, valid in
            if !valid { dismiss() }
        }
        .onDisappear {
            #if targetEnvironment(simulator)
            model.windows.instances[instance] = nil
            #endif
            model.preferences.flushSizes()
            guard model.windowRequest.native.contains(item),
                  let ticket, model.windows.closedByUser(item, ticket: ticket) else { return }
            // 在同一刷新周期关闭、再开启时，目标集合可能不变，仍需触发一次同步。
            model.nativeCloseID &+= 1
            if item == .panel { model.panelVisible = false }
            else { model.cameras.visible.remove(item) }
        }
    }
}

struct WindowRequest: Equatable {
    let native: Set<SpatialItem>
    let revision: Int
    let closeID: Int
}

/// 窗口的打开和关闭均异步完成。每次新开使用新标识，避免上一扇窗口的关闭事件误关新窗口。
@MainActor
@Observable
final class NativeWindows {
    private var tickets: [SpatialItem: UUID] = [:]
    private var generation = 0
    private var shown: Set<SpatialItem> = []
    private var revision = -1
    private var closedAt: [SpatialItem: ContinuousClock.Instant] = [:]
    #if targetEnvironment(simulator)
    var openItems: Set<SpatialItem> { shown }
    @ObservationIgnored var instances: [UUID: SpatialItem] = [:]
    @ObservationIgnored var cycle = 0
    let checkingCycles = ProcessInfo.processInfo.environment["G1_SIM_VR_CYCLE_CHECK"] == "1"
    #endif

    func owns(_ item: SpatialItem, ticket: UUID) -> Bool {
        tickets[item] == ticket
    }

    func isCurrent(_ item: SpatialItem, ticket: UUID) -> Bool {
        owns(item, ticket: ticket) && shown.contains(item)
    }

    func appeared(_ item: SpatialItem, ticket: UUID) -> Bool {
        guard tickets[item] == ticket else { return false }
        shown.insert(item)
        return true
    }

    func closedByUser(_ item: SpatialItem, ticket: UUID) -> Bool {
        guard tickets[item] == ticket else { return false }
        tickets[item] = nil
        closedAt[item] = .now
        shown.remove(item)
        return true
    }

    private func close(_ item: SpatialItem, dismiss: DismissWindowAction) {
        guard let ticket = tickets.removeValue(forKey: item) else { return }
        shown.remove(item)
        closedAt[item] = .now
        dismiss(id: item.sceneID, value: ticket)
    }

    func closeAll(_ dismiss: DismissWindowAction) {
        generation &+= 1
        // 先让所有旧窗口失效，退出时按场景清掉系统仍持有的副本。
        for item in tickets.keys { closedAt[item] = .now }
        tickets.removeAll()
        shown.removeAll()
        revision = -1
        for item in SpatialItem.allCases { dismiss(id: item.sceneID) }
    }

    func update(_ request: WindowRequest, open: OpenWindowAction, dismiss: DismissWindowAction) async {
        let started = generation
        func current() -> Bool { !Task.isCancelled && started == generation }
        guard current() else { return }
        // 配置窗口正在退场；若此时放置第一扇窗口，系统会将其挤向一侧。
        let entering = revision < 0 && !request.native.isEmpty && tickets.isEmpty
        if entering {
            try? await Task.sleep(for: .milliseconds(500))
            guard current() else { return }
        }
        let resetting = revision != request.revision && !tickets.isEmpty
        if !request.native.isEmpty { revision = request.revision }
        for item in SpatialItem.allCases where resetting || !request.native.contains(item) {
            close(item, dismiss: dismiss)
        }
        if resetting { try? await Task.sleep(for: .milliseconds(350)) }
        // 先等待相邻窗口出现，再使用系统提供的相对位置。取消时随后一次更新会接管。
        for item in SpatialItem.allCases where request.native.contains(item) {
            guard current() else { return }
            if shown.contains(item) { continue }
            if let closed = closedAt[item] {
                try? await Task.sleep(until: closed + .milliseconds(350), clock: .continuous)
                guard current() else { return }
            }
            let ticket = tickets[item] ?? UUID()
            tickets[item] = ticket
            // 若系统尚未完成旧窗口的退场，用相同标识重试，避免开出第二个副本。
            for _ in 0..<2 {
                guard current(), tickets[item] == ticket else { return }
                open(id: item.sceneID, value: ticket)
                for _ in 0..<48 {
                    guard current(), tickets[item] == ticket else { return }
                    if shown.contains(item) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if shown.contains(item) { break }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
