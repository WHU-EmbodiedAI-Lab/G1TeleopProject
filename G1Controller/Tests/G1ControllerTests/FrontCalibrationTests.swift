import XCTest
@testable import G1Controller

final class FrontCalibrationTests: XCTestCase {
    // Set G1_CALIBRATION_CHECKER to run the same tests against the built native
    // checker. The fallback fixture accepts only the two-argument offline check.
    @MainActor private func fixture() throws -> FrontCalibrationStore {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let bundled = FrontCalibrationStore.local.bundled
        let binary: URL
        if let path = ProcessInfo.processInfo.environment["G1_CALIBRATION_CHECKER"] {
            binary = URL(fileURLWithPath: path)
        } else {
            binary = folder.appending(path: "fixture")
            let script = #"""
            #!/bin/sh
            [ "$#" -eq 2 ] && [ "$1" = "--check-camera" ] || exit 2
            [ -r "$2/handeye-extrinsics.json" ] || exit 1
            if ! cmp -s "$2/front-1920x1080.json" "\#(bundled.path)/front-1920x1080.json"; then
                echo '{"valid":false,"error":"camera_pair_mismatch"}'
                exit 1
            fi
            echo '{"valid":true,"id":"280fd9377c5e1b78","fx":760.08765,"fy":759.9894,"cx":968.79,"cy":564.34,"rectified_fx":680,"origin_m":[0.08898,0.00024,0.41152],"motion_validated":false}'
            """#
            try Data(script.utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        return FrontCalibrationStore(root: folder.appending(path: "本机 标定"), bundled: bundled, binary: binary)
    }

    @MainActor func testBundledCalibrationAndNativeArguments() async throws {
        let store = try fixture()
        let profile = try store.perform(.refresh)
        XCTAssertTrue(profile.isDefault)
        XCTAssertEqual(profile.report.fx, 760.088, accuracy: 0.001)
        XCTAssertEqual(profile.report.rectifiedFx, 680)
        XCTAssertEqual(profile.report.originM[2], 0.41152, accuracy: 0.00001)
        XCTAssertFalse(profile.report.motionValidated)
        XCTAssertEqual(profile.arguments, ["--camera-calibration", store.bundled.path,
                                           "--camera-id", "280fd9377c5e1b78"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
    }

    @MainActor func testImportIsByteExactAndFailedReplacementPreservesSelection() async throws {
        let store = try fixture()
        let source = store.root.deletingLastPathComponent().appending(path: "选择 文件夹")
        try FileManager.default.copyItem(at: store.bundled, to: source)
        let imported = try store.perform(.load(source))
        XCTAssertFalse(imported.isDefault)
        XCTAssertNotEqual(imported.directory, source)
        for name in ["front-1920x1080.json", "handeye-extrinsics.json"] {
            XCTAssertEqual(try Data(contentsOf: imported.directory.appending(path: name)),
                           try Data(contentsOf: store.bundled.appending(path: name)))
        }
        let intr = source.appending(path: "front-1920x1080.json")
        try (Data(contentsOf: intr) + Data("\n".utf8)).write(to: intr, options: .atomic)
        XCTAssertThrowsError(try store.perform(.load(source))) { error in
            XCTAssertTrue(error.localizedDescription.contains("不匹配"), error.localizedDescription)
        }
        try FileManager.default.removeItem(at: intr)
        XCTAssertThrowsError(try store.perform(.load(source)))
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try store.perform(.refresh).directory, imported.directory)
        try FileManager.default.removeItem(at: imported.directory.appending(path: "handeye-extrinsics.json"))
        XCTAssertThrowsError(try store.perform(.refresh))
        XCTAssertTrue(try store.perform(.useDefault).isDefault)
        XCTAssertTrue(try store.perform(.refresh).isDefault)
    }

    @MainActor func testTamperedSelectionDoesNotRevertToDefault() async throws {
        let store = try fixture()
        let camera = try store.perform(.load(store.bundled))
        let selection = store.root.appending(path: "selection.json")
        var text = try String(contentsOf: selection, encoding: .utf8)
        text = text.replacingOccurrences(of: camera.report.id, with: "0000000000000000")
        try Data(text.utf8).write(to: selection, options: .atomic)
        XCTAssertThrowsError(try store.perform(.refresh))
        try Data("{}".utf8).write(to: selection, options: .atomic)
        XCTAssertThrowsError(try store.perform(.refresh))
        try FileManager.default.removeItem(at: selection)
        XCTAssertThrowsError(try store.perform(.refresh))
        XCTAssertTrue(try store.perform(.useDefault).isDefault)
    }

    @MainActor func testOnlyLocalNeedsCheckedCalibrationAndErrorsAreSpecific() async {
        let robot = VlaTask.defaults(for: .right, target: .robot)
        let local = VlaTask.defaults(for: .right, target: .local)
        let console = Console(taskCatalog: .init(tasks: [robot], selectedID: robot.id))
        let mac = Console(taskCatalog: .init(tasks: [local], selectedID: local.id))
        XCTAssertTrue(mac.launchIssue?.contains("标定") == true)
        XCTAssertEqual(console.launchIssue, console.vlaStartIssue)
        for code in ["camera_pair_mismatch", "invalid_camera_calibration",
                     "invalid_camera_intrinsics", "invalid_camera_extrinsics"] {
            let line = #"{"accepted":false,"error":"\#(code)"}"#
            let message = VlaResponse.failure(line, state: nil)
            XCTAssertTrue(message?.contains("前向相机") == true, code)
        }
    }
}
