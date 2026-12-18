import SwiftUI

struct Tape: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var group: String
    var notes: String
    let created: Date
    var duration: Double
    let simulated: Bool
    let source: String
    var cameraCounts: [String:Int] = [:]
    var sampleCount = 0
    var jointCount = 0
    var touchCount = 0
    var touchStatusCount: Int?
    var touchReferenceCount: Int?
    var handCount = 0
    var interrupted = false
    var dropped = 0
    // Persist the recorder's provenance independently of the user-editable fields.
    var robot: RobotEpisode?
    var isEmergency: Bool { robot?.kind == .emergency }
    var usesCameraCalibration: Bool { !simulated && (robot != nil || source == "G1 · USB") }
}

struct TapePoint: Codable, Sendable {
    var t: Double
    var joints: [Double]?
    var rpy: [Double]?
    var handLeft: [Double]?
    var handRight: [Double]?
    var touchLeft: [Double?]?
    var touchRight: [Double?]?
    var touchUnit: String?
    var touchSource: String?
    var mode: String?
    var tick: Int?
    var handAgeMs: Double?
    var touchAgeMs: Double?
    var visionBattery: Int?
    var battery: Double?
    var dq: [Double]?
    var feedbackAgeMs: Double?
    // Acquisition clocks belong to the PC2 boot, not wall or Mac time.
    var touchLeftNs: Int64?, touchRightNs: Int64?
    var touchLeftAgeMs: Double?, touchRightAgeMs: Double?
    var touchRawLeft: [[Double]?]?
    var touchRawRight: [[Double]?]?
    // Unverified raw channels only for a pure sustained-trigger flag (0x04).
    // Never substitute them for accepted readings, including at zero load.
    var touchTimeoutLeft: [[Double]?]?, touchTimeoutRight: [[Double]?]?
    var touchStatusLeft: [UInt16?]?, touchStatusRight: [UInt16?]?
    var sample: Int?
    var epoch: Int?
    var handLeftDQ: [Double]?
    var handRightDQ: [Double]?
}

struct TapeFrame: Codable, Sendable {
    var t: Double
    var camera: String
    var index: Int
    var robotOriginal: Bool?

    // The server uses independent zero-based indices. Derive the filename from
    // validated fields, never by resolving a path read from a manifest.
    var robotPath: String? {
        guard let channel = TapeStore.cameras.firstIndex(of: camera),
              (1..<100_000_000).contains(index) else { return nil }
        return String(format: "colors/%06d_color_%d.jpg", index - 1, channel)
    }

    func url(in folder: URL) -> URL {
        if robotOriginal == true, let path = robotPath { return folder.appending(path: path) }
        return folder.appendingPathComponent(camera).appendingPathComponent(String(format:"%08d.jpg",index))
    }
}

struct TapePlayback: Sendable {
    let folder: URL
    let samples: [TapePoint]
    let frames: [String:[TapeFrame]]
    func sample(at t:Double) -> TapePoint? {
        select(samples,t,maxGap:0.28) { $0.t }
    }
    func frame(at t:Double, camera:String) -> URL? {
        frameSample(at:t,camera:camera)?.url(in:folder)
    }
    func frameSample(at t:Double,camera:String) -> TapeFrame? {
        select(frames[camera] ?? [],t,maxGap:0.33) { $0.t }
    }
    private func select<T>(_ rows:[T],_ t:Double,maxGap:Double,time:(T)->Double)->T? {
        guard !rows.isEmpty else { return nil }
        var lo=0,hi=rows.count
        while lo<hi {
            let mid=(lo+hi)/2
            if time(rows[mid])<t { lo=mid+1 } else { hi=mid }
        }
        let left=rows[max(0,lo-1)],right=rows[min(rows.count-1,lo)]
        let best=abs(time(left)-t)<abs(time(right)-t) ? left : right
        return abs(time(best)-t)<=maxGap ? best : nil
    }
}
