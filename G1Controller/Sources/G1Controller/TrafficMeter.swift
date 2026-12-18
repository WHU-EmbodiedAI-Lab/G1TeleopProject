import Foundation
import os

/// All directions are relative to the robot. A channel with no sample is unknown.
enum TrafficChannel: CaseIterable, Sendable {
    case supervision, front, tracking, video, api, left, right
}

struct BytePair: Equatable, Sendable {
    var toG1: Int64 = 0
    var fromG1: Int64 = 0
    var sum: Int64 { toG1 + fromG1 }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(toG1: lhs.toG1 + rhs.toG1, fromG1: lhs.fromG1 + rhs.fromG1)
    }
}

struct TrafficSnapshot {
    struct Entry {
        var total = BytePair()
        var last = -Double.infinity
        var seconds = [Int: BytePair]()
    }
    let since: Date
    let now: Double
    let entries: [TrafficChannel: Entry]

    struct Flow {
        var total: BytePair?
        var rate: BytePair?
        var history: [BytePair]
    }

    // Average the last two complete seconds to smooth out 1 Hz samples.
    func flow(_ channels: [TrafficChannel]) -> Flow {
        let values = channels.compactMap { entries[$0] }
        let total = values.isEmpty ? nil : values.reduce(BytePair()) { $0 + $1.total }
        let end = Int(now)
        let history = (end-60..<end).map { second in
            values.reduce(BytePair()) { $0 + ($1.seconds[second] ?? BytePair()) }
        }
        let recent = history.suffix(2).reduce(BytePair(), +)
        let rate = values.contains { now - $0.last < 3 } ?
            BytePair(toG1: recent.toG1 / 2, fromG1: recent.fromG1 / 2) : nil
        return Flow(total: total, rate: rate, history: history)
    }
}

/// Fixed-size counters only. No HTTP headers, session tokens, addresses, or JPEG data are retained.
final class TrafficMeter: Sendable {
    static let shared = TrafficMeter()
    private struct APIReading {
        let session: String
        let bytes: BytePair
        let requests: Int64

        init?(_ line: String) {
            guard line.utf8.count <= 80 else { return nil }
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0].count == 16,
                  fields[0].allSatisfy({ $0.isHexDigit && !$0.isUppercase && $0.isASCII }),
                  fields.dropFirst().allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let sent = Int64(fields[1]), let received = Int64(fields[2]),
                  sent <= 1 << 54, received <= 1 << 54, let requests = Int64(fields[3]) else { return nil }
            self.session = String(fields[0])
            self.bytes = BytePair(toG1: sent, fromG1: received)
            self.requests = requests
        }
    }
    private struct State {
        var start = Date()
        var entries: [TrafficChannel: TrafficSnapshot.Entry] = [:]
        var baseline: APIReading?
        var generation: UUID?

        mutating func add(_ channel: TrafficChannel, _ value: BytePair, _ now: Double) {
            guard value.toG1 >= 0, value.fromG1 >= 0, value.toG1 < 1 << 40, value.fromG1 < 1 << 40 else { return }
            let second = Int(now)
            let previous = entries[channel]?.last ?? -.infinity
            if previous < Double(second), let seconds = entries[channel]?.seconds, seconds.count >= 60 {
                entries[channel]?.seconds = seconds.filter { $0.key >= second - 60 }
            }
            entries[channel, default: .init()].total = (entries[channel]?.total ?? BytePair()) + value
            entries[channel]?.last = max(now, previous)
            let current = entries[channel]?.seconds[second] ?? BytePair()
            entries[channel]?.seconds[second] = current + value
        }
    }

    private let data = OSAllocatedUnfairLock(initialState: State())
    private let clock: @Sendable () -> Double
    init(clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    func snapshot() -> TrafficSnapshot {
        let now = clock()
        return data.withLock { TrafficSnapshot(since: $0.start, now: now, entries: $0.entries) }
    }
    func clear() {
        let now = Date()
        data.withLock {
            $0.start = now
            $0.entries.removeAll()
        }
    }
    func add(_ channel: TrafficChannel, toG1: Int64 = 0, fromG1: Int64 = 0) {
        let now = clock()
        data.withLock { $0.add(channel, BytePair(toG1: toG1, fromG1: fromG1), now) }
    }
    func vision(trackingToG1: Int64, trackingFromG1: Int64, videoToG1: Int64, videoFromG1: Int64) {
        let now = clock()
        data.withLock {
            $0.add(.tracking, BytePair(toG1: trackingToG1, fromG1: trackingFromG1), now)
            $0.add(.video, BytePair(toG1: videoToG1, fromG1: videoFromG1), now)
        }
    }

    func startAPI() -> UUID {
        let id = UUID()
        data.withLock { $0.generation = id; $0.baseline = nil }
        return id
    }
    // Only the ordered observation/heartbeat loop ingests headers. A late
    // recording sample or previous tunnel cannot roll the counters back.
    func api(header: String?, generation: UUID) {
        guard let header, let reading = APIReading(header) else { return }
        let now = clock()
        data.withLock { state in
            guard generation == state.generation else { return }
            guard let old = state.baseline, reading.session == old.session else {
                state.baseline = reading
                return
            }
            guard reading.bytes.toG1 >= old.bytes.toG1, reading.bytes.fromG1 >= old.bytes.fromG1,
                  reading.requests >= old.requests else { return }
            state.baseline = reading
            guard reading.requests > 0 else { return }
            state.add(.api, BytePair(toG1: reading.bytes.toG1 - old.bytes.toG1,
                                     fromG1: reading.bytes.fromG1 - old.bytes.fromG1), now)
        }
    }
}
