import Foundation
import ImageIO
import Observation

extension TapePlayback {
    /// Estimate acquisition cadence once, off the UI thread. Duplicate stamps
    /// have no interval; a dropped frame should not bias a long take's rate.
    var sourceRates: [String: Double] {
        frames.compactMapValues { rows in
            guard rows.count > 1 else { return nil }
            var intervals = [Double]()
            intervals.reserveCapacity(rows.count - 1)
            for i in 1..<rows.count {
                let gap = rows[i].t - rows[i - 1].t
                if gap > 0, gap.isFinite { intervals.append(gap) }
            }
            guard !intervals.isEmpty else { return nil }
            intervals.sort()
            let i = intervals.count / 2
            let median = intervals.count.isMultiple(of: 2) ? (intervals[i - 1] + intervals[i]) / 2 : intervals[i]
            let fps = 1 / median
            return fps.isFinite ? fps : nil
        }
    }

    fileprivate func nextFrame(_ camera: String, after time: Double) -> TapeFrame? {
        guard let rows = frames[camera] else { return nil }
        var low = 0, high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].t <= time { low = mid + 1 } else { high = mid }
        }
        return low < rows.count ? rows[low] : nil
    }
}

struct LibraryPicture: Sendable {
    let frame: TapeFrame
    let image: CGImage?

