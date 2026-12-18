// macOS 上用与头显相同的客户端测量前向广角接收和解码，仅读取帧计数，不保存图片。
// xcrun swiftc -O G1Teleop/USBCameraStream.swift tools/usb_stream_probe.swift -o /tmp/usb-stream-probe
// 依次传主机、秒数，可选目标帧率和画质。标准输入两行分别为配对令牌和证书 DER 的 SHA-256。
import Foundation

@main
struct USBStreamProbe {
    @MainActor final class Counter {
        private var first: ContinuousClock.Instant?
        private var last: ContinuousClock.Instant?
        private var maxGap = Duration.zero
        private var size = ""
        private var count = 0
        var status: USBCameraStream.Status = .waiting("未连接")
        func record(width: Int, height: Int) {
            let now = ContinuousClock.now
            if first == nil { first = now }
            if let last { maxGap = max(maxGap, now - last) }
            last = now
            size = "\(width)×\(height)"
            count += 1
        }
        func report(_ name: String, from start: ContinuousClock.Instant) -> Bool {
            guard let first, let last, count > 1, last > first else {
                print("\(name): \(count) frames, \(status.label)")
                return false
            }
            let rate = Double(count - 1) / ((last - first) / .seconds(1))
            print("\(name): \(size), \(count) frames, " +
                  String(format: "%.1f fps, first %.0f ms, max gap %.0f ms",
                         rate, (first - start) / .milliseconds(1), maxGap / .milliseconds(1)))
            return status.live
        }
    }

    @MainActor static func main() async {
        let args = CommandLine.arguments
        guard (args.count == 3 || args.count == 5), let seconds = Int(args[2]), (1...300).contains(seconds),
              let fps = Int(args.count == 5 ? args[3] : "30"), CameraProfile.rates.contains(fps),
              let quality = CameraProfile.Quality(rawValue: args.count == 5 ? args[4] : "auto"),
              let token = readLine(), let pin = readLine() else {
            print("Usage: usb-stream-probe <host> <seconds> [10|30|60 auto|smooth|balanced|detail] (stdin: token then SHA-256)")
            exit(2)
        }
        let counter = Counter()
        let start = ContinuousClock.now
        let stream = Task {
            await USBCameraStream.run(host: args[1], profile: .init(fps: fps, quality: quality), token: token, pin: pin) {
                counter.record(width: $0.width, height: $0.height)
            } onStatus: { value in
                counter.status = value
            }
        }
        try? await Task.sleep(for: .seconds(seconds))
        stream.cancel()
        await stream.value
        if !counter.report("front \(fps) \(quality.rawValue) · \(counter.status.label)", from: start) { exit(1) }
    }
}
