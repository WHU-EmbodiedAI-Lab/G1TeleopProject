import AppKit
import SwiftUI
import XCTest
@testable import G1Controller

final class JointListTests: XCTestCase {
    // Expected SDK order in the "全部" view, independent of the production row IDs.
    private let ranges = [15..<22, 22..<29, 12..<15, 0..<6, 6..<12]

    func testJointIDsCoverEachSDKAxisExactlyOnce() {
        let sections = JointList.sections
        XCTAssertEqual(sections.map(\.title), ["左臂", "右臂", "腰部", "左腿", "右腿"])
        XCTAssertEqual(sections.map(\.indices), ranges)
        XCTAssertEqual(sections.flatMap(\.indices).sorted(), Array(0..<29))
    }

    @MainActor private func findTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = findTable(child) { return table }
        }
        return nil
    }

    // Capture only the value column of our offscreen synthetic fixture. There is
    // no screen recording, OCR, image file, device session or network connection.
    @MainActor private func valueRows(_ host: NSView, count: Int) throws -> [Data] {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let table = try XCTUnwrap(findTable(host))
        XCTAssertEqual(table.numberOfRows, count)
        let box = table.convert(table.bounds, to: host)
        let column = NSRect(x: box.maxX - 116, y: box.minY, width: 96, height: box.height)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: column))
        host.cacheDisplay(in: column, to: rep)
        let data = try XCTUnwrap(rep.bitmapData)
        let scale = CGFloat(rep.pixelsHigh) / column.height
        return (0..<table.numberOfRows).map { row in
            let rect = table.convert(table.rect(ofRow: row), to: host).insetBy(dx: 0, dy: 3)
            let y = host.isFlipped ? rect.minY - column.minY : column.maxY - rect.maxY
            let start = max(0, Int(y * scale))
            let end = min(rep.pixelsHigh, Int((y + rect.height) * scale))
            guard start < end else {
                XCTFail("Row \(row) is outside the rendered table")
                return Data()
            }
            return Data(bytes: data + start * rep.bytesPerRow, count: (end - start) * rep.bytesPerRow)
        }
    }

    @MainActor func testEachSDKAxisUpdatesOnlyItsOwnRenderedRow() async throws {
        _ = NSApplication.shared
        let app = Console()
        let bounds = NSRect(x: 0, y: 0, width: 760, height: 1510)
        func list(_ values: [Double]) -> some View {
            JointList(joints: values)
                .environmentObject(app)
                .environment(\.layoutDirection, .leftToRight)
                .frame(width: bounds.width, height: bounds.height)
                .background(Color.white)
                .transaction { $0.disablesAnimations = true }
        }
        var angles = Snapshot.neutral
        let host = NSHostingView(rootView: list(angles))
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.close() }
        window.display()
        try await Task.sleep(for: .milliseconds(180))

        // Include section headers when translating SDK indices to AppKit rows.
        let rows: [Int?] = ranges.flatMap { [nil] + $0.map(Optional.some) }
        var previous = try valueRows(host, count: rows.count)
        for sdk in 0..<29 {
            angles[sdk] += 0.123
            host.rootView = list(angles)
            try await Task.sleep(for: .milliseconds(65))
            let current = try valueRows(host, count: rows.count)
            let changed = zip(previous, current).enumerated().compactMap { index, values in
                values.0 == values.1 ? nil : index
            }
            let expected = try XCTUnwrap(rows.firstIndex(of: sdk))
            XCTAssertEqual(changed, [expected], "Incorrect List reuse after changing SDK joint \(sdk)")
            previous = current
        }
    }
}
