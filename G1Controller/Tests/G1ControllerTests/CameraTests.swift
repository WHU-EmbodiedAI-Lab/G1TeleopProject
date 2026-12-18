import AppKit
import CryptoKit
import os
import SwiftUI
import XCTest
@testable import G1Controller

final class CameraTests: XCTestCase {
    private var fixture: String {
        let digest = SHA256.hash(data: Data("synthetic DER".utf8)).map { String(format: "%02X", $0) }.joined()
        return """
        // Only a synthetic fixture.
        G1_USB_TOKEN[sdk=xros*] = \(String(repeating: "B1", count: 32))
        G1_USB_PIN[sdk=xros*] = \(digest)
        """
    }

    @MainActor private static func profile(_ camera: USBCamera, fps: Int? = nil,
                                            quality: String = "auto") throws -> CameraDisplaySettings {
        let url = FrontCalibrationStore.local(for: camera).bundled.appending(path: camera.fileName)
        let optics = try CameraOptics.decode(Data(contentsOf: url), camera: camera)
        return CameraDisplaySettings(fps: fps ?? camera.defaultFPS, quality: quality,
                                     intrinsic: url, id: "test", optics: optics)
    }

    @MainActor func testPairingAndEndpoint() async throws {
        let pairing = try CameraPairing(text: fixture)
        XCTAssertTrue(pairing.matchesCertificate(Data("synthetic DER".utf8)))
        XCTAssertFalse(pairing.matchesCertificate(Data("wrong".utf8)))
        XCTAssertFalse(String(reflecting: pairing).contains("B1"))
        for bad in ["", fixture + "\n" + fixture, fixture + "\n#include \"test\"", fixture + "A",
                    String(fixture.dropLast()), String(repeating: " ", count: 4097) + fixture] {
            XCTAssertThrowsError(try CameraPairing(text: bad))
        }
        for camera in USBCamera.allCases {
            for fps in [10, 30, 60] {
                for quality in ["auto", "smooth", "balanced", "detail"] {
                    let settings = try Self.profile(camera, fps: fps, quality: quality)
                    let endpoint = try CameraEndpoint(host: " PC2.Local ", camera: camera,
                                                      settings: settings, pairing: pairing)
                    let request = try endpoint.request()
                    XCTAssertEqual(request.url?.absoluteString,
                                   "wss://pc2.local:8102/v1/camera/\(camera.rawValue)?fps=\(fps)&quality=\(quality)")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                                   "Bearer " + String(repeating: "B1", count: 32))
                }
            }
        }
        for name in ["https://example.org", "a:8102", "x@y", "pc2\nfoo", "foo#x", "x/a", "a..b",
                     "300.1.1.1", "a?", "-pc2", "127.1", "192.168.000.1"] {
            XCTAssertNil(CameraEndpoint.hostname(name))
        }
        for unsupported in [0, 15, 24, 61] {
            let bad = try Self.profile(.front, fps: unsupported)
            XCTAssertThrowsError(try CameraEndpoint(host: "pc2", camera: .front, settings: bad, pairing: pairing))
        }
        let invalid = try Self.profile(.right, quality: "smooth&local_record=1")
        XCTAssertThrowsError(try CameraEndpoint(host: "pc2", camera: .right, settings: invalid, pairing: pairing))
    }

    @MainActor func testSyntheticLocalPairingAndExplicitClear() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = base.appendingPathComponent("G1Controller/G1Controller.app")
        let file = CameraHub.pairingURL(for: bundle)
        let expected = base.resolvingSymlinksInPath().appendingPathComponent("G1TeleopAVP/build-device/usb-cameras.xcconfig")
        XCTAssertEqual(file.path, expected.path)
        let controller = bundle.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("legacy")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: controller)
        XCTAssertEqual(CameraHub.pairingURL(for: alias.appendingPathComponent("G1Controller.app")).path, expected.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(fixture.utf8).write(to: file)
        let hub = CameraHub()
        XCTAssertFalse(hub.paired)
        XCTAssertEqual(hub.host, "192.168.123.164")
        await hub.findLocalPairing(bundle: bundle)
        XCTAssertTrue(hub.paired)
        XCTAssertFalse(hub.running)
        hub.configure(nil)
        await hub.findLocalPairing(bundle: bundle)
        XCTAssertFalse(hub.paired)
        let link = file.deletingLastPathComponent().appendingPathComponent("other.xcconfig")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try CameraPairing(file: link))
    }

    func testBoundedJPEGAndDistinctFixtures() throws {
        var seen = Set<Data>()
        for id in LibraryCamera.allCases {
            let jpeg = try CameraTestCard.jpeg(id, tick: 12)
            seen.insert(jpeg)
            let packet = try CameraPacket(jpeg: jpeg, received: 1)
            XCTAssertEqual(packet.image.width, 848)
            XCTAssertEqual(packet.image.height, 480)
            XCTAssertNotEqual(try CameraTestCard.jpeg(id, tick: 13), jpeg)
            XCTAssertThrowsError(try CameraPacket(jpeg: jpeg.dropLast(), received: 1))
        }
        XCTAssertEqual(seen.count, 3)
        XCTAssertThrowsError(try CameraPacket(jpeg: Data(count: CameraPacket.maxBytes + 1), received: 1))
        XCTAssertThrowsError(try CameraPacket(jpeg: Data([255,216,0,255,217]), received: 1))
    }

    @MainActor func testPreviewCannotOpenRemoteStreams() async throws {
        let app = Console()
        app.demo()
        let hub = CameraHub(reader: { _, _ in XCTFail("unexpected remote stream") })
        hub.configure(try CameraPairing(text: fixture))
        hub.startReal(app)
        XCTAssertFalse(hub.running)
        XCTAssertFalse(CameraHub.allowsReal(app))
    }

    @MainActor func testDemoDeliveryRecordLockAndStop() async throws {
        let hub = CameraHub(reader: { _, _ in XCTFail("demo cannot open a real socket") })
        var times = [Double]()
        hub.onFrame = { data, received in
            XCTAssertTrue(data.starts(with: [0xff, 0xd8]))
            XCTAssertLessThanOrEqual(received, ProcessInfo.processInfo.systemUptime)
            times.append(received)
        }
        hub.startDemo()
        hub.recording = true
        hub.stop()
        XCTAssertTrue(hub.running && hub.simulated)
        for _ in 0..<60 {
            if times.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(hub.frontLive)
        XCTAssertGreaterThanOrEqual(times.count, 2)
        XCTAssertEqual(times, times.sorted())
        XCTAssertFalse(hub.front.fresh(at: ProcessInfo.processInfo.systemUptime + 1.6))
        hub.recording = false
        hub.stop()
        let saved = times
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(saved, times)
        XCTAssertFalse(hub.frontLive)
        XCTAssertNil(hub.front.image)
    }

    @MainActor func testOnlyFrontRequestedAndFailureNeverSubstitutesDemo() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let hub = CameraHub(settingsFor: { try Self.profile($0) }) { endpoint, deliver in
            let url = try XCTUnwrap(endpoint.request().url?.absoluteString)
            let attempt = requests.withLock { $0.append(url); return $0.count }
            if attempt == 1 { throw CameraFailure(serverMessage: "busy") }
            let image = try CameraTestCard.jpeg(.front, tick: 0)
            await deliver(try CameraPacket(jpeg: image, received: ProcessInfo.processInfo.systemUptime))
            throw CameraFailure.interrupted
        }
        hub.host = "pc2.local"
        hub.configure(try CameraPairing(text: fixture))
        let app = Console()
        let expected = "wss://pc2.local:8102/v1/camera/front?fps=60&quality=auto"
        var deliveries = 0
        hub.onFrame = { _, _ in deliveries += 1 }
        hub.startReal(app)
        defer { hub.stop() }
        for _ in 0..<60 {
            if hub.front.state == .failed(.busy) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(hub.front.state, .failed(.busy))
        XCTAssertEqual(requests.withLock { $0 }, [expected])
        XCTAssertEqual(deliveries, 0)
        hub.startDemo()
        XCTAssertFalse(hub.simulated)
        hub.recording = true
        hub.retry(app: app)
        XCTAssertEqual(hub.front.state, .failed(.busy))
        hub.recording = false
        hub.retry(app: app)
        for _ in 0..<60 {
            if hub.front.state == .failed(.interrupted) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(requests.withLock { $0 }, [expected, expected])
        XCTAssertEqual(deliveries, 1)
        XCTAssertEqual(hub.front.state, .failed(.interrupted))
        XCTAssertFalse(hub.frontLive)
        XCTAssertNil(hub.front.image)
    }

    @MainActor func testAllLensesMatchPinholeReferenceAndLeaveJPEGAlone() async throws {
        // OpenCV fisheye reference at the preview top-left, center and bottom-right,
        // corrected for the server's half-IDCT + nearest-neighbor sampling grid.
        let expected: [USBCamera: [(Double, Double)]] = [
            .front: [(134.92772, 85.24103), (428.77853, 251.54910), (721.36395, 416.59985)],
            .left: [(151.57926, 96.17210), (441.16290, 260.70529), (729.95093, 423.51505)],
            .right: [(115.41927, 67.81773), (419.69141, 239.84056), (722.58820, 411.17709)]
        ]
        for camera in USBCamera.allCases {
            let optics = try Self.profile(camera).optics
            let selected = try XCTUnwrap(LibraryCamera(rawValue: camera.rawValue))
            let bytes = try CameraTestCard.jpeg(selected, tick: 0)
            let packet = try CameraPacket(jpeg: bytes, received: 1)
            let map = try CameraRectification(optics)
            for (i, xy) in [(0, 0), (424, 240), (847, 479)].enumerated() {
                let uv = map.samplePosition(x: xy.0, y: xy.1)
                XCTAssertEqual(uv.0, expected[camera]![i].0, accuracy: 0.0021)
                XCTAssertEqual(uv.1, expected[camera]![i].1, accuracy: 0.0021)
            }
            let rectified = try CameraPacket(jpeg: bytes, received: 1, rectification: map)
            XCTAssertEqual(rectified.jpeg, bytes)
            XCTAssertEqual(rectified.image.width, 848)
            XCTAssertEqual(rectified.image.height, 480)
            func pixels(_ image: CGImage) throws -> Data {
                let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
                let canvas = try XCTUnwrap(CGContext(data: nil, width: 848, height: 480,
                                                      bitsPerComponent: 8, bytesPerRow: 848 * 4,
                                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                canvas.draw(image, in: CGRect(x: 0, y: 0, width: 848, height: 480))
                return Data(bytes: try XCTUnwrap(canvas.data), count: 848 * 480 * 4)
            }
            let raw = try pixels(packet.image), result = try pixels(rectified.image)
            XCTAssertNotEqual(raw, result)
            // Check the orientation and bilinear output, including asymmetric features.
            for y in stride(from: 0, through: 479, by: 29) {
                for x in stride(from: 0, through: 847, by: 41) {
                    let uv = map.samplePosition(x: x, y: y)
                    let u = Int(uv.0), v = Int(uv.1)
                    let a = uv.0 - Double(u), b = uv.1 - Double(v)
                    for c in 0..<3 {
                        let i = (v * 848 + u) * 4 + c
                        let j = i + 4 * 848
                        let top = Double(raw[i]) * (1 - a) + Double(raw[i+4]) * a
                        let bot = Double(raw[j]) * (1 - a) + Double(raw[j+4]) * a
                        let sample = Double(result[(y * 848 + x) * 4 + c])
                        XCTAssertEqual(sample, top * (1 - b) + bot * b, accuracy: 0.51)
                    }
                }
            }
            XCTAssertThrowsError(try CameraRectification(optics, width: 640, height: 480))
        }
        let optics = try Self.profile(.front).optics
        let full = try CameraRectification(optics, width: 1920, height: 1080)
        let center = full.samplePosition(x: 960, y: 540)
        XCTAssertEqual(center.0, 969.35059, accuracy: 0.0021)
        XCTAssertEqual(center.1, 564.89972, accuracy: 0.0021)
        XCTAssertThrowsError(try CameraRectification(CameraOptics(K: [], D: [], P: [])))
    }

    @MainActor func testIndependentSubscriptionsAndRawRecordingIsolation() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: [USBCamera: Int]())
        var leftRate = 10
        let hub = CameraHub(settingsFor: { try Self.profile($0, fps: $0 == .left ? leftRate : 30) }) { endpoint, deliver in
            attempts.withLock { $0[endpoint.camera, default: 0] += 1 }
            let channel = try XCTUnwrap(LibraryCamera(rawValue: endpoint.camera.rawValue))
            let frame = try CameraTestCard.jpeg(channel, tick: 0)
            await deliver(try CameraPacket(jpeg: frame, received: ProcessInfo.processInfo.systemUptime))
            try await Task.sleep(for: .seconds(5))
        }
        let app = Console()
        var recorded = [Data]()
        hub.onFrame = { data, _ in recorded.append(data) }
        hub.configure(try CameraPairing(text: fixture))
        defer { hub.stop() }
        for camera in USBCamera.allCases {
            hub.preview(camera, app: app)
            hub.preview(camera, app: app)
        }
        for _ in 0..<75 {
            if USBCamera.allCases.allSatisfy({ hub.feed($0).state == .live }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(attempts.withLock { $0 }, [.front: 1, .left: 1, .right: 1])
        XCTAssertEqual(recorded, [try CameraTestCard.jpeg(.front, tick: 0)])
        XCTAssertTrue(hub.frontLive)
        XCTAssertEqual(hub.left.settings?.fps, 10)
        leftRate = 60
        hub.preview(.left, app: app)
        for _ in 0..<75 {
            if hub.left.state == .live { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(attempts.withLock { $0 }, [.front: 1, .left: 2, .right: 1])
        XCTAssertEqual(hub.left.settings?.fps, 60)
        XCTAssertEqual(recorded.count, 1)
        hub.closeWristPreviews()
        XCTAssertNil(hub.left.image)
        XCTAssertNil(hub.right.image)
        XCTAssertEqual(hub.front.state, .live)
        XCTAssertTrue(hub.running)
    }

    @MainActor func testInvalidCalibrationCannotOpenRawPreview() async throws {
        let hub = CameraHub(settingsFor: { _ in throw CameraFailure.calibration },
                            reader: { _,_ in XCTFail("invalid calibration cannot start a stream") })
        hub.configure(try CameraPairing(text: fixture))
        let app = Console()
        hub.startReal(app)
        XCTAssertEqual(hub.front.state, .failed(.calibration))
        XCTAssertNil(hub.front.image)
        XCTAssertFalse(hub.simulated)
    }

    @MainActor func testSyntheticPanelLayout() async throws {
        guard let output = ProcessInfo.processInfo.environment["G1_CAMERA_PREVIEW_OUTPUT"] else {
            throw XCTSkip("Optional offscreen rendering of the front camera test card.")
        }
        _ = NSApplication.shared
        let app = Console()
        app.demo()
        let hub = CameraHub()
        hub.startDemo()
        defer { hub.stop() }
        let host = NSHostingView(rootView: CameraPanel().environmentObject(app).environmentObject(hub)
            .frame(width: 910, height: 630).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 910, height: 630),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(1350))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        XCTAssertTrue(hub.frontLive)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: output))
    }
}
