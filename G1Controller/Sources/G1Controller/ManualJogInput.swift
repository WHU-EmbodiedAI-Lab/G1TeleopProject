import SwiftUI
import Carbon.HIToolbox

enum JogKey: String {
    case turnLeft = "Q", forward = "W", turnRight = "E"
    case left = "A", back = "S", right = "D"

    var letter: String { rawValue }
    var name: String {
        switch self {
        case .turnLeft: "左转"
        case .forward: "前进"
        case .turnRight: "右转"
        case .left: "左移"
        case .back: "后退"
        case .right: "右移"
        }
    }
    var symbol: String {
        switch self {
        case .turnLeft: "arrow.counterclockwise"
        case .forward: "arrow.up"
        case .turnRight: "arrow.clockwise"
        case .left: "arrow.left"
        case .back: "arrow.down"
        case .right: "arrow.right"
        }
    }
    init?(code: UInt16) {
        switch Int(code) {
        case kVK_ANSI_Q: self = .turnLeft
        case kVK_ANSI_W: self = .forward
        case kVK_ANSI_E: self = .turnRight
        case kVK_ANSI_A: self = .left
        case kVK_ANSI_S: self = .back
        case kVK_ANSI_D: self = .right
        default: return nil
        }
    }
}

@MainActor final class JogInput: ObservableObject {
    weak var manual: ManualController?
    @Published private(set) var held: Set<JogKey> = []

    func cancel() {
        if !held.isEmpty { held = [] }
        if manual?.jogging == true { manual?.stopJog() }
    }

    func press(_ key: JogKey) {
        guard !held.contains(key) else { return }
        apply(held.union([key]))
    }

    func release(_ key: JogKey) {
        guard held.contains(key) else { return }
        apply(held.subtracting([key]))
    }

    private func apply(_ keys: Set<JogKey>) {
        guard let manual, !keys.isEmpty, held.isEmpty || manual.jogging,
              !(keys.contains(.forward) && keys.contains(.back)),
              !(keys.contains(.left) && keys.contains(.right)),
              !(keys.contains(.turnLeft) && keys.contains(.turnRight)) else {
            cancel()
            return
        }
        func axis(_ positive: JogKey, _ negative: JogKey) -> Int {
            keys.contains(positive) ? 1 : keys.contains(negative) ? -1 : 0
        }
        manual.setJog(forward: axis(.forward, .back), left: axis(.left, .right),
                      turn: axis(.turnLeft, .turnRight))
        held = manual.jogging ? keys : []
    }
}

private extension NSEvent {
    var plainDriveInput: Bool {
        modifierFlags.isDisjoint(with: [.command, .control, .option, .shift, .function])
    }
    // A delayed down event must not start motion after the UI unblocks.
    var freshDrivePress: Bool {
        ProcessInfo.processInfo.systemUptime - timestamp < 0.2
    }
}

// A local monitor is needed for chords and key-up events after a focus change.
// It belongs to the visible panel, never to an inactive or different window.
@MainActor struct JogKeyboard: NSViewRepresentable {
    let input: JogInput
    let enabled: Bool

    final class Monitor: NSView {
        weak var input: JogInput?
        var enabled = false
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            uninstall()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                           .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handle(event) == true }
                return consumed ? nil : event
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let input else { return false }
            guard event.type == .keyDown || event.type == .keyUp,
                  enabled, NSApp.isActive, let window, window.isKeyWindow, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil, event.plainDriveInput,
                  (window.firstResponder as? NSText)?.isEditable != true, NSEvent.pressedMouseButtons == 0,
                  let key = JogKey(code: event.keyCode) else {
                input.cancel()
                return false
            }
            if event.type == .keyUp {
                input.release(key)
            } else if !event.isARepeat && event.freshDrivePress {
                input.press(key)
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) {
        view.input = input
        view.enabled = enabled
    }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) {
        view.uninstall()
    }
}

// Never restart when a drag crosses back into a button. Each new motion must
// begin with a fresh mouseDown; leaving the button is already a release.
@MainActor struct JogPressArea: NSViewRepresentable {
    let input: JogInput
    let key: JogKey
    let enabled: Bool

    final class Surface: NSView {
        weak var input: JogInput?
        var direction: JogKey?
        var enabled = false

        override func mouseDown(with event: NSEvent) {
            guard enabled, let input, let direction, NSApp.isActive, let window,
                  window.isKeyWindow, event.window === window, window.attachedSheet == nil,
                  NSApp.modalWindow == nil, event.plainDriveInput, event.freshDrivePress else { return }
            guard window.makeFirstResponder(nil) else { return }
            input.press(direction)
        }

        override func mouseDragged(with event: NSEvent) {
            if !bounds.contains(convert(event.locationInWindow, from: nil)) { releasePress() }
        }
        override func mouseUp(with event: NSEvent) { releasePress() }

        private func releasePress() {
            if let direction { input?.release(direction) }
        }
    }

    func makeNSView(context: Context) -> Surface { Surface() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Surface, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
    func updateNSView(_ view: Surface, context: Context) {
        view.input = input
        view.direction = key
        view.enabled = enabled
    }
}
