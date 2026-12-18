import AppKit
import SwiftUI
import XCTest
@testable import G1Controller

final class PresentationTests: XCTestCase {
    @MainActor func testTelemetryReflectsTrackingWithoutMacLease() {
        var s = Snapshot.preview
        s.macOnline = false
        s.visionOnline = true
        s.visionFollowing = true
        XCTAssertEqual(TelemetryPanel.visionStatus(s).label, "跟随中")
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "未启用")
        s.trackingHold = true
        XCTAssertEqual(TelemetryPanel.visionStatus(s).label, "跟随暂停")
        s.trackingHold = false
        s.trackingRecovery = true
        XCTAssertEqual(TelemetryPanel.visionStatus(s).label, "恢复跟随中")
        s.mode = .stopped
        s.locked = true
        s.visionFollowing = false
        XCTAssertEqual(TelemetryPanel.visionStatus(s).label, "追踪在线")
        XCTAssertEqual(TelemetryPanel.visionStatus(nil).label, "未知")
    }

    @MainActor func testAPIAvailabilityIsDistinctFromActiveTargets() {
        var s = Snapshot.preview
        XCTAssertEqual(TelemetryPanel.apiStatus(nil).label, "未知")
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "未启用")
        s.apiAvailable = true
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "可接入")
        s.visionFollowing = true
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "未启用")
        s.visionFollowing = false
        s.returning = true
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "未启用")
        s.returning = false
        s.mode = .api
        s.apiOnline = true
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "接收中")
        s.apiOnline = false
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "可接入")
        s.apiAvailable = nil
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "等待目标")
        s.apiAvailable = true
        s.mode = .stopped
        s.locked = true
        XCTAssertEqual(TelemetryPanel.apiStatus(s).label, "未启用")
    }

    // Opt-in rendering of our own, synthetic fixture. No screen access.
    @MainActor func testPreview() async throws {
        guard let out = ProcessInfo.processInfo.environment["G1_PREVIEW_OUTPUT"] else {
            throw XCTSkip("Set G1_PREVIEW_OUTPUT to render an offline preview.")
        }
        _ = NSApplication.shared
        let c=Console()
        var state = Snapshot.preview
        state.visionIndependent = true
        state.mode = .vision
        state.reason = "startup"
        state.visionOnline = false
        state.active = false
        state.runtimeReady = false
        state.holdConfirmed = false
        state.macOnline = false
        c.spaceStopActive = true
        c.showFixture(state)
        c.record("机载控制桥已连接。")
        c.record("机载状态 · Vision Pro（startup）")
        c.record("未检测到头显追踪。")
        let host=NSHostingView(rootView:Dashboard().environmentObject(c).environmentObject(CameraHub())
            .frame(width:916,height:666).background(Color(nsColor:.windowBackgroundColor)))
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:916,height:666),styleMask:.borderless,backing:.buffered,defer:false)
        window.contentView=host
        window.appearance=NSAppearance(named:.aqua)
        window.isReleasedWhenClosed=false
        defer { window.close() }
        window.display()
        try await Task.sleep(for:.milliseconds(450))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let rep=try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
        host.cacheDisplay(in:host.bounds,to:rep)
        func findScene(_ node:NSView) -> BodyRenderer? {
            if let scene=node as? BodyRenderer {return scene}
            for view in node.subviews { if let s=findScene(view) {return s} }
            return nil
        }
        let scene=try XCTUnwrap(findScene(host))
        let robot=scene.snapshot()
        let rect=scene.convert(scene.bounds,to:host)
        let final=NSImage(size:host.bounds.size,flipped:host.isFlipped) { bounds in
            NSImage(cgImage:rep.cgImage!,size:host.bounds.size).draw(in:bounds,from:.zero,operation:.copy,fraction:1,respectFlipped:true,hints:nil)
            robot.draw(in:rect,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
            return true
        }
        let file=try XCTUnwrap(NSBitmapImageRep(data:final.tiffRepresentation!)?.representation(using:.png,properties:[:]))
        try file.write(to:URL(fileURLWithPath:out))
    }
}
