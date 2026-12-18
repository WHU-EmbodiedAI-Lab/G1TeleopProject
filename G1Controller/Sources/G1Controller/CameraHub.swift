import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor final class CameraFeed: ObservableObject {
    enum State: Equatable { case idle, opening, live, failed(CameraFailure) }

    let camera: USBCamera
    private(set) var settings: CameraDisplaySettings?
    @Published private(set) var state = State.idle
    @Published private(set) var image: CGImage?
    @Published private(set) var fps: Double?
    private var last = -Double.infinity
    private var countedFrom = -Double.infinity
    private var count = 0
    private var generation = 0
    private var task: Task<Void, Never>?

    init(_ camera: USBCamera) { self.camera = camera }

    deinit { task?.cancel() }

    func fresh(at now: Double) -> Bool {
        state == .live && (0..<1.5).contains(now - last)
    }

    func reset(_ next: State = .idle) {
        generation &+= 1
        task?.cancel()
        task = nil
        last = -.infinity
        count = 0
        settings = nil
        state = next
        fps = nil
        image = nil
    }

    private func accept(_ packet: CameraPacket, generation: Int, hub: CameraHub) {
        let now = ProcessInfo.processInfo.systemUptime
        guard self.generation == generation, !Task.isCancelled,
              packet.received > last, (0..<1.5).contains(now - packet.received) else { return }
        if state != .live {
            state = .live
            countedFrom = packet.received
            hub.objectWillChange.send()
        } else {
            count += 1
            let seconds = packet.received - countedFrom
            if seconds >= 1 {
                fps = Double(count) / seconds
                countedFrom = packet.received
                count = 0
            }
        }
        last = packet.received
        image = packet.image
        // This callback belongs to the existing single-front local capture.
        // It must never receive a wrist frame when opening the calibration panel.
        if camera == .front { hub.onFrame?(packet.jpeg, packet.received) }
    }

    func open(_ endpoint: CameraEndpoint?, in hub: CameraHub, reader: @escaping CameraReader) {
        reset(.opening)
        settings = endpoint?.settings
        let camera = self.camera, ticket = generation
        let delivery: CameraDelivery = { [weak self, weak hub] packet in
            guard let hub else { return }
            self?.accept(packet, generation: ticket, hub: hub)
        }
        task = Task.detached(priority: .userInitiated) { [weak self, weak hub] in
            let failure: CameraFailure
            do {
                if let endpoint {
                    try await reader(endpoint, delivery)
                } else {
                    try await CameraTestCard.play(camera, deliver: delivery)
                }
                failure = .interrupted
            } catch {
                failure = error as? CameraFailure ?? .interrupted
            }
            guard !Task.isCancelled else { return }
            await self?.finish(ticket, failure: failure, hub: hub)
        }
    }

    private func finish(_ ticket: Int, failure: CameraFailure, hub: CameraHub?) {
        guard ticket == generation else { return }
        reset(.failed(failure))
        hub?.objectWillChange.send()
    }
}

@MainActor final class CameraHub: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var simulated = false
    @Published private(set) var paired = false
    @Published private(set) var issue: String?
    @Published var host = "192.168.123.164"
    @Published var recording = false

    var onFrame: ((Data, Double) -> Void)?
    let front = CameraFeed(.front)
    let left = CameraFeed(.left)
    let right = CameraFeed(.right)

    func feed(_ camera: USBCamera) -> CameraFeed {
        switch camera {
        case .front: front
        case .left: left
        case .right: right
        }
    }

    private var automaticPairing = true
    private var pairing: CameraPairing?
    private let reader: CameraReader
    private let settingsFor: @MainActor (USBCamera) throws -> CameraDisplaySettings

    init(settingsFor: @escaping @MainActor (USBCamera) throws -> CameraDisplaySettings = {
        try CameraDisplaySettings.current($0)
    }, reader: @escaping CameraReader = { endpoint, deliver in
        try await CameraTransport.run(endpoint, deliver: deliver)
    }) {
        self.settingsFor = settingsFor
        self.reader = reader
    }

    var frontLive: Bool {
        front.fresh(at: ProcessInfo.processInfo.systemUptime)
    }

    var canConnect: Bool {
        !running && !recording && paired && CameraEndpoint.hostname(host) != nil
    }

    static func pairingURL(for bundle: URL) -> URL {
        bundle.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("G1TeleopAVP/build-device/usb-cameras.xcconfig")
    }

    // Called only from the real camera setup page. A late automatic read
    // cannot replace a manual import or undo a user clearing credentials.
    func findLocalPairing(bundle: URL = Bundle.main.bundleURL) async {
        guard automaticPairing, !paired, !recording, !running else { return }
        let url = Self.pairingURL(for: bundle)
        let local = await Task.detached { try? CameraPairing(file: url) }.value
        guard !Task.isCancelled, automaticPairing, !paired, !recording, !running, let local else { return }
        configure(local)
    }

    func configure(_ newPairing: CameraPairing?) {
        guard !running, !recording else { return }
        automaticPairing = false
        pairing = newPairing
        paired = newPairing != nil
        issue = nil
    }

    func importPairing() {
        guard !running, !recording else { return }
        let panel = NSOpenPanel()
        panel.message = "选择 USB 相机配对文件 usb-cameras.xcconfig"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        if let type = UTType(filenameExtension: "xcconfig") { panel.allowedContentTypes = [type] }
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                let pair = await Task.detached { try? CameraPairing(file: url) }.value
                guard let self, !self.running, !self.recording else { return }
                self.configure(pair)
                if pair == nil { self.issue = "请导入带令牌与证书指纹的 USB 配对文件。" }
            }
        }
    }

    static func allowsReal(_ app: Console) -> Bool {
        !app.connecting && !app.simulated && (!app.live || app.online)
    }

    func startReal(_ app: Console) {
        guard Self.allowsReal(app), !running else { return }
        preview(.front, app: app)
    }

    /// Only open the requested stream. Dashboard and calibration panel share a
    /// single front subscription. A preference change reconnects that feed alone.
    func preview(_ camera: USBCamera, app: Console) {
        let target = feed(camera)
        if app.preview || simulated {
            guard !running || simulated else { return }
            if target.state == .opening || target.state == .live { return }
            simulated = true
            running = true
            target.open(nil, in: self, reader: reader)
            return
        }
        guard Self.allowsReal(app), !recording, let pairing else { return }
        do {
            let settings = try settingsFor(camera)
            if settings == target.settings, target.state == .opening || target.state == .live { return }
            let endpoint = try CameraEndpoint(host: host, camera: camera, settings: settings, pairing: pairing)
            if host != endpoint.host { host = endpoint.host }
            issue = nil
            running = true
            target.open(endpoint, in: self, reader: reader)
        } catch {
            let failure = error as? CameraFailure ?? .calibration
            target.reset(.failed(failure))
            issue = failure.rawValue
        }
    }

    func closeWristPreviews() {
        left.reset()
        right.reset()
        if front.state == .idle {
            running = false
            simulated = false
        }
    }

    func startDemo() {
        guard !running, !recording else { return }
        issue = nil
        simulated = true
        running = true
        front.open(nil, in: self, reader: reader)
    }

    func retry(_ camera: USBCamera = .front, app: Console) {
        guard !recording, case .failed = feed(camera).state else { return }
        preview(camera, app: app)
    }

    func stop() {
        guard !recording else { return }
        front.reset()
        closeWristPreviews()
    }
}
