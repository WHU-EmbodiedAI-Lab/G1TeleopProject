import ARKit
import CoreImage
import Foundation
import QuartzCore
import simd
import VisionEntitlementServices

private func flat(_ m: simd_float4x4) -> [Float]? {
    let values = (0..<4).flatMap { [m[$0].x, m[$0].y, m[$0].z, m[$0].w] }
    return values.allSatisfy(\.isFinite) ? values : nil
}

private func appendLine(_ object: [String: Any], to file: FileHandle) throws {
    var data = try JSONSerialization.data(withJSONObject: object)
    data.append(0x0a)
    try file.write(contentsOf: data)
}

/// Ownership of files is split by stream. Hand tracking never waits for disk or JPEG conversion.
final class CaptureFrames: @unchecked Sendable {
    static let names = ["hands.ndjson", "main-left.mjpeg", "main-left.ndjson"]
    private let hands: FileHandle, jpeg: FileHandle, index: FileHandle
    private let handQueue = DispatchQueue(label: "g1.capture.hand", qos: .utility)
    private let capacity = DispatchSemaphore(value: 48)
    private let lock = NSLock()
    private var left = 0, right = 0, dropped = 0, camera = 0
    private var lastHandTimestamp: [Bool: TimeInterval] = [:]
    private var handError: String?, cameraError: String?
    private var started = CACurrentMediaTime()
    private var lastSample: [String: Double] = [:]
    private var gapCount: [String: Int] = [:]
    private var nextOffset: UInt64 = 0
    private let context = CIContext(options: [.cacheIntermediates: false])

    init(in directory: URL) throws {
        func open(_ name: String) throws -> FileHandle {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url, options: .withoutOverwriting)
            return try FileHandle(forWritingTo: url)
        }
        hands = try open(Self.names[0]); jpeg = try open(Self.names[1]); index = try open(Self.names[2])
    }

    func markStarted() { lock.withLock { started = CACurrentMediaTime() } }

    // Only call under lock. Count loss of tracked input exceeding one second.
    private func arrived(_ key: String, at time: Double) {
        if time - (lastSample[key] ?? started) > 1 { gapCount[key, default: 0] += 1 }
        lastSample[key] = time
    }

    func gaps(through end: Double) -> [String: Int] {
        lock.withLock {
            var gaps = gapCount
            for key in ["left_hand", "right_hand", "main_camera"] {
                if end - (lastSample[key] ?? started) > 1 { gaps[key, default: 0] += 1 }
            }
            return gaps
        }
    }

    /// Called synchronously from the existing ARKit polling loop before retargeting.
    @MainActor func hand(_ anchor: HandAnchor) {
        let isLeft = anchor.chirality == .left
        guard lastHandTimestamp[isLeft] != anchor.timestamp else { return }
        lastHandTimestamp[isLeft] = anchor.timestamp
        guard capacity.wait(timeout: .now()) == .success else {
            lock.withLock { dropped += 1 }
            return
        }
        let wall = CaptureAPI.unixNS(), mono = CACurrentMediaTime()
        handQueue.async { [self] in
            defer { capacity.signal() }
            guard lock.withLock({ handError == nil }) else { return }
            let joints: [[String: Any]] = anchor.handSkeleton?.allJoints.map {
                ["name": $0.name.description, "tracked": $0.isTracked,
                 "anchor_from_joint": flat($0.anchorFromJointTransform) as Any? ?? NSNull()]
            } ?? []
            do {
                try appendLine(["side": isLeft ? "left" : "right", "tracked": anchor.isTracked,
                                "source_monotonic_s": anchor.timestamp, "received_monotonic_s": mono,
                                "received_unix_ns": wall, "joints": joints,
                                "origin_from_anchor": flat(anchor.originFromAnchorTransform) as Any? ?? NSNull()], to: hands)
                if anchor.isTracked && !joints.isEmpty {
                    lock.withLock {
                        if isLeft { left += 1 } else { right += 1 }
                        arrived(isLeft ? "left_hand" : "right_hand", at: mono)
                    }
                }
            } catch { lock.withLock { handError = error.localizedDescription } }
        }
    }

    /// Single camera task. Signed enterprise builds supply real ARKit camera samples.
    func writeCamera(_ sample: CameraFrame.Sample) throws {
        let wall = CaptureAPI.unixNS(), mono = CACurrentMediaTime()
        let image = CIImage(cvPixelBuffer: sample.pixelBuffer)
        guard let data = context.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]) else {
            throw CaptureFailure("头显相机 JPEG 编码失败")
        }
        let k = sample.parameters.intrinsics
        let intrinsics = (0..<3).flatMap { [k[$0].x, k[$0].y, k[$0].z] }
        try jpeg.write(contentsOf: data)
        try appendLine(["source_monotonic_s": sample.parameters.captureTimestamp, "received_unix_ns": wall,
                        "received_monotonic_s": mono, "width": Int(image.extent.width), "height": Int(image.extent.height),
                        "offset": nextOffset, "length": data.count, "exposure_s": sample.parameters.exposureDuration,
                        "intrinsics": intrinsics, "extrinsics": flat(sample.parameters.extrinsics) as Any? ?? NSNull()], to: index)
        nextOffset += UInt64(data.count)
        lock.withLock { camera += 1; arrived("main_camera", at: mono) }
    }

    func statistics() -> (left: Int, right: Int, dropped: Int, camera: Int, handError: String?, cameraError: String?) {
        lock.withLock { (left, right, dropped, camera, handError, cameraError) }
    }

    /// Camera task has already stopped. Enqueue closure on the hand queue to drain accepted samples in order.
    func close() async {
        await withCheckedContinuation { continuation in
            handQueue.async { [self] in
                for (handle, isHand) in [(hands, true), (jpeg, false), (index, false)] {
                    do { try handle.synchronize(); try handle.close() }
                    catch {
                        lock.withLock {
                            if isHand { handError = error.localizedDescription } else { cameraError = error.localizedDescription }
                        }
                    }
                }
                continuation.resume()
            }
        }
    }
}

