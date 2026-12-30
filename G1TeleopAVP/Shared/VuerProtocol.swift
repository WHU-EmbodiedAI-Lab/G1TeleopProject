//
//  VuerProtocol.swift
//  G1Teleop
//
//  机器人端 Vuer 兼容 WebSocket 协议的原生实现。
//
//  ── 上行（App → 机器人）────────────────────────────────────────────
//  HAND_MOVE     手部 25 个关节的 4x4 位姿，摊平成 25*16 = 400 个 float
//                （列主序，OpenXR 约定，local-floor 参考系）
//                机载端按以下偏移读取标准格式。
//                  arm_pose    = hand_data[0:16]           ← 第 0 个关节 = wrist
//                  position[i] = hand_data[i*16+12 .. +14] ← 只用平移
//                双方协商 xyz32-v1 后，每手只传腕部 16 项和其余 24 个点的 XYZ。
//  CAMERA_MOVE   头部位姿，服务端读 event.value["camera"]["matrix"]
//
//  视频仅走前向 USB 连接，动捕连接不解析场景或图像。
//
//  省略非腕关节旋转时，旧格式用整数 0 占位。紧凑格式只去掉这些
//  占位符，双手每帧减少 2 × 24 × 13 = 624 字节，坐标仍是 float32。
//

import Foundation

// MARK: - 手部状态

/// 对应 vuer 客户端 Hands 组件里的 handState
public struct HandState: Equatable {
    public var pinch: Bool = false
    public var pinchValue: Double = 1.0
    public var squeeze: Bool = false
    public var squeezeValue: Double = 1.0
    public var tap: Bool = false
    public var tapValue: Double = 1.0

    public init() {}
}

public enum VuerProtocol {
    /// 一手 25 个关节 × 16 = 400
    public static let jointsPerHand = 25
    public static let floatsPerHand = jointsPerHand * 16

    // MARK: 编码

    /// 手部 25 个关节的位姿 → HAND_MOVE 的 msgpack 字节
    /// - Parameters:
    ///   - left/right: 400 个 float，列主序 4x4，单位米，OpenXR 约定
    ///   - sendRotations: 发送所有旋转分量时始终保留完整矩阵。
    ///   - compactHands: 仅在当前连接协商成功且不发送旋转分量时省略占位符。
    public static func handMove(
        timestampMS: Int64,
        left: [Float],
        right: [Float],
        leftState: HandState,
        rightState: HandState,
        sendRotations: Bool = false,
        compactHands: Bool = false
    ) -> Data {
        precondition(left.count == floatsPerHand, "左手应为 \(floatsPerHand) 个 float")
        precondition(right.count == floatsPerHand, "右手应为 \(floatsPerHand) 个 float")

        let message = MPValue.map([
            ("ts", .int(timestampMS)),
            ("etype", .string("HAND_MOVE")),
            ("key", .string("hands")),
            ("value", .map([
                ("left", encodeHand(left, sendRotations: sendRotations, compactHands: compactHands)),
                ("right", encodeHand(right, sendRotations: sendRotations, compactHands: compactHands)),
                ("leftState", encodeState(leftState)),
                ("rightState", encodeState(rightState)),
            ])),
        ])
        return MPWriter.encode(message)
    }

    /// 头部位姿 → CAMERA_MOVE 的 msgpack 字节
    public static func cameraMove(timestampMS: Int64, matrix: [Float],
                                  returnSession: (runtime: Int, epoch: Int)? = nil,
                                  manualSession: (runtime: Int, epoch: Int)? = nil) -> Data {
        precondition(matrix.count == 16, "头部位姿应为 16 个 float")
        var fields: [(String, MPValue)] = [
            ("ts", .int(timestampMS)),
            ("etype", .string("CAMERA_MOVE")),
            ("key", .string("defaultCamera")),
            ("value", .map([
                ("camera", .map([
                    ("matrix", .array(matrix.map { MPValue.float32($0) })),
                ])),
            ])),
        ]
        if let session = returnSession {
            fields.append(("return_runtime", .int(Int64(session.runtime))))
            fields.append(("return_epoch", .int(Int64(session.epoch))))
        } else if let session = manualSession {
            fields.append(("manual_runtime", .int(Int64(session.runtime))))
            fields.append(("manual_epoch", .int(Int64(session.epoch))))
        }
        return MPWriter.encode(.map(fields))
    }

    private static func encodeHand(_ poses: [Float], sendRotations: Bool, compactHands: Bool) -> MPValue {
        if sendRotations { return .array(poses.map(MPValue.float32)) }
        var items = [MPValue]()
        items.reserveCapacity(compactHands ? 16 + 3 * (jointsPerHand - 1) : floatsPerHand)
        // 两种格式都以原精度发送腕部矩阵和全部关节位置。
        for k in 0 ..< 16 { items.append(.float32(poses[k])) }
        for joint in 1 ..< jointsPerHand {
            let base = joint * 16
            if !compactHands { for _ in 0 ..< 12 { items.append(.int(0)) } }
            for k in 12 ..< 15 { items.append(.float32(poses[base + k])) }
            if !compactHands { items.append(.int(0)) }
        }
        return .array(items)
    }

    private static func encodeState(_ s: HandState) -> MPValue {
        .map([
            ("pinch", .bool(s.pinch)),
            ("pinchValue", .float32(Float(s.pinchValue))),
            ("squeeze", .bool(s.squeeze)),
            ("squeezeValue", .float32(Float(s.squeezeValue))),
            ("tap", .bool(s.tap)),
            ("tapValue", .float32(Float(s.tapValue))),
        ])
    }
}
