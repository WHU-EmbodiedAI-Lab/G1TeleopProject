import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum CameraTestCard {
    static func play(_ camera: USBCamera = .front, deliver: @escaping CameraDelivery) async throws {
        guard let channel = LibraryCamera(rawValue: camera.rawValue) else { throw CameraFailure.invalid }
        var tick = 0
        while !Task.isCancelled {
            let next = ContinuousClock.now + .milliseconds(100)
            let packet = try autoreleasepool {
                try CameraPacket(jpeg: jpeg(channel, tick: tick), received: ProcessInfo.processInfo.systemUptime)
            }
            try Task.checkCancellation()
            await deliver(packet)
            tick &+= 1
            try await Task.sleep(until: next, clock: .continuous)
        }
    }

    static func jpeg(_ id: LibraryCamera, tick: Int) throws -> Data {
        let width = 848, height = 480
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CameraFailure.invalid
        }
        let accent: CGColor
        let code: String
        switch id {
        case .front: accent = CGColor(red: 0.16, green: 0.84, blue: 0.80, alpha: 1); code = "01   FRONT"
        case .left: accent = CGColor(red: 0.54, green: 0.66, blue: 1, alpha: 1); code = "02   LEFT WRIST"
        case .right: accent = CGColor(red: 1, green: 0.64, blue: 0.32, alpha: 1); code = "03   RIGHT WRIST"
        }
        let white = CGColor(gray: 0.97, alpha: 1)
        let base = CGColor(red: 0.055, green: 0.09, blue: 0.14, alpha: 1)
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: CGColor) {
            context.setFillColor(color)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        func text(_ value: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat, _ color: CGColor) {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
            let attrs = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, value as CFString, attrs))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        rect(0, 0, 848, 480, base)
        let grid = accent.copy(alpha: 0.15)!
        for i in 0...20 { rect(24 + 40 * CGFloat(i), 40, 1, 400, grid) }
        for i in 0...10 { rect(24, 40 + 40 * CGFloat(i), 800, 1, grid) }
        for i in 0..<8 {
            let x = 34 + 97 * CGFloat(i)
            rect(x, 15, 96, 8, CGColor(gray: 0.13 + CGFloat(i) * 0.12, alpha: 1))
        }
        text(code, 26, 39, 395, white)
        text("TEST CARD", 26, 663, 395, accent)
        text("848 x 480", 20, 40, 57, white)
        text(String(format: "#%06d", tick % 1_000_000), 21, 718, 57, white)
        context.setStrokeColor(accent)
        for r: CGFloat in [128, 94, 34] {
            context.setLineWidth(r == 94 ? 4 : 1)
            context.strokeEllipse(in: CGRect(x: 424 - r, y: 240 - r, width: r * 2, height: r * 2))
        }
        context.setLineWidth(5)
        let phase = CGFloat(tick % 100) * .pi / 50
        context.addArc(center: CGPoint(x: 424, y: 240), radius: 128, startAngle: phase,
                       endAngle: phase + .pi / 4, clockwise: false)
        context.strokePath()
        for sign: CGFloat in [-1, 1] {
            rect(424 + sign * 150 - 23, 239, 46, 2, white)
            rect(423, 240 + sign * 139 - 14, 2, 28, white)
        }
        let glyph: String = id == .front ? "F" : (id == .left ? "L" : "R")
        text(glyph, 38, 413, 226, white)
        let x: CGFloat = id == .left ? 85 : (id == .right ? 682 : 85)
        for origin in id == .front ? [x, 682] : [x] {
            for i in 0..<6 {
                let len = CGFloat(3 + 2 * i)
                rect(origin + CGFloat(i * 15), 153, len, 174, accent)
            }
        }
        let bytes = NSMutableData()
        guard let image = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CameraFailure.invalid }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CameraFailure.invalid }
        return bytes as Data
    }
}