enum MainCameraCapture {
    static var availability: String? {
        guard Bundle.main.object(forInfoDictionaryKey: "G1MainCameraEnabled") as? String == "YES" else {
            return "未启用 Apple 企业主相机权限"
        }
        if #available(visionOS 26, *) {
            let license = EnterpriseLicenseDetails.shared
            guard license.licenseStatus == .valid, license.isApproved(for: .mainCameraAccess) else {
                return "Apple 企业许可无效或未获主相机授权"
            }
        }
        return CameraFrameProvider.isSupported ? nil : "系统没有可用主相机"
    }

    static func record(to files: CaptureFrames, state: @escaping @Sendable (String) async -> Void) async {
        if let reason = availability { await state(reason); return }
        let session = ARKitSession()
        defer { session.stop() }
        let auth = await session.requestAuthorization(for: [.cameraAccess])
        guard !Task.isCancelled else { return }
        guard auth[.cameraAccess] == .allowed else { await state("头显主相机访问未获授权"); return }
        do {
            let provider = CameraFrameProvider()
            try await session.run([provider])
            let formats = CameraVideoFormat.supportedVideoFormats(for: .main, cameraPositions: [.left])
            guard let format = formats.min(by: { $0.frameSize.height < $1.frameSize.height }),
                  let updates = provider.cameraFrameUpdates(for: format) else {
                throw CaptureFailure("没有可用的左主相机图像流")
            }
            await state("等待头显主相机首帧")
            var last = -Double.infinity
            try await withTaskCancellationHandler {
                for await frame in updates {
                    guard !Task.isCancelled else { return }
                    guard let sample = frame.sample(for: .left),
                          sample.parameters.captureTimestamp - last >= 1.0 / 15.0 - 0.001 else { continue }
                    try autoreleasepool { try files.writeCamera(sample) }
                    if last == -.infinity { await state("头显左主相机采集中") }
                    last = sample.parameters.captureTimestamp
                }
                if !Task.isCancelled { await state("头显主相机数据流提前结束") }
            } onCancel: { session.stop() }
        } catch {
            if !Task.isCancelled { await state(error.localizedDescription) }
        }
    }
}
