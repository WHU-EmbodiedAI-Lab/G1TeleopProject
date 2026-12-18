// Offline only. Compile with G1Teleop/{USBCameraStream,WindowGeometry,LocalPreferences}.swift
// and Shared/{VuerProtocol,MsgPack}.swift. No sessions, credentials or devices required.
import Foundation
import ImageIO

@main
struct FrontStreamCheck {
    static func jpeg(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let bytes = NSMutableData()
        let writer = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    static func main() throws {
        // The front preview has independent transport and quality preferences.
        let url = USBCameraStream.endpoint(host: " pc2.local\n")
        precondition(url?.absoluteString == "wss://pc2.local:8102/v1/camera/front?fps=30&quality=auto")
        precondition(USBCameraStream.endpoint(host: "192.168.0.1")?.path == "/v1/camera/front")
        for (width, height) in [(848, 480), (640, 360)] {
            let image = USBCameraStream.decode(jpeg(width: width, height: height))
            precondition(image?.width == width && image?.height == height)
        }
        precondition(USBCameraStream.decode(Data([0xff, 0xd8, 0xff, 0xd9])) == nil)
        for badHost in ["", "pc2:8012", "pc2/v1/camera/right", "pc2?fps=15", "user@pc2"] {
            precondition(USBCameraStream.endpoint(host: badHost) == nil)
        }
        let active = USBCameraStream.Status.streaming(fps: 9.8, kbps: 127.5)
        precondition(active.live && active.fps == 9.8 && active.label.contains("KB/s"))
        let inactive = USBCameraStream.Status.waiting("连接中")
        precondition(!inactive.live && inactive.fps == 0 && inactive.label == "连接中")

        let old = Data(#"{"visible":["main","left","right"],"visibleWithVideo":["main","front"],"usbFPS":15,"swapWrists":true,"grouped":true,"following":["front","group","panel","left"],"sendRate":60}"#.utf8)
        let saved = try JSONDecoder().decode(ClientPreferences.self, from: old)
        precondition(saved.sendRate == 60)
        precondition(saved.cameraProfile == CameraProfile(fps: 30, quality: .auto))
        precondition(CameraProfile.rates == [10, 30, 60])
        for fps in CameraProfile.rates {
            for quality in CameraProfile.Quality.allCases {
                var next = saved
                let profile = CameraProfile(fps: fps, quality: quality)
                next.cameraProfile = profile
                let restored = try JSONDecoder().decode(ClientPreferences.self, from: JSONEncoder().encode(next))
                precondition(restored.cameraProfile == profile && restored.sendRate == saved.sendRate)
                precondition(restored.visible == saved.visible && restored.following == saved.following)
                let endpoint = USBCameraStream.endpoint(host: "pc2.local", profile: profile)
                precondition(endpoint?.query == "fps=\(fps)&quality=\(quality.rawValue)")
            }
        }
        let unsupported = Data(#"{"previewFPS":59,"previewQuality":"unknown","sendRate":90}"#.utf8)
        let migrated = try JSONDecoder().decode(ClientPreferences.self, from: unsupported)
        precondition(migrated.cameraProfile == CameraProfile() && migrated.sendRate == 90)
        precondition(Set((saved.following ?? []).compactMap(SpatialItem.init(rawValue:))) == [.front, .panel])
        func visible(_ selected: [String]?, paired: Bool = true, defaultOn: Bool = true) -> Set<SpatialItem> {
            ClientPreferences.visibleCameras(selected, available: paired ? SpatialItem.videoWindows : [], defaultOn: defaultOn)
        }
        precondition(visible(saved.visible) == [.front])
        precondition(visible(saved.visibleWithVideo) == [.front])
        precondition(visible(saved.visible, paired: false).isEmpty)
        precondition(visible(nil) == [.front] && visible([]).isEmpty)
        precondition(visible(nil, defaultOn: false).isEmpty)
        let encoded = try JSONEncoder().encode(saved)
        let settings = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(settings["usbFPS"] == nil && settings["swapWrists"] == nil && settings["grouped"] == nil)

        // CAMERA_MOVE carries the user's head pose, independent of the USB preview.
        let pose = (0..<16).map(Float.init)
        let camera = try MPReader.decode(VuerProtocol.cameraMove(timestampMS: 17, matrix: pose))
        precondition(camera["etype"]?.stringValue == "CAMERA_MOVE")
        precondition(camera["value"]?["camera"]?["matrix"]?.arrayValue?.count == 16)
        let hand = [Float](repeating: 0, count: 400)
        let tracking = try MPReader.decode(VuerProtocol.handMove(timestampMS: 18, left: hand, right: hand,
                                                               leftState: HandState(), rightState: HandState()))
        precondition(tracking["etype"]?.stringValue == "HAND_MOVE")
        precondition(tracking["value"]?["left"]?.arrayValue?.count == 400)
        precondition(tracking["value"]?["right"]?.arrayValue?.count == 400)
        print("Front-only USB, prior preferences and pose uplink passed")
    }
}
