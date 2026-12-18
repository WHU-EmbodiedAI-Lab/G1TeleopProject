import Foundation

extension Snapshot {
    func point(at t:Double, elapsedMs: Double = 0) -> TapePoint {
        let extra = max(0, elapsedMs)
        let handAgeMs = self.handAgeMs.map { $0 + extra }
        let leftAge = (touchLeftAgeMs ?? touchAgeMs).map { $0 + extra }
        let rightAge = (touchRightAgeMs ?? touchAgeMs).map { $0 + extra }
        let freshHand = handAgeMs.map { (0..<250).contains($0) } == true
        func hand(_ values:[Double]?)->[Double]? {
            guard freshHand, let values, values.count==6, values.allSatisfy({ (0...1).contains($0) }) else { return nil }
            return values
        }
        // Each side has its own acquisition clock. Keep measured zeroes,
        // drop only the invalid finger, and never use a simulation as hardware.
        typealias Readings = (summary: [Double?], raw: [[Double]?]?, status: [UInt16?]?, reference: [[Double]?]?)
        func touch(_ values: [Double?]?, raw: [[Double]?]?, age: Double?, left: Bool) -> Readings? {
            guard let age, (0..<250).contains(age), let values, values.count == 5,
                  let name = TactileSide.name(touchSource, left: left),
                  let source = TactileSide.Source(rawValue: name) else { return nil }
            var result = [Double?](repeating: nil, count: 5)
            var channels = [[Double]?](repeating: nil, count: 5)
            var reference = [[Double]?](repeating: nil, count: 5)
            let timeout = left ? touchTimeoutLeft : touchTimeoutRight
            let status = source == .capacitive ? (left ? touchStatusLeft : touchStatusRight) : nil
            guard status == nil || status?.count == 5 else { return nil }
            if simulation {
                guard source == .simulation, touchUnit == "%" else { return nil }
                for i in values.indices {
                    if let n = values[i], (0...100).contains(n) { result[i] = n }
                }
            } else {
                guard touchUnit == "raw_count", source == .capacitive || source == .pressure,
                      let raw, raw.count == 5 else { return nil }
                for i in values.indices {
                    // A missing array denotes the legacy protocol. A missing
                    // word within a supplied array denotes an absent finger.
                    if let status, status[i].map({ $0 & 0xff }) != 0 {
                        // A sustained trigger is diagnostic only. Do not silently
                        // upgrade a fault, a combined flag or a legacy sample.
                        if status[i].map({ $0 & 0xff }) == 4,
                           values[i] == nil, raw[i] == nil,
                           let timeout, timeout.count == 5, let row = timeout[i],
                           TactileSide.timeoutCounts(row) != nil {
                            reference[i] = row
                        }
                        continue
                    }
                    guard let n = values[i], let row = raw[i], source.counts(row, summary: n) != nil else { continue }
                    result[i] = n
                    channels[i] = row
                }
            }
            guard result.contains(where: { $0 != nil }) || status?.contains(where: { $0 != nil }) == true
            else { return nil }
            return (result, simulation ? nil : channels, status,
                    reference.contains(where: { $0 != nil }) ? reference : nil)
        }
        let left = touch(touchLeft, raw: touchRawLeft, age: leftAge, left: true)
        let right = touch(touchRight, raw: touchRawRight, age: rightAge, left: false)
        let validAge = [left == nil ? nil : leftAge, right == nil ? nil : rightAge].compactMap { $0 }.max()
        return TapePoint(t:t,joints:ready ? joints : nil,rpy:ready ? rpy : nil,
                         handLeft:hand(handLeft),handRight:hand(handRight),
                         touchLeft:left?.summary,touchRight:right?.summary,touchUnit:validAge != nil ? touchUnit : nil,
                         touchSource:validAge != nil ? touchSource : nil,mode:mode.rawValue,
                         handAgeMs:handAgeMs,touchAgeMs:validAge,visionBattery:headsetLevel,battery:battery,
                         dq:ready ? dq : nil,feedbackAgeMs:feedbackAgeMs,
                         touchLeftNs:left == nil ? nil : touchLeftNs, touchRightNs:right == nil ? nil : touchRightNs,
                         touchLeftAgeMs:left == nil ? nil : touchLeftAgeMs.map { $0 + extra },
                         touchRightAgeMs:right == nil ? nil : touchRightAgeMs.map { $0 + extra },
                         touchRawLeft:left?.raw, touchRawRight:right?.raw,
                         touchTimeoutLeft:left?.reference, touchTimeoutRight:right?.reference,
                         touchStatusLeft:left?.status, touchStatusRight:right?.status,
                         sample:sample,epoch:epoch)
    }
}

