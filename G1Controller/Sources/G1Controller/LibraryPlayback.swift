import SwiftUI

/// UI time is always relative to the start of the take, in seconds.
enum LibraryTime {
    static func rate(_ fps: Double) -> String {
        if fps < 0.1 { return "<0.1 fps" }
        return String(format: abs(fps - fps.rounded()) < 0.05 ? "%.0f fps" : "%.1f fps", fps)
    }

    static func string(_ seconds: Double, precise: Bool = false) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000_000 else { return "—" }
        let ms = Int((seconds * 1_000).rounded())
        let h = ms / 3_600_000
        let whole = String(format: "%02d:%02d", ms / 60_000 % 60, ms / 1_000 % 60)
        let prefix = h > 0 ? String(format: "%d:", h) : ""
        return prefix + whole + (precise ? String(format: ".%03d", ms % 1_000) : "")
    }
}

/// This transport owns only the local playback clock. Scrubbing or playing does
/// not send any event to the live controller.
struct LibraryTransport: View {
    let player: LibraryPlayhead
    private var duration: Double { player.duration }
    private var cursor: Double { player.position }
    private var playing: Bool { player.playing }
    private var previous: Double? { player.data.adjacent(to: cursor, next: false) }
    private var next: Double? { player.data.adjacent(to: cursor, next: true) }
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(spacing: 5) {
            track.frame(height: 21)
            HStack(spacing: 9) {
                stepButton("backward.frame.fill", title: "上一个采样点", time: previous)
                Button {
                    if playing { player.pause() } else { player.play() }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 29, height: 29)
                        .foregroundStyle(.white)
                        .background(Color.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .help(playing ? "暂停回放" : "播放录制")
                .accessibilityLabel(playing ? "暂停" : "播放")
                .disabled(duration <= 0)
                stepButton("forward.frame.fill", title: "下一个采样点", time: next)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Text(LibraryTime.string(player.presented ? player.cursor : cursor, precise: true))
                        .foregroundStyle(Color.accentColor)
                    Text("/").foregroundStyle(.tertiary)
                    Text(LibraryTime.string(duration, precise: true)).foregroundStyle(.secondary)
                }
                .font(.system(.callout, design: .monospaced, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Picker("播放速度", selection: Binding(get: { player.speed }, set: { player.changeSpeed(to: $0) })) {
                    ForEach([0.25, 0.5, 1.0, 1.5, 2.0], id: \.self) { value in
                        Text(String(format: "%g×", value)).tag(value)
                    }
                }
                .controlSize(.small).labelsHidden().frame(width: 70)
                .help("回放倍速，保持原始帧间隔比例")
            }
        }
        .task(id: playing) {
            guard playing else { return }
            let clock = ContinuousClock()
            let interval = Duration.nanoseconds(1_000_000_000 / 30)
            var deadline = clock.now
            while !Task.isCancelled, playing {
                player.tick()
                deadline += interval
                if deadline <= clock.now { deadline = clock.now + interval }
                do { try await clock.sleep(until: deadline, tolerance: .milliseconds(1)) }
                catch { break }
            }
        }
        .onChange(of: scene) { _, value in
            if value != .active { player.pause() }
        }
        .onDisappear { player.suspend() }
    }

    private var track: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 12)
            let position = duration > 0 ? min(1, max(0, cursor / duration)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 5)
                Capsule().fill(Color.accentColor).frame(width: width * position, height: 5)
                Canvas { context, size in
                    let ticks = max(1, Int(size.width / 13))
                    var path = Path()
                    for n in 0...ticks {
                        let x = size.width * CGFloat(n) / CGFloat(ticks)
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: n % 5 == 0 ? 5 : 2))
                    }
                    context.stroke(path, with: .color(.secondary.opacity(0.45)), lineWidth: 0.8)
                }
                Circle().fill(Color.accentColor)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    .frame(width: 12, height: 12).offset(x: width * position - 6)
            }
            .frame(width: width, height: proxy.size.height).padding(.horizontal, 6)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    player.drag(to: duration * min(1, max(0, (value.location.x - 6) / width)))
                }
                .onEnded { value in
                    player.endDrag(at: duration * min(1, max(0, (value.location.x - 6) / width)))
                })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("回放时间轴")
        .accessibilityValue(LibraryTime.string(cursor, precise: true))
        .accessibilityAdjustableAction { direction in
            let target = direction == .increment ? next : previous
            if let target { player.pause(); player.seek(to: target) }
        }
        .help("点按跳转或拖动时间轴，同步查看画面和传感器数据")
    }

    private func stepButton(_ icon: String, title: String, time: Double?) -> some View {
        Button {
            if let time { player.pause(); player.seek(to: time) }
        } label: {
            Image(systemName: icon).frame(width: 22, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title).disabled(time == nil)
    }
}
