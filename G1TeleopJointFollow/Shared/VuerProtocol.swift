//
//  VuerProtocol.swift
//  G1Teleop
//
//  机器人端 xr_teleoperate 的 WebSocket 协议（vuer 0.0.60）原生实现。
//
//  ── 上行（App → 机器人）────────────────────────────────────────────
//  HAND_MOVE     手部 25 个关节的 4x4 位姿，摊平成 25*16 = 400 个 float
//                （列主序，OpenXR 约定，local-floor 参考系）
//                服务端 televuer.py 的 on_hand_move 就是这么切的：
//                  arm_pose    = hand_data[0:16]           ← 第 0 个关节 = wrist
//                  position[i] = hand_data[i*16+12 .. +14] ← 只用平移
//  CAMERA_MOVE   头部位姿，服务端读 event.value["camera"]["matrix"]
//
//  ── 下行（机器人 → App）────────────────────────────────────────────
//  UPSERT        data.nodes[] 里 tag == "ImageBackground" 的节点，
//                src 字段是裸 JPEG 字节（vuer 里 format="jpeg"）
//  其余 SET/ADD/REMOVE/NOOP 本 App 不需要，直接丢弃。
//
//  带宽：400 float/手 × 2 手。若按 float32 全发 ≈ 3.4 KB/帧，
//  90 Hz 就是 300 KB/s。实测中旋转分量对遥操没用（服务端
//  return_hand_rot_data 默认 False），所以默认只发平移，
//  旋转填整数 0（1 字节），一帧降到 ≈ 1.4 KB。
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

// MARK: - 下行图像帧

public struct VuerImageFrame {
    /// 节点 key，单目是 "background-mono"，双目是 background-left/right
    public var key: String
    public var jpeg: Data
    public var aspect: Float
    public var height: Float
    public var distance: Float

    public init(key: String, jpeg: Data, aspect: Float, height: Float, distance: Float) {
        self.key = key
        self.jpeg = jpeg
        self.aspect = aspect
        self.height = height
        self.distance = distance
    }
}

public enum VuerProtocol {
    /// 一手 25 个关节 × 16 = 400
    public static let jointsPerHand = 25
    public static let floatsPerHand = jointsPerHand * 16

    // MARK: 编码

    /// 手部 25 个关节的位姿 → HAND_MOVE 的 msgpack 字节
    /// - Parameters:
    ///   - left/right: 400 个 float，列主序 4x4，单位米，OpenXR 约定
    ///   - sendRotations: 是否发送旋转分量。false 时非腕关节的旋转填 0，
    ///     服务端只会读它们的平移分量，握手（dex-retargeting）也只用位置。
    public static func handMove(
        timestampMS: Int64,
        left: [Float],
        right: [Float],
        leftState: HandState,
        rightState: HandState,
        sendRotations: Bool = false
    ) -> Data {
        precondition(left.count == floatsPerHand, "左手应为 \(floatsPerHand) 个 float")
        precondition(right.count == floatsPerHand, "右手应为 \(floatsPerHand) 个 float")

        let message = MPValue.map([
            ("ts", .int(timestampMS)),
            ("etype", .string("HAND_MOVE")),
            ("key", .string("hands")),
            ("value", .map([
                ("left", encodeHand(left, sendRotations: sendRotations)),
                ("right", encodeHand(right, sendRotations: sendRotations)),
                ("leftState", encodeState(leftState)),
                ("rightState", encodeState(rightState)),
            ])),
        ])
        return MPWriter.encode(message)
    }

    /// 头部位姿 → CAMERA_MOVE 的 msgpack 字节
    public static func cameraMove(timestampMS: Int64, matrix: [Float]) -> Data {
        precondition(matrix.count == 16, "头部位姿应为 16 个 float")
        let message = MPValue.map([
            ("ts", .int(timestampMS)),
            ("etype", .string("CAMERA_MOVE")),
            ("key", .string("defaultCamera")),
            ("value", .map([
                ("camera", .map([
                    ("matrix", .array(matrix.map { MPValue.float32($0) })),
                ])),
            ])),
        ])
        return MPWriter.encode(message)
    }

    private static func encodeHand(_ poses: [Float], sendRotations: Bool) -> MPValue {
        var items = [MPValue]()
        items.reserveCapacity(floatsPerHand)
        for joint in 0 ..< jointsPerHand {
            let base = joint * 16
            if sendRotations || joint == 0 {
                // 腕关节（joint 0）必须整矩阵发，服务端拿它当手臂末端位姿
                for k in 0 ..< 16 {
                    items.append(.float32(poses[base + k]))
                }
            } else {
                // 0..11 旋转、15 齐次位 → 整数 0（1 字节），12..14 平移 → float32
                for _ in 0 ..< 12 { items.append(.int(0)) }
                for k in 12 ..< 15 { items.append(.float32(poses[base + k])) }
                items.append(.int(0))
            }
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

    // MARK: 解码

    /// 解析一条服务端消息，抽出其中的图像节点
    /// - Returns: etype 与图像帧（可能为空）
    public static func parseInbound(_ data: Data) -> (etype: String, images: [VuerImageFrame]) {
        guard let root = try? MPReader.decode(data) else { return ("", []) }
        let etype = root["etype"]?.stringValue ?? ""
        guard etype == "UPSERT" || etype == "SET" || etype == "UPDATE" || etype == "ADD" else {
            return (etype, [])
        }

        var nodes = [MPValue]()
        let payload = root["data"]
        if let direct = payload?["nodes"]?.arrayValue {
            nodes = direct
        } else if let children = payload?["bgChildren"]?.arrayValue {
            // SET 场景树：节点嵌在 Scene 的 bgChildren 里
            nodes = children
        } else if let children = payload?["children"]?.arrayValue {
            nodes = children
        }

        var frames = [VuerImageFrame]()
        for node in nodes {
            guard node["tag"]?.stringValue == "ImageBackground",
                  let jpeg = node["src"]?.dataValue, !jpeg.isEmpty
            else { continue }
            frames.append(VuerImageFrame(
                key: node["key"]?.stringValue ?? "background",
                jpeg: jpeg,
                aspect: node["aspect"]?.doubleValue.map(Float.init) ?? 1,
                height: node["height"]?.doubleValue.map(Float.init) ?? 1.4,
                distance: node["distanceToCamera"]?.doubleValue.map(Float.init) ?? 0.8
            ))
        }
        return (etype, frames)
    }
}
