import SwiftUI
import XCTest
@testable import G1Controller

final class CameraCalibrationTests: XCTestCase {
    func testCalibrationAddsANewShortcutWithoutRenumberingExistingPages() {
        XCTAssertEqual(Array(Page.allCases.prefix(9)),
                       [.dashboard, .joints, .cameras, .library, .links, .log, .traffic, .hands, .calibration])
    }

    @MainActor private func fixture(_ camera: USBCamera, root: URL) -> FrontCalibrationStore {
        let directory = root.appending(path: camera.rawValue)
        return FrontCalibrationStore(root: directory, bundled: FrontCalibrationStore.local.bundled,
                                     binary: root.appending(path: "no-model-executable"), camera: camera)
    }

    @MainActor func testThreeBundledCameraModels() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let expected: [USBCamera : (String, String, Double, Double)] = [
            .front: ("3.4", "torso_link", 680, 411.52),
            .left: ("2.1.2", "left_wrist_yaw_link", 713, 62.76),
            .right: ("2.1.4", "right_wrist_yaw_link", 625, 59.01)
        ]
        var identifiers = Set<String>()
        for camera in USBCamera.allCases {
            let store = fixture(camera, root: root)
            let checked = try store.displayProfile()
            let exp = try XCTUnwrap(expected[camera])
            XCTAssertEqual(camera.port, exp.0)
            XCTAssertEqual(camera.parentLink, exp.1)
            XCTAssertTrue(checked.isDefault)
            XCTAssertEqual(checked.report.rectifiedFx, exp.2)
            XCTAssertEqual(checked.report.originM[2] * 1000, exp.3, accuracy: 0.01)
            XCTAssertEqual(checked.optics.D.count, 4)
            XCTAssertEqual(checked.optics.K[0][0], checked.report.fx)
            XCTAssertEqual(checked.optics.P[1][1], checked.report.rectifiedFx)
            XCTAssertFalse(checked.report.motionValidated)
            XCTAssertTrue(identifiers.insert(checked.report.id).inserted)
        }
        XCTAssertTrue(identifiers.contains("280fd9377c5e1b78"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor func testIndependentImportsRecoveryAndMalformedWristFiles() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let left = fixture(.left, root: root)
        let right = fixture(.right, root: root)
        let front = fixture(.front, root: root)
        let source = root.appending(path: "相机标定 前向与手腕")
        try files.copyItem(at: left.bundled, to: source)
        let a = try left.perform(.load(source))
        let b = try right.perform(.load(source))
        XCTAssertFalse(a.isDefault)
        XCTAssertNotEqual(a.directory, b.directory)
        XCTAssertTrue(try front.displayProfile().isDefault)
        XCTAssertFalse(files.fileExists(atPath: a.directory.appending(path: USBCamera.right.fileName).path))
        XCTAssertFalse(files.fileExists(atPath: b.directory.appending(path: USBCamera.front.fileName).path))
        XCTAssertTrue(try left.perform(.useDefault).isDefault)
        XCTAssertEqual(try right.displayProfile().directory, b.directory)

        let path = source.appending(path: USBCamera.right.fileName)
        let original = try Data(contentsOf: path)
        try Data(contentsOf: source.appending(path: USBCamera.left.fileName)).write(to: path)
        XCTAssertThrowsError(try right.perform(.load(source)))
        try (original + Data("\n".utf8)).write(to: path)
        XCTAssertThrowsError(try right.perform(.load(source)))
        try original.write(to: path)
        let extrinsic = source.appending(path: "handeye-extrinsics.json")
        let json = try String(contentsOf: extrinsic, encoding: .utf8)
        try Data(json.replacingOccurrences(of: "right_wrist_yaw_link", with: "left_wrist_yaw_link").utf8)
            .write(to: extrinsic)
        XCTAssertThrowsError(try right.perform(.load(source)))
        try files.removeItem(at: source)
        XCTAssertEqual(try right.displayProfile().directory, b.directory)
        try files.removeItem(at: b.directory.appending(path: USBCamera.right.fileName))
        XCTAssertThrowsError(try right.displayProfile())
        XCTAssertTrue(try right.perform(.useDefault).isDefault)
        XCTAssertTrue(try left.displayProfile().isDefault)
    }

    @MainActor func testInvalidLensAndProjection() async throws {
        let uri = FrontCalibrationStore.local.bundled.appending(path: USBCamera.left.fileName)
        let lens = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: uri)) as? [String: Any])
        let bad: [(String, Any)] = [
            ("camera", "right"), ("image_size", [1280,720]), ("port", "3.4"),
            ("D", [0]), ("D", [true, 0, 0, 0]), ("K", [[0,1,2]]),
            ("K", [[1,0,0],[0,0,0],[0,0,1]]), ("D", [-1,0,0,0]),
            ("K", [[9999,0,950],[0,9999,530],[0,0,1]])
        ]
        for (key,value) in bad {
            var invalid = lens
            invalid[key] = value
            let data = try JSONSerialization.data(withJSONObject: invalid)
            XCTAssertThrowsError(try CameraOptics.decode(data, camera: .left), key)
        }
    }

    func testSeparateDisplayPreferencesAndFallbacks() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(CameraDisplaySettings.preference(.front, defaults: defaults).fps, 60)
        XCTAssertEqual(CameraDisplaySettings.preference(.left, defaults: defaults).fps, 30)
        CameraDisplaySettings.save(.left, fps: 10, quality: "smooth", defaults: defaults)
        CameraDisplaySettings.save(.right, fps: 60, quality: "detail", defaults: defaults)
        CameraDisplaySettings.save(.left, fps: 120, quality: "raw", defaults: defaults)
        XCTAssertEqual(CameraDisplaySettings.preference(.front, defaults: defaults).quality, "auto")
        XCTAssertEqual(CameraDisplaySettings.preference(.left, defaults: defaults).quality, "smooth")
        XCTAssertEqual(CameraDisplaySettings.preference(.left, defaults: defaults).fps, 10)
        XCTAssertEqual(CameraDisplaySettings.preference(.right, defaults: defaults).quality, "detail")
        XCTAssertEqual(CameraDisplaySettings.preference(.right, defaults: defaults).fps, 60)
    }

    @MainActor func testCalibrationPanelOffline() async throws {
        guard let output = ProcessInfo.processInfo.environment["G1_CALIBRATION_PREVIEW_OUTPUT"] else {
            throw XCTSkip("Set G1_CALIBRATION_PREVIEW_OUTPUT for an offline camera calibration preview.")
        }
        _ = NSApplication.shared
        let app = Console()
        app.demo()
        app.page = .calibration
        let hub = CameraHub()
        defer { hub.stop() }
        let host = NSHostingView(rootView: CameraCalibrationPanel(selected: .right)
            .environmentObject(app).environmentObject(hub)
            .frame(width: 910, height: 630).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 910, height: 630),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(1300))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        XCTAssertTrue(hub.simulated)
        XCTAssertTrue(hub.feed(.right).fresh(at: ProcessInfo.processInfo.systemUptime))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: output))
    }
}
