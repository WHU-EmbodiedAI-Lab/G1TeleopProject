import XCTest
@testable import G1Controller

extension Snapshot {
    static var preview: Snapshot {
        let angles = Array(neutral.suffix(14))
        return Snapshot(epoch: 1, sample: 1, mode: .vision, locked: false, reason: "preview",
                macOnline: false, visionOnline: true, visionFollowing: false, apiOnline: false,
                ready: true, q: angles, battery: 82, visionBattery: 64, visionPowerState: "charging", visionPowerAgeMs: 25, rpy: [0.012,-0.026,0.053], joints: neutral,
                feedbackAgeMs: 8, handLeft: [0.25,0.35,0.56,0.55,0.5,0.56],
                handRight: [0.12,0.16,0.23,0.18,0.22,0.21], handAgeMs: 9,
                touchLeft: [21,35,12,8,3], touchRight: [1,5,4,2,0], touchAgeMs: 11,
                touchUnit: "%", touchSource: "simulation", holdConfirmed: true, simulation: true, active: true,
                returning: false, holdErrorRad: 0, runtimeReady: true,
                supervisionRequired: false, visionIndependent: true, macStopOnly: true)
    }
}

extension Console {
    func demo() { showFixture(.preview) }
}

final class ConsoleTests: XCTestCase {
    func testModelHierarchyAndJointIDs() throws {
        XCTAssertEqual(Part.axes.compactMap(\.index), Array(0..<29))
        XCTAssertEqual(Part.axes[18].name,"left_elbow_link")
        XCTAssertEqual(Part.axes[25].name,"right_elbow_link")
        let data=try Data(contentsOf:Part.file("bin"))
        XCTAssertEqual(Part.all.filter{$0.geometry(data) != nil}.count,68)
        let names=Set(Part.all.map(\.name))
        for part in Part.all {
            if let p=part.parent { XCTAssertTrue(names.contains(p)) }
            if let i=part.index {
                let b=try XCTUnwrap(part.limits)
                XCTAssertTrue((b[0]...b[1]).contains(Snapshot.neutral[i]))
            }
        }
    }
    func testPanAndHeadsetStatus() {
        let start=Orbit(azimuth:0,tilt:0)
        let rotated=start.moved(horizontal:60,vertical:60)
        XCTAssertLessThan(rotated.azimuth,0)
        XCTAssertLessThan(rotated.tilt,0)
        XCTAssertEqual(start.moved(horizontal:0,vertical:-1000).tilt,1.10)
        XCTAssertEqual(start.moved(horizontal:0,vertical:1000).tilt,-0.70)
        var s=Snapshot.preview
        XCTAssertEqual(s.headsetLevel,64)
        XCTAssertTrue(s.headsetCharging)
        s.visionPowerAgeMs=3000
        XCTAssertNil(s.headsetLevel)
        XCTAssertFalse(s.headsetCharging)
        s.visionPowerAgeMs=1
        s.visionBattery=0
        XCTAssertEqual(s.headsetLevel,0)
    }

    func testStatusRejectsInconsistency() throws {
        let encoder=JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let s=Snapshot.preview
        XCTAssertEqual(try Snapshot.decode(encoder.encode(s)),s)
        var bad=s
        bad.joints=[0]
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(bad)))
        bad=s
        bad.locked=true
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(bad)))
        bad=s
        bad.battery=107
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(bad)))
    }
    @MainActor func testStopInPreviewNeverRestartsMotion() async {
        let c = Console()
        c.demo()
        XCTAssertEqual(c.snapshot?.mode, .vision)
        c.stop()
        XCTAssertEqual(c.snapshot?.locked, true)
        c.stop()
        XCTAssertEqual(c.snapshot?.mode, .stopped)
        XCTAssertEqual(c.snapshot?.visionFollowing, false)
        c.endSession()
        XCTAssertNil(c.snapshot)
        XCTAssertFalse(c.monitoring)
    }
}
