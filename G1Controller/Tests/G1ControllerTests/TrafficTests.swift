import AppKit
import os
import SwiftUI
import XCTest
@testable import G1Controller

final class TrafficTests: XCTestCase {
    func testRealChannelsAreSeparateAndHistoryExpires() {
        let time = OSAllocatedUnfairLock(initialState: 101.25)
        let meter = TrafficMeter(clock: { time.withLock { $0 } })
        XCTAssertNil(meter.snapshot().flow([.front]).total)
        meter.add(.front, toG1: 3, fromG1: 100)
        XCTAssertEqual(TrafficPeer.mac.channels.map(\.1), [.supervision, .front, .left, .right])
        meter.add(.supervision, toG1: 91, fromG1: 200)
        meter.vision(trackingToG1: 100, trackingFromG1: 30, videoToG1: 4, videoFromG1: 5_000)
        time.withLock { $0 += 1 }
        let s = meter.snapshot()
        XCTAssertEqual(TrafficPeer.mac.flow(s).total, BytePair(toG1: 94, fromG1: 300))
        XCTAssertEqual(TrafficPeer.mac.flow(s).rate, BytePair(toG1: 47, fromG1: 150))
        XCTAssertEqual(s.flow([.front]).history.last?.fromG1, 100)
        XCTAssertEqual(TrafficPeer.vision.flow(s).total, BytePair(toG1: 104, fromG1: 5_030))
        XCTAssertNil(TrafficPeer.api.flow(s).total)
        time.withLock { $0 += 61 }
        let stale = TrafficPeer.mac.flow(meter.snapshot())
        XCTAssertNil(stale.rate)
        XCTAssertEqual(stale.total?.sum, 394)
        XCTAssertEqual(stale.history.map(\.sum).reduce(0,+), 0)
        for _ in 0..<130 {
            time.withLock { $0 += 1 }
            meter.add(.front, fromG1: 10)
        }
        XCTAssertLessThanOrEqual(meter.snapshot().entries[.front]?.seconds.count ?? 100, 61)
        meter.clear()
        XCTAssertTrue(meter.snapshot().entries.isEmpty)
    }
    func testAPIBaselineOutOfOrderRestartAndMalformedSamples() {
        let meter = TrafficMeter()
        let generation = meter.startAPI()
        func observe(_ text: String?) { meter.api(header: text, generation: generation) }
        let key = "1234567890abcdef,"
        observe(key + "10000,21000,40")
        for bad in [nil, "", "123,6,7,1", key + "-100,999999,1000", key + "10001,21001,42,",
                    key + "1000,100,1", key + "123,456,01", key + "10000000000000000000,0,1"] { observe(bad) }
        XCTAssertNil(meter.snapshot().flow([.api]).total)
        observe(key + "10300,24000,41")
        observe(key + "10300,24000,41")
        XCTAssertEqual(meter.snapshot().flow([.api]).total, BytePair(toG1: 300, fromG1: 3_000))
        observe("aaaaaaaaaaaaaaaa,10,20,1")
        observe("aaaaaaaaaaaaaaaa,16,22,2")
        XCTAssertEqual(meter.snapshot().flow([.api]).total?.sum, 3_308)
        meter.clear()
        observe("aaaaaaaaaaaaaaaa,30,25,3")
        XCTAssertEqual(meter.snapshot().flow([.api]).total?.sum, 17)
        let next = meter.startAPI()
        observe("aaaaaaaaaaaaaaaa,9000,9000,9")
        meter.api(header: key + "100,200,1", generation: next)
        meter.api(header: key + "120,256,2", generation: next)
        XCTAssertEqual(meter.snapshot().flow([.api]).total?.sum, 93)
    }
    func testConcurrentCameraAndControlTraffic() {
        let meter = TrafficMeter()
        DispatchQueue.concurrentPerform(iterations: 4_000) { n in
            meter.add(n % 2 == 0 ? .front : .supervision, toG1: 3, fromG1: 719)
        }
        XCTAssertEqual(TrafficPeer.mac.flow(meter.snapshot()).total, BytePair(toG1: 12_000, fromG1: 2_876_000))
        XCTAssertEqual(TrafficText.rate(1_500_000), "1.50 MB/s")
        XCTAssertEqual(TrafficText.rate(nil), "—")
        XCTAssertEqual(TrafficText.bytes(0), "0 B")
    }

    @MainActor func testTrafficPreview() async throws {
        guard let out = ProcessInfo.processInfo.environment["G1_TRAFFIC_PREVIEW_OUTPUT"] else {
            throw XCTSkip("Set G1_TRAFFIC_PREVIEW_OUTPUT to render a synthetic snapshot.")
        }
        _ = NSApplication.shared
        let view = NSHostingView(rootView: TrafficPanel(demo: true, simulation: true)
            .frame(width: 885, height: 700).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 885, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }
}
