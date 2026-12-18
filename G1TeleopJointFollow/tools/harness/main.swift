//
//  harness_main.swift
//  G1Teleop 联调命令行工具（macOS）
//
//  与 visionOS App 共用 Shared/ 里同一份代码：
//    MsgPack.swift / VuerProtocol.swift / VuerClient.swift
//  所以它能验证的东西，就是真机上跑的东西：
//    · wss 自签名 TLS 握手
//    · msgpack 编解码与字段布局（服务端切片的偏移量对不对）
//    · 90 Hz 上行是否真的稳，一帧多少字节
//    · 下行 UPSERT → JPEG 是否解析得出来
//
//  用法：
//    bash tools/run_harness.sh                       # 连 127.0.0.1:8012
//    bash tools/run_harness.sh 192.168.123.164 8012 90 8
//

import Foundation

let args = CommandLine.arguments
let host = args.count > 1 ? args[1] : "127.0.0.1"
let port = args.count > 2 ? (Int(args[2]) ?? 8012) : 8012
let hz = args.count > 3 ? (Double(args[3]) ?? 90) : 90
let seconds = args.count > 4 ? (Double(args[4]) ?? 6) : 6
/// 第 5 个参数为 1 时只收不发：不发送任何 HAND_MOVE，机器人绝不会动。
/// 首次连真机时先用这个确认握手与图传，再决定是否开始上报位姿。
let recvOnly = args.count > 5 && args[5] == "1"

let client = VuerClient()
var images = 0
var lastJPEG = 0
var handMessages = 0
var camMessages = 0
var bytesOut = 0
var camBytesOut = 0
let startedAt = Date()

var realConnectedAt: Date?

client.onState = { s in
    print("[state] \(s)")
    if s == .connected, realConnectedAt == nil { realConnectedAt = Date() }
}
client.onImage = { frame in
    images += 1
    lastJPEG = frame.jpeg.count
}
client.onEventType = { _ in }

print("[*] 连接 wss://\(host):\(port)/  （\(hz) Hz，\(seconds) s）")
client.connect(host: host, port: port)

RunLoop.main.run(until: Date().addingTimeInterval(1.5))

guard client.state == .connected else {
    print("[!] 没连上：\(client.state)")
    exit(2)
}
// 图像流从连接成功那一刻就开始推，下行 fps 要用真实握手完成时间做起点
let connectedAt = realConnectedAt ?? Date()

if recvOnly {
    print("[*] 只收不发：不启动发送循环，机器人不会收到任何手部数据")
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    let dt = Date().timeIntervalSince(connectedAt)
    print("")
    print("──── 只收不发 ────")
    print(String(format: "下行图像         : %d 帧 / %.2f s = %.1f fps，最近一帧 JPEG %d 字节",
                 images, dt, Double(max(images, 0)) / max(dt, 0.001), lastJPEG))
    print("上行             : 0 字节（未发送 HAND_MOVE）")
    print("状态             : \(client.state)")
    client.disconnect()
    exit(images > 0 ? 0 : 3)
}

/// 造一帧假手部数据：25 个关节 × 16 个 float（列主序 4x4）
func makeHand(time t: Double, side: Double) -> [Float] {
    var poses = [Float](repeating: 0, count: VuerProtocol.floatsPerHand)
    for joint in 0 ..< VuerProtocol.jointsPerHand {
        let base = joint * 16
        // 单位旋转 + 手指链沿 -y 依次排开（只为让数值有变化，不追求解剖学正确）
        poses[base + 0] = 1
        poses[base + 5] = 1
        poses[base + 10] = 1
        poses[base + 15] = 1
        let reach = Float(joint) * 0.02
        poses[base + 12] = Float(side) * 0.15 + Float(sin(t)) * 0.1
        poses[base + 13] = 1.1 - reach + Float(cos(t * 0.7)) * 0.05
        poses[base + 14] = -0.30 - Float(joint % 5) * 0.05
    }
    return poses
}

var state = HandState()
state.pinchValue = 0.02
state.squeezeValue = 0.05

let timerQueue = DispatchQueue(label: "harness.tick", qos: .userInteractive)
let timer = DispatchSource.makeTimerSource(queue: timerQueue)
let interval = 1.0 / max(hz, 1)
timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))

var tick = 0
var sendErrors = 0

timer.setEventHandler {
    let t = Date().timeIntervalSince(startedAt)
    let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
    let left = makeHand(time: t, side: -1)
    let right = makeHand(time: t, side: 1)
    let data = VuerProtocol.handMove(
        timestampMS: nowMS,
        left: left,
        right: right,
        leftState: state,
        rightState: state,
        sendRotations: false
    )
    handMessages += 1
    bytesOut += data.count
    tick += 1
    Task {
        await client.send(data)
        if tick % 3 == 0 {
            let head = makeHand(time: t, side: 0) // 复用一下，只当 16 个数用
            let cam = VuerProtocol.cameraMove(timestampMS: nowMS, matrix: Array(head[0..<16]))
            camMessages += 1
            camBytesOut += cam.count
            await client.send(cam)
        }
    }
}
let windowStart = Date()
timer.resume()

RunLoop.main.run(until: Date().addingTimeInterval(seconds))
timer.cancel()
let windowEnd = Date()

// 再等一会儿收尾
RunLoop.main.run(until: Date().addingTimeInterval(0.6))

let endedAt = Date()
let elapsed = endedAt.timeIntervalSince(startedAt)
let window = windowEnd.timeIntervalSince(windowStart)
let downWindow = endedAt.timeIntervalSince(connectedAt)
let avg = Double(handMessages) / window
let handBytesPerFrame = bytesOut / max(handMessages, 1)
let handKBps = Double(bytesOut) / window / 1024
let totalKBps = Double(bytesOut + camBytesOut) / window / 1024
print("")
print("──── 结果 ────")
print(String(format: "上行 HAND_MOVE   : %d 帧 / %.2f s = %.1f Hz（目标 %.0f）", handMessages, window, avg, hz))
print(String(format: "上行带宽         : %.1f KB/s（单帧 %d 字节），%d 个 CAMERA_MOVE 共 %d 字节/帧",
             handKBps, handBytesPerFrame, camMessages, camBytesOut / max(camMessages, 1)))
print(String(format: "上行合计         : %.1f KB/s（动捕 + 头显位姿）", totalKBps))
print(String(format: "下行图像         : %d 帧 / %.2f s = %.1f fps，最近一帧 JPEG %d 字节",
             images, downWindow, Double(images) / downWindow, lastJPEG))
print(String(format: "客户端统计       : 已发 %d 条，已收 %d 条", client.messagesSent, client.messagesReceived))
print(String(format: "总耗时           : %.2f s（含连接 %.2f s）", elapsed, connectedAt.timeIntervalSince(startedAt)))
print("状态             : \(client.state)")
client.disconnect()
exit(images > 0 ? 0 : 3)