    static func decode(_ url: URL, rectifier: CameraRectification? = nil) -> CGImage? {
        autoreleasepool {
            guard !Task.isCancelled,
                  (try? TapeStore.checkFolder(url.deletingLastPathComponent())) != nil,
                  let bytes = try? TapeStore.data(url, maxBytes: 16 * 1024 * 1024),
                  bytes.starts(with: [0xff, 0xd8]),
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  !Task.isCancelled else { return nil }
            if let rectifier {
                // The map is defined in the coordinates of the original JPEG.
                // Do not rotate, thumbnail or resample until after correction.
                guard let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      metadata[kCGImagePropertyPixelWidth] as? Int == rectifier.width,
                      metadata[kCGImagePropertyPixelHeight] as? Int == rectifier.height,
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
                return try? rectifier.render(image)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_024,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }
}

/// A take has a fixed camera layout. Snapshot its three optical profiles once
/// on open, then build each map off the UI thread and reuse it for all frames.
struct LibraryCorrection: Sendable {
    private var maps: [String: CameraRectification] = [:]

    @MainActor static func read(for tape: Tape, cameras: [LibraryCamera]) async -> Self? {
        guard tape.usesCameraCalibration, !cameras.isEmpty else { return nil }
        let sensors = cameras.compactMap { USBCamera(rawValue: $0.rawValue) }
        let settings = sensors.compactMap { camera -> (String, CameraOptics)? in
            guard let profile = try? CameraDisplaySettings.current(camera) else { return nil }
            return (camera.rawValue, profile.optics)
        }
        let (width, height) = tape.robot == nil ? (848, 480) : (1920, 1080)
        return await withTaskGroup(of: (String, CameraRectification?).self) { group in
            for (name, optics) in settings {
                group.addTask {
                    (name, try? CameraRectification(optics, width: width, height: height))
                }
            }
            var result = Self()
            for await (name, map) in group { result.maps[name] = map }
            return result
        }
    }

    func hasProfile(for camera: String) -> Bool { maps[camera] != nil }

    func decode(_ url: URL, camera: String) -> CGImage? {
        guard let map = maps[camera] else { return nil }
        return LibraryPicture.decode(url, rectifier: map)
    }
}

/// Each entry belongs to a single recording. Cache failed decodes too, so a
/// broken JPEG cannot cause 30 retries per second while the playhead is nearby.
struct LibraryPictureCache {
    private struct Key: Hashable {
        let camera: String
        let index: Int
        init(_ frame: TapeFrame) { camera = frame.camera; index = frame.index }
    }

    private var entries: [Key: LibraryPicture] = [:]
    private var order: [Key] = []
    private(set) var bytes = 0
    var count: Int { entries.count }

    private func cost(_ picture: LibraryPicture) -> Int {
        guard let image = picture.image else { return 0 }
        return image.bytesPerRow * image.height
    }

    mutating func insert(_ picture: LibraryPicture) {
        let key = Key(picture.frame)
        if let old = entries.updateValue(picture, forKey: key) {
            bytes -= cost(old)
            order.removeAll { $0 == key }
        }
        order.append(key)
        bytes += cost(picture)
        while order.count > 30 || bytes > 48 * 1024 * 1024 {
            if let removed = entries.removeValue(forKey: order.removeFirst()) { bytes -= cost(removed) }
        }
    }

    func contains(_ frame: TapeFrame) -> Bool { entries[Key(frame)] != nil }

    mutating func picture(_ frame: TapeFrame) -> LibraryPicture? {
        let key = Key(frame)
        guard let hit = entries[key] else { return nil }
        if order.last != key {
            order.removeAll { $0 == key }
            order.append(key)
        }
        return LibraryPicture(frame: frame, image: hit.image)
    }
}

/// A single clock selects the three real frames and the sensor sample. Only
/// fully resolved groups reach the UI. One batch is in flight at a time;
/// scrubbing replaces the pending destination instead of queuing every pixel.
@MainActor @Observable final class LibraryPlayhead {
    typealias Decoder = @Sendable (URL) async -> CGImage?
    let data: TapePlayback
    let duration: Double
    let sourceRates: [String: Double]
    let correction: LibraryCorrection?
    private(set) var cursor = 0.0
    private(set) var playing = false
    private(set) var speed = 1.0
    private(set) var pictures: [String: LibraryPicture] = [:]
    private(set) var presented = false
    private(set) var seeking: Double?
    var position: Double { seeking ?? cursor }
    var sample: TapePoint? { presented ? data.sample(at: cursor) : nil }

    @ObservationIgnored private var pending: Double?
    @ObservationIgnored private var cache = LibraryPictureCache()
    @ObservationIgnored private var batch: Task<Void, Never>?
    @ObservationIgnored private var start = 0.0
    @ObservationIgnored private var base = 0.0
    @ObservationIgnored private var resumeAfterDrag: Bool?
    private let clock: () -> Double
    private let decode: Decoder

    init(data: TapePlayback, duration: Double, sourceRates: [String: Double], correction: LibraryCorrection? = nil,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         decode: @escaping Decoder = { LibraryPicture.decode($0) }) {
        self.data = data
        self.duration = max(0, duration, data.lastTime)
        self.sourceRates = sourceRates
        self.correction = correction
        self.clock = clock
        self.decode = decode
    }

    private func anchor() {
        start = clock()
        base = cursor
    }

    func play() {
        guard !playing, duration > 0 else { return }
        if position >= duration { seek(to: 0) }
        playing = true
        anchor()
        prefetch()
    }

    func pause() {
        playing = false
        resumeAfterDrag = nil
        // A late playback decode cannot move the cursor after a pause. Keep
        // explicit seeks, including the very first loading position.
        if seeking == nil { pending = nil }
    }

    func suspend() {
        pause()
        batch?.cancel()
        batch = nil
        pending = nil
        seeking = nil
    }

    func changeSpeed(to rate: Double) {
        guard [0.25, 0.5, 1.0, 1.5, 2.0].contains(rate), rate != speed else { return }
        if seeking == nil { pending = nil }
        speed = rate
        anchor()
    }

    func tick() {
        guard playing, pending == nil else { return }
        // Do not accumulate timer delays or slow down the movie after a stall.
        pending = min(duration, base + max(0, clock() - start) * speed)
        resolve()
    }

    func seek(to time: Double) {
        guard time.isFinite else { return }
        let destination = min(duration, max(0, time))
        seeking = destination
        pending = destination
        resolve()
    }

    func drag(to time: Double) {
        if resumeAfterDrag == nil {
            resumeAfterDrag = playing
            playing = false
        }
        seek(to: time)
    }

    func endDrag(at time: Double) {
        guard let resume = resumeAfterDrag else { return }
        resumeAfterDrag = nil
        seek(to: time)
        if resume && position < duration { play() }
    }

    private func resolve() {
        guard let time = pending else { return }
        var needed = [TapeFrame]()
        var ready = [String: LibraryPicture]()
        for camera in TapeStore.cameras {
            guard let frame = data.frameSample(at: time, camera: camera) else { continue }
            if let picture = cache.picture(frame) { ready[camera] = picture }
            else { needed.append(frame) }
        }
        if !needed.isEmpty {
            if batch == nil { load(needed) }
            return
        }
        pending = nil
        if TapeStore.cameras.contains(where: {
            pictures[$0]?.frame.index != ready[$0]?.frame.index || pictures[$0]?.frame.t != ready[$0]?.frame.t
        }) {
            pictures = ready
        }
        cursor = time
        if !presented { presented = true }
        if seeking != nil { seeking = nil; anchor() }
        if cursor >= duration { playing = false }
        prefetch()
    }

    private func prefetch() {
        guard playing, pending == nil, batch == nil else { return }
        let future = TapeStore.cameras.compactMap { camera -> TapeFrame? in
            let time = pictures[camera]?.frame.t ?? cursor
            guard let next = data.nextFrame(camera, after: time),
                  next.t <= cursor + 0.8, !cache.contains(next) else { return nil }
            return next
        }
        if !future.isEmpty { load(future) }
    }

    private func load(_ frames: [TapeFrame]) {
        let folder = data.folder
        let decode = self.decode
        let correction = self.correction
        batch = Task { [weak self] in
            let result = await withTaskGroup(of: LibraryPicture.self) { group in
                for frame in frames {
                    group.addTask(priority: .userInitiated) {
                        let url = frame.url(in: folder)
                        let image: CGImage?
                        if let correction { image = correction.decode(url, camera: frame.camera) }
                        else { image = await decode(url) }
                        return LibraryPicture(frame: frame, image: image)
                    }
                }
                var result = [LibraryPicture]()
                for await picture in group { result.append(picture) }
                return result
            }
            guard let self, !Task.isCancelled else { return }
            self.batch = nil
            for picture in result { self.cache.insert(picture) }
            // The user may have sought again during decoding. Only resolve
            // the current request, and never publish the obsolete batch.
            self.resolve()
        }
    }
}