extension TapePoint {
    // The bridge's sample counter belongs to the body. A hand can move or
    // go stale between two reads of the same body sample. Keep those edges
    // without turning changes in the age counters alone into new readings.
    func shouldRecord(after previous: TapePoint?) -> Bool {
        guard let previous else { return true }
        return sample != previous.sample || epoch != previous.epoch || mode != previous.mode
            || joints != previous.joints || rpy != previous.rpy || dq != previous.dq
            || handLeft != previous.handLeft || handRight != previous.handRight
            || touchLeft != previous.touchLeft || touchRight != previous.touchRight
            || touchLeftNs != previous.touchLeftNs || touchRightNs != previous.touchRightNs
            || touchRawLeft != previous.touchRawLeft || touchRawRight != previous.touchRawRight
            || touchTimeoutLeft != previous.touchTimeoutLeft || touchTimeoutRight != previous.touchTimeoutRight
            || touchStatusLeft != previous.touchStatusLeft || touchStatusRight != previous.touchStatusRight
            || touchUnit != previous.touchUnit || touchSource != previous.touchSource
    }
}

/// The queue owns the files. The main actor only submits non-blocking, bounded work.
private final class CaptureQueue: @unchecked Sendable {
    let queue=DispatchQueue(label:"com.mesakas.tape",qos:.utility)
    let slots=DispatchSemaphore(value:48)
    private var stream:TapeWriter?
    private var failure:Error?
    private let report:@MainActor () -> Void
    init(root:URL, tape:Tape, report:@escaping @MainActor () -> Void) {
        self.report=report
        queue.async {
            do { self.stream=try TapeWriter(root:root,tape:tape) }
            catch { self.fail(error) }
        }
    }
    private func fail(_ error:Error) {
        failure=error
        Task { @MainActor in report() }
    }
    func submit(_ write:@escaping @Sendable (TapeWriter)throws -> Void) -> Bool {
        guard slots.wait(timeout:.now()) == .success else { return false }
        queue.async {
            defer { self.slots.signal() }
            guard self.failure==nil, let stream=self.stream else { return }
            do { try write(stream) } catch { self.fail(error) }
        }
        return true
    }
    func finish(duration:Double,interrupted:Bool,dropped:Int) async throws -> Tape {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard let stream=self.stream else { throw self.failure ?? TapeError.empty }
                    let result=try stream.finish(duration,interrupted:interrupted || self.failure != nil,dropped:dropped)
                    continuation.resume(returning:result)
                } catch { continuation.resume(throwing:error) }
            }
        }
    }
}

@MainActor final class CaptureSession {
    private let start = ProcessInfo.processInfo.systemUptime
    private let writer:CaptureQueue
    private let cameras:CameraHub
    private var task:Task<Void,Never>?
    private var dropped=0
    private var lastPoint:TapePoint?
    private var missingFeed=false
    let simulated:Bool
    let includeVideo:Bool
    var elapsed:Double { max(0,ProcessInfo.processInfo.systemUptime-start) }
    init(root:URL,app:Console,cameras:CameraHub,includeVideo:Bool = true,interrupt:@escaping @MainActor (String)->Void) {
        simulated=app.simulated
        self.cameras=cameras
        self.includeVideo=includeVideo
        let now=Date()
        let label=now.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().second())
        let tape=Tape(id:UUID(),name:(simulated ? "模拟录制 " : "录制 ")+label,group:simulated ? "模拟录制" : "未分组",
                      notes:"",created:now,duration:0,simulated:simulated,source:simulated ? "离线演示" : (includeVideo ? "G1 · USB" : "G1 · 传感器"))
        writer=CaptureQueue(root:root,tape:tape) { interrupt("写入失败，请检查磁盘空间。") }
        if includeVideo {
            cameras.recording=true
            cameras.onFrame={ [weak self] jpeg, received in
                guard let self, self.cameras.simulated==self.simulated, received>=self.start else { return }
                let t=received-self.start
                if !self.writer.submit({ try $0.push(LibraryCamera.front.rawValue,jpeg,t) }) { self.dropped+=1 }
            }
        }
        let preview=app.preview
        task=Task { [weak self,weak app] in
            var failures=0
            while !Task.isCancelled {
                guard let self, let app, app.online, app.preview==preview, self.simulated==app.simulated,
                      !includeVideo || (cameras.running && cameras.simulated==self.simulated) else { interrupt("连接已改变，录制中断。"); return }
                let before=self.elapsed
                if includeVideo && before>1.5 && !cameras.frontLive { self.missingFeed=true }
                do {
                    let state=try await app.readForRecording()
                    guard !Task.isCancelled else { return }
                    guard state.simulation==self.simulated else { interrupt("服务类型已改变，录制中断。"); return }
                    failures=0
                    let point=state.point(at:self.elapsed, elapsedMs:preview ? 0 : (self.elapsed-before)*1000)
                    if preview || point.shouldRecord(after:self.lastPoint) {
                        if self.writer.submit({ try $0.push(point) }) { self.lastPoint=point }
                        else { self.dropped+=1 }
                    }
                } catch {
                    if Task.isCancelled { return }
                    failures+=1
                    self.dropped+=1
                    if failures>=5 { interrupt("关节状态持续不可用，录制中断。"); return }
                }
                let rest=max(0.004,1.0/30-(self.elapsed-before))
                try? await Task.sleep(for:.seconds(rest))
            }
        }
    }
    func finish(interrupted:Bool) async throws -> Tape {
        task?.cancel()
        task=nil
        if includeVideo {
            cameras.onFrame=nil
            cameras.recording=false
        }
        return try await writer.finish(duration:elapsed,interrupted:interrupted || missingFeed,dropped:dropped)
    }
}
