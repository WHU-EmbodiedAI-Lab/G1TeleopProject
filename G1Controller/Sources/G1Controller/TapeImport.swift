import Foundation

private struct PairedState: Decodable {
    var t:Double, epoch:Double
    var q:[Double]?
    var offset_ms:[String:Double]?
    var tick:Int?
}
private struct BodySample: Decodable {
    var t:Double, source:String, q:[Double]
    var dq:[Double]?, tick:Int?, rpy:[Double]?
}
private struct MotorRow:Decodable {
    struct Motor:Decodable { var q:Double?; var dq:Double? }
    struct IMU:Decodable { var rpy:[Double]? }
    var robot_monotonic_ns:Double, robot_unix_ns:Double
    var motors:[Motor], imu:IMU?, tick:Int?
}

/// Read only the three USB feeds and motor records. Never follow a path supplied in a recording.
enum TapeImport {
    private static func exists(_ url:URL)->Bool { FileManager.default.fileExists(atPath:url.path) }

    static func ingest(_ from:URL, root:URL, existing:[Tape]) throws -> Tape {
        try TapeStore.checkFolder(from)
        if exists(from.appending(path:"tape.json")) { return try native(from,root,existing) }
        if exists(from.appending(path:"ready.json")) {
            let episode = try RobotEpisode.read(from)
            guard !existing.contains(where: { $0.id == episode.id }) else { throw TapeError.duplicate }
            return try episode.ingest(from, root: root)
        }
        let source = from.lastPathComponent
        var samples = [BodySample]()
        var pictures = [(Double,String,URL)]()
        var fallback = [BodySample]()
        var zero:Double?
        let robot=from.appending(path:"robot")
        if exists(robot.appending(path:"body/index.jsonl")) {
            try TapeStore.checkFolder(robot)
            for (label,channel) in [("body","body"),("left_hand","left"),("right_hand","right")] {
                let path=robot.appending(path:label)
                guard exists(path) else { continue }
                try TapeStore.checkFolder(path)
                try TapeStore.parse(MotorRow.self,path.appending(path:"index.jsonl")) { row in
                    let t=row.robot_monotonic_ns/1e9
                    if zero == nil { zero=row.robot_unix_ns/1e9-t }
                    let motors=row.motors.prefix(channel == "body" ? 29 : 6)
                    let q=motors.compactMap(\.q), dq=motors.compactMap(\.dq)
                    guard q.count==motors.count else { return }
                    samples.append(BodySample(t:t,source:channel,q:q,dq:dq.count==q.count ? dq : nil,tick:row.tick,rpy:row.imu?.rpy))
                }
            }
        } else {
            let feedback=from.appending(path:"feedback.jsonl")
            if exists(feedback) {
                try TapeStore.parse([BodySample].self,feedback) { samples.append(contentsOf:$0) }
            }
            let paths=try FileManager.default.contentsOfDirectory(at:from,includingPropertiesForKeys:nil)
            for pair in paths.filter({ $0.lastPathComponent.hasPrefix("pair-") }).sorted(by: { $0.path<$1.path }) {
                try TapeStore.checkFolder(pair)
                let row=try TapeStore.read(PairedState.self,pair.appending(path:"state.json"))
                if zero == nil { zero=row.epoch-row.t }
                if let q=row.q, q.count==29 { fallback.append(BodySample(t:row.t,source:"body",q:q,tick:row.tick)) }
                for name in TapeStore.cameras {
                    let jpeg=pair.appending(path:name+".jpg")
                    if exists(jpeg) { pictures.append((row.t+(row.offset_ms?[name] ?? 0)/1000,name,jpeg)) }
                }
            }
        }
        samples.sort { $0.t < $1.t }
        pictures.sort { $0.0 < $1.0 }
        var body=samples.filter { $0.source=="body" && $0.q.count==29 }
        if body.isEmpty { body=fallback.sorted { $0.t < $1.t } }
        guard let start=[body.first?.t,pictures.first?.0].compactMap({$0}).min() else { throw TapeError.empty }
        let created=try zero.map { Date(timeIntervalSince1970:$0+start) } ?? from.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate ?? Date()
        guard !existing.contains(where: { $0.source==source && abs($0.created.timeIntervalSince(created))<0.01 }) else { throw TapeError.duplicate }
        let group=source.hasPrefix("static-usb-") ? "静态标定" : source.hasPrefix("touch-") ? "桌面标定" : "历史示教"
        let tape=Tape(id:UUID(),name:String(source.prefix(80)),group:group,notes:"",created:created,duration:0,simulated:false,source:source)
        let left=samples.filter { $0.source=="left" && $0.q.count==6 }
        let right=samples.filter { $0.source=="right" && $0.q.count==6 }
        func nearby(_ hands:[BodySample],_ i:inout Int,at t:Double) -> BodySample? {
            guard !hands.isEmpty else { return nil }
            // Repeated stamps must not pin the cursor to an old pair forever.
            while i+1<hands.count && hands[i+1].t<=t { i += 1 }
            let j = i+1<hands.count && abs(hands[i+1].t-t)<abs(hands[i].t-t) ? i+1 : i
            return abs(hands[j].t-t)<0.1 ? hands[j] : nil
        }
        return try stage(tape,root) { sink in
            var l=0,r=0
            for row in body {
                let a=nearby(left,&l,at:row.t),b=nearby(right,&r,at:row.t)
                let age=[a,b].compactMap { $0.map { abs(row.t-$0.t)*1000 } }.max()
                let point=TapePoint(t:row.t-start,joints:row.q,rpy:row.rpy,handLeft:a?.q,handRight:b?.q,
                                    tick:row.tick,handAgeMs:age,dq:row.dq,handLeftDQ:a?.dq,handRightDQ:b?.dq)
                try sink.push(point)
            }
            for (t,camera,url) in pictures {
                try sink.push(camera,TapeStore.data(url,maxBytes:16*1024*1024),t-start)
            }
        }
    }

