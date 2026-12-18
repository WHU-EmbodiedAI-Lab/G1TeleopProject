import Foundation

struct FrontCalibration: Sendable {
    struct Report: Decodable, Sendable {
        let valid: Bool
        let fx, fy, cx, cy, rectifiedFx: Double
        let originM: [Double]
        let motionValidated: Bool
        let id: String
    }

    let directory: URL
    let isDefault: Bool
    let report: Report
    let optics: CameraOptics

    var title: String { isDefault ? "本机默认" : "自定义" }
    var arguments: [String] { ["--camera-calibration", directory.path, "--camera-id", report.id] }

    static func message(for code: String) -> String? {
        switch code {
        case "camera_pair_mismatch": "前向相机内外参不匹配或文件已经改变，请重新导入同一组标定。"
        case "invalid_camera_intrinsics": "前向相机内参无效。请检查 1920 × 1080 鱼眼参数及 USB 端口。"
        case "invalid_camera_extrinsics": "前向相机外参无效。请检查相机到 torso_link 的变换矩阵和单位。"
        case "invalid_camera_calibration": "无法读取前向相机标定，请重新导入或恢复默认。"
        default: nil
        }
    }
}

struct FrontCalibrationStore: Sendable {
    enum Request: Sendable { case refresh, useDefault, load(URL) }
    struct Failure: LocalizedError {
        let reason: String
        init(_ reason: String) { self.reason = reason }
        var errorDescription: String? { reason }
    }
    private struct Selection: Codable {
        let folder: String
        let id: String?
        static let bundled = Selection(folder: "default", id: nil)
    }

    let root: URL
    let bundled: URL
    let binary: URL
    var camera: USBCamera = .front
    private var selectionFile: URL { root.appending(path: "selection.json") }

    @MainActor static var local: Self { local(for: .front) }

    @MainActor static func local(for camera: USBCamera) -> Self {
        // The signed .app copies Model directly. SwiftPM uses its own bundle for tests.
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        let folder: String
        switch camera {
        case .front: folder = "FrontCamera"
        case .left: folder = "LeftCamera"
        case .right: folder = "RightCamera"
        }
        return Self(root: URL.applicationSupportDirectory.appending(path: "G1Controller").appending(path: folder),
                    bundled: (bundle.resourceURL ?? bundle.bundleURL).appending(path: "Model/FrontCamera"),
                    binary: MacVla.bin, camera: camera)
    }

    // Called off the main actor. The native checker uses the exact parser and camera
    // geometry used by inference. It receives no connection or execution arguments.
    private func check(_ directory: URL, isDefault: Bool, checkModel: Bool = true) throws -> FrontCalibration {
        let checked = try FrontCalibration.read(camera, directory: directory, isDefault: isDefault)
        guard checkModel, camera == .front else { return checked }
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = ["--check-camera", directory.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw Failure("无法启动本机标定检查，请核对 g1_stage_c 安装。") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard process.terminationStatus == 0,
              let report = try? decoder.decode(FrontCalibration.Report.self, from: data),
              report.valid, report.fx > 0, report.fy > 0, report.rectifiedFx > 0,
              report.originM.count == 3, report.id.utf8.count == 16,
              report.id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            struct Rejection: Decodable { let error: String }
            let code = try? decoder.decode(Rejection.self, from: data).error
            throw Failure(FrontCalibration.message(for: code ?? "") ?? "标定检查未通过，请核对本机推理程序和标定文件。")
        }
        guard checked.report.id == report.id else {
            throw Failure("前向标定校验期间文件发生变化，请重新检查。")
        }
        return checked
    }

    private func save(_ selection: Selection) throws {
        try JSONEncoder().encode(selection).write(to: selectionFile, options: .atomic)
    }

    private func active(checkModel: Bool) throws -> FrontCalibration {
        guard let selection = try? JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionFile)) else {
            throw Failure("当前标定选择已损坏或丢失，请重新导入或恢复默认。")
        }
        if selection.folder == "default", selection.id == nil {
            return try check(bundled, isDefault: true, checkModel: checkModel)
        }
        guard let uuid = UUID(uuidString: selection.folder), uuid.uuidString == selection.folder,
              let id = selection.id else { throw Failure("当前标定记录无效，请重新导入或恢复默认。") }
        let result = try check(root.appending(path: uuid.uuidString), isDefault: false, checkModel: checkModel)
        guard result.report.id == id else { throw Failure("已保存的标定发生变化，请重新导入或恢复默认。") }
        return result
    }

    func displayProfile() throws -> FrontCalibration {
        try perform(.refresh, checkModel: false)
    }

    func perform(_ request: Request, checkModel: Bool = true) throws -> FrontCalibration {
        let files = FileManager.default
        // Only a fresh installation with no settings directory implicitly uses the bundle.
        do {
            let attrs = try files.attributesOfItem(atPath: root.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                throw Failure("本机标定目录无效。")
            }
        } catch CocoaError.fileReadNoSuchFile {
            if case .refresh = request { return try check(bundled, isDefault: true, checkModel: checkModel) }
            try files.createDirectory(at: root, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try save(.bundled)
        }
        switch request {
        case .refresh:
            return try active(checkModel: checkModel)
        case .useDefault:
            let result = try check(bundled, isDefault: true)
            try save(.bundled)
            return result
        case .load(let source):
            // Validate the private copy, then replace one small selector atomically.
            // Never mix two generations or depend on the source directory remaining.
            let folder = UUID().uuidString
            let destination = root.appending(path: folder)
            try files.createDirectory(at: destination, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            do {
                for name in [camera.fileName, "handeye-extrinsics.json"] {
                    let url = source.appending(path: name)
                    guard let data = try? TapeStore.data(url) else {
                        throw Failure("无法读取 \(name)，请选含两份标定 JSON 的文件夹。")
                    }
                    try data.write(to: destination.appending(path: name), options: .atomic)
                }
                let result = try check(destination, isDefault: false)
                try save(Selection(folder: folder, id: result.report.id))
                return result
            } catch {
                try? files.removeItem(at: destination)
                throw error
            }
        }
    }
}
