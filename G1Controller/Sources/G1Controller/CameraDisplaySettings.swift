import Foundation
import CryptoKit

enum USBCamera: String, CaseIterable, Identifiable, Codable, Sendable {
    case front, left, right
    var id: String { rawValue }
    var title: String {
        switch self {
        case .front: "头部广角"
        case .left: "左手腕"
        case .right: "右手腕"
        }
    }
    var port: String {
        switch self {
        case .front: "3.4"
        case .left: "2.1.2"
        case .right: "2.1.4"
        }
    }
    var parentLink: String { self == .front ? "torso_link" : rawValue + "_wrist_yaw_link" }
    var fileName: String { rawValue + "-1920x1080.json" }
    var defaultFPS: Int { self == .front ? 60 : 30 }
}

/// Display preferences are independent of camera capture and training data.
struct CameraDisplaySettings: Equatable, Sendable {
    static let rates = [10, 30, 60]
    static let qualities = ["auto", "smooth", "balanced", "detail"]
    static func label(_ quality: String) -> String {
        switch quality {
        case "smooth": "流畅"
        case "balanced": "均衡"
        case "detail": "高清"
        default: "自动"
        }
    }

    let fps: Int
    let quality: String
    let intrinsic: URL
    let id: String
    let optics: CameraOptics

    private static func key(_ camera: USBCamera) -> String { "usbCameraDisplay." + camera.rawValue }

    static func preference(_ camera: USBCamera, defaults: UserDefaults = .standard) -> (fps: Int, quality: String) {
        let values = defaults.dictionary(forKey: key(camera))
        let fps = values?["fps"] as? Int ?? camera.defaultFPS
        let quality = values?["quality"] as? String ?? "auto"
        return (rates.contains(fps) ? fps : camera.defaultFPS, qualities.contains(quality) ? quality : "auto")
    }

    static func save(_ camera: USBCamera, fps: Int, quality: String, defaults: UserDefaults = .standard) {
        guard rates.contains(fps), qualities.contains(quality) else { return }
        defaults.set(["fps": fps, "quality": quality], forKey: key(camera))
    }

    // Used when opening/reopening a feed. Do not spawn the MPS executable on the main actor.
    @MainActor static func current(_ camera: USBCamera) throws -> Self {
        let result = try FrontCalibrationStore.local(for: camera).displayProfile()
        let display = preference(camera)
        return .init(fps: display.fps, quality: display.quality,
                     intrinsic: result.directory.appending(path: camera.fileName), id: result.report.id,
                     optics: result.optics)
    }
}

/// Original full sensor intrinsics and target pinhole projection for the preview.
struct CameraOptics: Equatable, Sendable {
    let K: [[Double]]
    let D: [Double]
    let P: [[Double]]

    private struct Lens: Decodable {
        struct Projection: Decodable {
            let K: [[Double]], D: [Double], model: String, image_size: [Int]
        }
        let K: [[Double]], D: [Double], model: String, image_size: [Int]
        let camera: String, port: String, distortion_order: [String]
        let rectified_preview: Projection
    }

    static func decode(_ data: Data, camera: USBCamera) throws -> Self {
        guard let lens = try? JSONDecoder().decode(Lens.self, from: data),
              lens.camera == camera.rawValue, lens.port == camera.port,
              lens.image_size == [1920,1080], lens.model == "fisheye",
              lens.distortion_order == ["k1","k2","k3","k4"],
              lens.D.count == 4, lens.D.allSatisfy(\.isFinite),
              lens.rectified_preview.image_size == [1920,1080],
              lens.rectified_preview.model == "pinhole", lens.rectified_preview.D == [0,0,0,0,0],
              validMatrix(lens.K), validMatrix(lens.rectified_preview.K) else {
            throw FrontCalibrationStore.Failure("\(camera.title)内参无效。请核对 USB \(camera.port)、图像尺寸和鱼眼参数。")
        }
        let optics = Self(K: lens.K, D: lens.D, P: lens.rectified_preview.K)
        guard optics.validProjection else {
            throw FrontCalibrationStore.Failure("\(camera.title)的投影参数会导致图像翻折或超出视野。")
        }
        return optics
    }

    private static func validMatrix(_ k: [[Double]]) -> Bool {
        k.count == 3 && k.allSatisfy { $0.count == 3 && $0.allSatisfy(\.isFinite) } &&
            k[0][0] > 0 && k[1][1] > 0 && k[0][1] == 0 && k[1][0] == 0 && k[2] == [0,0,1] &&
            (0..<1920).contains(k[0][2]) && (0..<1080).contains(k[1][2])
    }