    private static func native(_ path:URL,_ root:URL,_ existing:[Tape]) throws -> Tape {
        let old=try TapeStore.read(Tape.self,path.appending(path:"tape.json"))
        guard !existing.contains(where:{ $0.id==old.id }) else { throw TapeError.duplicate }
        guard old.name.count<=80, old.group.count<=48, old.notes.count<=4096, !old.group.isEmpty, !old.name.isEmpty,
              (0..<1e8).contains(old.duration), old.dropped>=0 else { throw TapeError.invalid }
        if let robot = old.robot {
            let original = try RobotEpisode.read(path)
            guard old.id == original.id, robot == original else { throw TapeError.invalid }
            return try original.ingest(path, root: root, edited: old)
        }
        let tape=Tape(id:old.id,name:old.name,group:old.group,notes:old.notes,created:old.created,duration:old.duration,
                      simulated:old.simulated,source:old.source,interrupted:old.interrupted,dropped:old.dropped)
        let pass=try TapeStore.playback(path,recover:old.interrupted)
        return try stage(tape,root) { sink in
            for item in pass.samples { try sink.push(item) }
            for frames in pass.frames.values {
                for frame in frames { try sink.push(frame.camera,TapeStore.data(frame.url(in:path),maxBytes:16*1024*1024),frame.t) }
            }
        }
    }
    static func stage(_ tape:Tape,_ root:URL,_ load:(TapeWriter)throws->Void) throws -> Tape {
        let sink=try TapeWriter(root:root,tape:tape,staging:true)
        do {
            try load(sink)
            let result=try sink.finish(tape.duration,interrupted:tape.interrupted,dropped:tape.dropped)
            try FileManager.default.moveItem(at:sink.folder,to:root.appending(path:tape.id.uuidString))
            return result
        } catch { try? FileManager.default.removeItem(at:sink.folder); throw error }
    }
}
