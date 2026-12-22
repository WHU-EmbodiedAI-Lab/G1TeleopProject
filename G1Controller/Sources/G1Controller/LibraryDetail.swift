import SwiftUI

struct LibraryDetail: View {
    let tape: Tape
    let editing: Bool
    let edit: () -> Void
    let trash: () -> Void
    @EnvironmentObject private var archive: RecordingLibrary
    @State private var playback: LibraryPlayhead?
    @State private var failure: String?
    @State private var reload = 0
    @State private var focus: String?

    var body: some View {
        VStack(spacing: 10) {
            heading
            if let playback {
                if playback.data.samples.isEmpty && playback.data.frames.values.allSatisfy(\.isEmpty) {
                    ContentUnavailableView("没有可回放的数据", systemImage: "film.stack",
                        description: Text("此录制没有有效的画面或传感器采样。可在访达中检查原始文件。"))
                } else {
                    player(playback)
                }
            } else if let failure {
                ContentUnavailableView {
                    Label("无法打开录制", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { reload += 1 }
                }
            } else {
                ProgressView("正在读取时间索引…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 16).padding(.top, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: editing) { _, open in if open { playback?.pause() } }
        .onChange(of: archive.trashing) { _, id in
            if id == tape.id { playback?.suspend() }
        }
        .task(id: reload) {
            failure = nil
            do {
                let loaded = try await archive.playback(tape.id)
                guard !Task.isCancelled else { return }
                let (start, rates) = await Task.detached(priority: .userInitiated) {
                    (loaded.firstImageTime, loaded.sourceRates)
                }.value
                guard !Task.isCancelled else { return }
                let correction = await LibraryCorrection.read(for: tape, cameras: loaded.recordedCameras)
                guard !Task.isCancelled else { return }
                let player = LibraryPlayhead(data: loaded, duration: tape.duration, sourceRates: rates,
                                             correction: correction)
                player.seek(to: start)
                playback = player
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    if let kind = tape.robot?.kind, kind != .manual {
                        tag(kind.label, color: tape.isEmergency ? .red : .accentColor)
                    }
                    Text(tape.name).font(.title3.weight(.semibold)).lineLimit(1).help(tape.name)
                    if tape.simulated { tag("模拟", color: .orange) }
                    if tape.interrupted { tag("录制中断", color: .orange) }
                    else if tape.robot?.complete == false { tag("部分缺失", color: .orange) }
                    if tape.robot?.referenceLabels.isEmpty == false { tag("触觉异常", color: .orange) }
                    if tape.dropped > 0 { tag("丢帧 \(tape.dropped)", color: .orange) }
                }
                HStack(spacing: 6) {
                    Text(tape.created.formatted(date: .abbreviated, time: .standard))
                        .monospacedDigit().layoutPriority(1)
                    Text("·")
                    Label(tape.group, systemImage: "folder")
                    if !tape.source.isEmpty { Text("·"); Text(tape.source) }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("编辑", systemImage: "pencil", action: edit)
                .help("编辑名称、所属分组和备注")
            Button {
                archive.reveal(tape.id)
            } label: {
                Image(systemName: "folder").frame(width: 17)
            }
            .help("在访达中显示录制目录").accessibilityLabel("在访达中显示")
            if archive.trashing == tape.id {
                ProgressView().controlSize(.small)
            } else {
                Button(role: .destructive, action: trash) {
                    Image(systemName: "trash").frame(width: 17)
                }
                .disabled(archive.importing)
                .help("将本机录制移到废纸篓").accessibilityLabel("删除本机录制")
            }
        }
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text).font(.caption.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule()).fixedSize()
    }

    private func player(_ playhead: LibraryPlayhead) -> some View {
        let data = playhead.data
        let cameras = data.recordedCameras
        return GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let count = CGFloat(max(1, cameras.count))
            let small = max(0, (width - 6 * (count - 1)) / count)
            let naturalHeight = small * (480.0 / 848.0) + 22
            let ideal = focus == nil ? naturalHeight : naturalHeight * 2 + 6
            let limit = max(90, min(height * 0.46, 324))
            VStack(spacing: 9) {
                if !cameras.isEmpty {
                    LibraryCameras(playhead: playhead, cameras: cameras, focus: $focus)
                        .frame(height: min(ideal, limit))
                }
                LibraryTransport(player: playhead)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        LibraryReadings(playhead: playhead, tape: tape)
                        notes
                        summary(data)
                    }
                    .padding(.trailing, 4).padding(.bottom, 17)
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("备注", systemImage: "note.text").font(.headline)
                Spacer()
                Button(tape.notes.isEmpty ? "添加备注" : "编辑备注", action: edit)
                    .buttonStyle(.link)
            }
            if !tape.notes.isEmpty {
                Text(tape.notes).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func summary(_ data: TapePlayback) -> some View {
        let channels = data.recordedCameras.map { camera in
            "\(camera.title) \(data.frames[camera.rawValue]?.count ?? 0) 帧"
        }
        return VStack(alignment: .leading, spacing: 5) {
            Divider()
            if let robot = tape.robot {
                if tape.isEmergency {
                    Text("由 \(robot.origin) 触发急停，保留了急停前 \(LibraryTime.string(tape.duration, precise: true)) 的数据。")
                } else if robot.kind == .live {
                    Text("由 \(robot.origin) 手动保存，包含点击前 \(LibraryTime.string(tape.duration, precise: true)) 的缓存数据。")
                }
                if !robot.referenceLabels.isEmpty {
                    Text(robot.referenceLabels.joined(separator: "、") + "触觉异常。原始包已保存，异常值仅供参考。")
                        .foregroundStyle(.orange)
                }
                if !robot.missing.isEmpty {
                    Text("缺失或中断的通道有" + robot.missingLabels.joined(separator: "、") + "。")
                        .foregroundStyle(.orange)
                }
                Text("原始传感器、动作及触觉包保存在 sensors.jsonl。相机回放按本机当前标定校正，原图保留在 colors 文件夹。")
            }
            if !channels.isEmpty { Text(channels.joined(separator: "  ·  ")) }
            Text("传感器采样 \(data.samples.count)  ·  关节 \(tape.jointCount)  ·  手指电机 \(tape.handCount)  ·  触觉 \(tape.touchCount)")
            if let n = tape.touchStatusCount, n > 0 {
                Text("含指尖状态字的采样 \(n) 条，触觉读数与状态分开统计。")
            }
            if let n = tape.touchReferenceCount, n > 0 {
                Text("含持续触发参考值的采样 \(n) 条，参考通道不计入有效触觉。")
            }
            Text("源帧率按各路相邻帧时间差的中位数计算，回放不插帧。")
            Text("画面取最近 330 ms 内的帧，传感器取最近 280 ms 内的采样。超出范围留空。")
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
    }
}

extension TapePlayback {
    /// A take can start with telemetry only. Find the first common group of
    /// frames without discarding any of that lead-in from the playback clock.
    var firstImageTime: Double {
        let streams = TapeStore.cameras.compactMap { frames[$0] }.filter { !$0.isEmpty }
        guard let fallback = streams.compactMap({ $0.first?.t }).min() else { return 0 }
        var indices = Array(repeating: 0, count: streams.count)
        while !Task.isCancelled {
            var earliest = 0, low = Double.infinity, high = 0.0
            for i in streams.indices {
                let t = streams[i][indices[i]].t
                if t < low { earliest = i; low = t }
                high = max(high, t)
            }
            if high - low <= 0.33 { return high }
            if high - low < 0.66 { return (low + high) * 0.5 }
            indices[earliest] += 1
            if indices[earliest] == streams[earliest].count { break }
        }
        return fallback
    }

    var lastTime: Double {
        max(samples.last?.t ?? 0, frames.values.compactMap { $0.last?.t }.max() ?? 0)
    }

    /// Binary search each sorted channel independently. Never allocate one
    /// merged array per frame for long recordings.
    func adjacent(to t: Double, next: Bool) -> Double? {
        var result = adjacentTime(in: samples, key: \.t, cursor: t, next: next)
        for frames in frames.values {
            guard let value = adjacentTime(in: frames, key: \.t, cursor: t, next: next) else { continue }
            result = result.map { next ? min($0, value) : max($0, value) } ?? value
        }
        return result
    }

    private func adjacentTime<Row>(in rows: [Row], key: KeyPath<Row, Double>,
                                   cursor: Double, next: Bool) -> Double? {
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let value = rows[mid][keyPath: key]
            if next ? value <= cursor : value < cursor { lo = mid + 1 }
            else { hi = mid }
        }
        let index = next ? lo : lo - 1
        return rows.indices.contains(index) ? rows[index][keyPath: key] : nil
    }
}

private extension LibraryCamera {
    var title: String {
        switch self {
        case .front: return "前向"
        case .left: return "左腕"
        case .right: return "右腕"
        }
    }
}

private struct LibraryCameras: View {
    let playhead: LibraryPlayhead
    let cameras: [LibraryCamera]
    @Binding var focus: String?

    var body: some View {
        GeometryReader { proxy in
            let size = max(0, (proxy.size.width - 12) / 3)
            HStack(spacing: 6) {
                if let focus, let large = cameras.first(where: { $0.rawValue == focus }) {
                    tile(large).frame(width: size * 2 + 6)
                    VStack(spacing: 6) {
                        ForEach(cameras.filter { $0 != large }) { camera in
                            tile(camera)
                        }
                    }.frame(width: size)
                } else {
                    ForEach(cameras) { camera in
                        tile(camera)
                    }
                }
            }
        }
    }

    @ViewBuilder private func tile(_ camera: LibraryCamera) -> some View {
        let picture = playhead.pictures[camera.rawValue]
        let large = focus == camera.rawValue
        let action = large ? "恢复并排" : "放大" + camera.title + "画面"
        let panel = cameraPanel(camera, picture: picture, large: large)
            .accessibilityValue(picture == nil ? "当前无帧" :
                (picture?.image == nil ? "文件不可读" : "有对应帧"))
        if cameras.count == 1 {
            panel
        } else {
            Button { focus = large ? nil : camera.rawValue } label: { panel }
                .buttonStyle(.plain)
                .help(action).accessibilityLabel(action)
        }
    }

    private func cameraPanel(_ camera: LibraryCamera, picture: LibraryPicture?, large: Bool) -> some View {
        VStack(spacing: 0) {
            LibraryImage(picture: picture, loaded: playhead.presented,
                         invalidProfile: playhead.correction?.hasProfile(for: camera.rawValue) == false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    if let fps = playhead.sourceRates[camera.rawValue] {
                        Text("源 " + LibraryTime.rate(fps))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4))
                            .padding(5)
                            .help("按本路帧间隔中位数计算的录制帧率，不随回放倍速变化")
                    }
                }
            HStack(spacing: 5) {
                Text(camera.title).font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                if let frame = picture?.frame {
                    Text(LibraryTime.string(frame.t, precise: true))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                }
                Spacer(minLength: 0)
                if cameras.count > 1 {
                    Image(systemName: large ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.medium))
                }
            }
            .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 9).frame(height: 22)
            .background(.white.opacity(0.08))
        }
        .background(Color(red: 0.066, green: 0.086, blue: 0.115))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
    }
}

private struct LibraryImage: View {
    let picture: LibraryPicture?
    let loaded: Bool
    let invalidProfile: Bool

    var body: some View {
        if invalidProfile {
            missing("请检查相机标定")
        } else if let image = picture?.image {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        } else if !loaded {
            ProgressView().controlSize(.small).colorScheme(.dark)
        } else {
            missing(picture != nil ? "文件不可读" : "此时无帧")
        }
    }

    private func missing(_ text: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "video.slash").font(.body)
            Text(text).font(.caption)
        }
        .foregroundStyle(.white.opacity(0.68))
    }
}
