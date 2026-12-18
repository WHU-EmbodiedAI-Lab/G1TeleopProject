// Offline. Compile with Shared/MsgPack.swift and Shared/VuerProtocol.swift.
import Foundation

@main
struct CompactHandsCheck {
    static func main() throws {
        let ts: Int64 = 1_785_000_000_000
        let matrix = [Float](repeating: 0, count: 16)
        let camera = try MPReader.decode(VuerProtocol.cameraMove(timestampMS: ts, matrix: matrix))
        precondition(camera["return_runtime"] == nil && camera["return_epoch"] == nil)
        let scoped = try MPReader.decode(VuerProtocol.cameraMove(timestampMS: 8436, matrix: matrix,
                                                              returnSession: (74, 9_007_199_254_740_991)))
        precondition(scoped["ts"]?.intValue == 8436 && scoped["return_runtime"]?.intValue == 74)
        precondition(scoped["return_epoch"]?.intValue == 9_007_199_254_740_991)
        precondition(scoped["value"]?["camera"]?["matrix"]?.arrayValue?.count == 16)
        let left = (0 ..< 400).map { Float($0 + 1) / 317 }
        let right = left.map { -$0 }
        var l = HandState(), r = HandState()
        l.pinch = true
        l.pinchValue = 0.625
        r.squeeze = true
        r.tapValue = 0.25
        let legacy = VuerProtocol.handMove(timestampMS: ts, left: left, right: right,
                                           leftState: l, rightState: r)
        let compact = VuerProtocol.handMove(timestampMS: ts, left: left, right: right,
                                            leftState: l, rightState: r, compactHands: true)
        let full = VuerProtocol.handMove(timestampMS: ts, left: left, right: right,
                                         leftState: l, rightState: r, sendRotations: true)
        precondition(full == VuerProtocol.handMove(timestampMS: ts, left: left, right: right,
                                                    leftState: l, rightState: r,
                                                    sendRotations: true, compactHands: true))
        let old = try MPReader.decode(legacy)
        let new = try MPReader.decode(compact)
        precondition(new["ts"]?.intValue == ts && new["etype"]?.stringValue == "HAND_MOVE")
        precondition(new["key"]?.stringValue == "hands")
        for (side, hand) in [("left", left), ("right", right)] {
            let state = side + "State"
            precondition(MPWriter.encode(old["value"]![state]!) == MPWriter.encode(new["value"]![state]!))
            precondition(old["value"]?[side]?.arrayValue?.count == 400)
            precondition(new["value"]?[side]?.arrayValue?.count == 88)
            // Compare wire bytes so a change of precision or order is caught as well.
            let keep = hand.indices.filter { $0 < 16 || (12 ... 14).contains($0 % 16) }
            let expected = keep.map { MPValue.float32(hand[$0]) }
            let padded = hand.indices.map { keep.contains($0) ? MPValue.float32(hand[$0]) : .int(0) }
            let key = MPWriter.encode(.string(side))
            precondition(compact.range(of: key + MPWriter.encode(.array(expected))) != nil)
            precondition(legacy.range(of: key + MPWriter.encode(.array(padded))) != nil)
            precondition(full.range(of: key + MPWriter.encode(.array(hand.map(MPValue.float32)))) != nil)
        }
        precondition(legacy.count - compact.count == 624)
        print("HAND_MOVE bytes: legacy \(legacy.count), compact \(compact.count), rotations \(full.count)")
    }
}