    private var validProjection: Bool {
        let maxX = max(P[0][2], 1919 - P[0][2]) / P[0][0]
        let maxY = max(P[1][2], 1079 - P[1][2]) / P[1][1]
        let maxTheta = atan(hypot(maxX, maxY))
        for i in 1...256 {
            let t = maxTheta * Double(i) / 256
            let t2 = t*t, t4 = t2*t2, t6 = t4*t2, t8 = t4*t4
            let slope = 1 + 3*D[0]*t2 + 5*D[1]*t4 + 7*D[2]*t6 + 9*D[3]*t8
            guard slope.isFinite, slope > 0 else { return false }
        }
        // Screen edge samples catch a collapsed or substantially out-of-frame projection.
        func source(_ u: Double, _ v: Double) -> (x: Double, y: Double) {
            let x = (u - P[0][2])/P[0][0], y = (v - P[1][2])/P[1][1]
            let r = hypot(x, y), t = atan(r), t2 = t*t
            let s = r == 0 ? 1 : t/r * (1 + t2*(D[0]+t2*(D[1]+t2*(D[2]+t2*D[3]))))
            return (K[0][2]+x*s*K[0][0], K[1][2]+y*s*K[1][1])
        }
        for i in 0...64 {
            let u = Double(i) * 1919/64, v = Double(i) * 1079/64
            for p in [source(0,v),source(1919,v),source(u,0),source(u,1079)] {
                guard (0...1919).contains(p.x), (0...1079).contains(p.y) else { return false }
            }
        }
        return source(1919,540).x - source(0,540).x >= 1 && source(960,1079).y - source(960,0).y >= 1
    }
}

private struct HandEyeCalibration: Decodable {
    struct Mount: Decodable {
        let parent: String, port: String, optical_frame: String, intrinsics_file: String, intrinsics_sha256: String
        let T_parent_camera: [[Double]], T_camera_parent: [[Double]]

        var validPose: Bool {
            let a = T_parent_camera, b = T_camera_parent
            guard [a,b].allSatisfy({ matrix in
                matrix.count == 4 && matrix.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isFinite) }
                    && matrix[3] == [0,0,0,1]
            }) else { return false }
            for i in 0..<3 {
                let j = (i+1)%3, k = (i+2)%3
                let cross = a[0][j]*a[1][k] - a[0][k]*a[1][j]
                guard abs(cross - a[2][i]) < 1e-6 else { return false }
                for col in 0..<4 {
                    var product = 0.0
                    for m in 0..<4 { product += b[i][m]*a[m][col] }
                    guard abs(product - (i == col ? 1 : 0)) < 1e-6 else { return false }
                    if col < 3, abs(b[i][col] - a[col][i]) >= 1e-6 { return false }
                }
            }
            return true
        }
    }

    let schema: String, translation_unit: String, body_reference: String, optical_axes: [String], image_size: [Int]
    let motion_validated: Bool?
    let mounts: [String: Mount]
}

extension FrontCalibration {
    /// A preview reads the exact byte pair selected by the user. The VLA additionally
    /// runs the native reader before launch and binds its result to this same ID.
    static func read(_ camera: USBCamera, directory: URL, isDefault: Bool) throws -> Self {
        guard let raw = try? TapeStore.data(directory.appending(path: camera.fileName)),
              let mount = try? TapeStore.data(directory.appending(path: "handeye-extrinsics.json")) else {
            throw FrontCalibrationStore.Failure("\(camera.title)标定文件缺失或不可读，请重新导入或恢复默认。")
        }
        let optics = try CameraOptics.decode(raw, camera: camera)
        guard let ext = try? JSONDecoder().decode(HandEyeCalibration.self, from: mount),
              ext.schema == "g1-usb-handeye-v1", ext.translation_unit == "m",
              ext.body_reference == "torso_link", ext.image_size == [1920,1080],
              ext.optical_axes == ["right","down","forward"],
              let lens = ext.mounts[camera.rawValue], lens.port == camera.port, lens.parent == camera.parentLink,
              lens.optical_frame == camera.rawValue + "_usb_optical", lens.intrinsics_file == camera.fileName,
              lens.validPose else {
            throw FrontCalibrationStore.Failure("\(camera.title)外参无效，请核对父连杆、光学坐标系和变换矩阵。")
        }
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let hash = digest(raw)
        guard hash == lens.intrinsics_sha256 else {
            throw FrontCalibrationStore.Failure("\(camera.title)内外参不匹配，请导入同一组标定。")
        }
        let id = String(digest(Data((hash + digest(mount)).utf8)).prefix(16))
        let report = Report(valid: true, fx: optics.K[0][0], fy: optics.K[1][1],
                            cx: optics.K[0][2], cy: optics.K[1][2], rectifiedFx: optics.P[0][0],
                            originM: lens.T_parent_camera.prefix(3).map { $0[3] },
                            motionValidated: ext.motion_validated == true, id: id)
        return .init(directory: directory, isDefault: isDefault, report: report, optics: optics)
    }
}
