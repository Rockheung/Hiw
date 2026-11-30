import AVFoundation
import SwiftUI

/// 재생 위치. 자주 바뀌므로 VideoModel 과 분리해 탐색 바만 다시 그린다.
@MainActor final class PlaybackClock: ObservableObject {
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var playing = false
}

func timeText(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "--:--" }
    let t = Int(s)
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
}

/// 웹 플레이어 관례의 컨트롤 줄: 재생 버튼, 시각, 탐색 바(호버 미리보기·클릭·끌기), 반복.
struct ControlBar: View {
    @ObservedObject var m: VideoModel
    @ObservedObject var clock: PlaybackClock

    var body: some View {
        HStack(spacing: 10) {
            Button { m.toggle() } label: { Image(systemName: clock.playing ? "pause.fill" : "play.fill").frame(width: 18) }
                .help("재생/일시정지 (space)")
            Text(timeText(clock.position)).monospacedDigit()
            SeekBar(m: m, clock: clock)
            Text(timeText(clock.duration)).monospacedDigit().foregroundStyle(.secondary)
            Button { m.loop.toggle() } label: { Image(systemName: "repeat") }
                .foregroundStyle(m.loop ? Color.accentColor : Color.secondary)
                .help("반복 재생 (L)  ·  ←/→ 키프레임  F/⇧F 프레임  R 회전  Z 채우기  S 좌우")
        }
        .buttonStyle(.plain).font(.caption)
    }
}

struct SeekBar: View {
    @ObservedObject var m: VideoModel
    @ObservedObject var clock: PlaybackClock
    @State private var hoverX: CGFloat?
    @State private var dragging = false
    @State private var preview: NSImage?
    @State private var previewIndex = -1

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width, 1)
            let d = max(clock.duration, 0.001)
            let played = CGFloat(min(max(clock.position / d, 0), 1)) * w
            let active = hoverX != nil || dragging
            let h: CGFloat = active ? 7 : 4
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: h)
                if let x = hoverX { Capsule().fill(.white.opacity(0.25)).frame(width: min(max(x, 0), w), height: h) }
                Capsule().fill(Color.accentColor).frame(width: played, height: h)
                // 키프레임 눈금 (너무 촘촘하면 생략)
                if active, m.keyframes.count > 1, CGFloat(m.keyframes.count) * 4 < w {
                    Canvas { c, size in
                        for k in m.keyframes.dropFirst() {
                            let x = CGFloat(k.seconds / d) * size.width
                            c.fill(Path(CGRect(x: x, y: (size.height - h) / 2, width: 1, height: h)), with: .color(.black.opacity(0.55)))
                        }
                    }.allowsHitTesting(false)
                }
                if active { Circle().fill(Color.accentColor).frame(width: 13, height: 13).offset(x: played - 6.5) }
            }
            .frame(width: w, height: g.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase { hoverX = p.x } else { hoverX = nil }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let first = !dragging
                    dragging = true; hoverX = v.location.x
                    m.drag(to: Double(min(max(v.location.x / w, 0), 1)) * d, first: first)
                }
                .onEnded { _ in dragging = false; hoverX = nil; m.endDrag() })
            .overlay(alignment: .topLeading) {
                if let x = hoverX { tooltip(time: Double(min(max(x / w, 0), 1)) * d, x: x, width: w) }
            }
        }
        .frame(height: 20)
    }

    /// 커서 위치의 미리보기(직전 키프레임)와 시각
    private func tooltip(time t: Double, x: CGFloat, width w: CGFloat) -> some View {
        let i = max(m.keyframeIndex(atOrBefore: t), 0)
        let tw = min(max((90 * m.aspect).rounded(), 60), 200), th = (tw / max(m.aspect, 0.1)).rounded()
        return VStack(spacing: 3) {
            ZStack {
                Rectangle().fill(.black)
                if let preview { Image(nsImage: preview).resizable().scaledToFit() }
            }
            .frame(width: tw, height: min(th, 160))
            .overlay(Rectangle().stroke(.white.opacity(0.8), lineWidth: 1))
            Text(timeText(t)).font(.caption.monospacedDigit()).padding(.horizontal, 5).background(.black.opacity(0.75), in: Capsule())
        }
        .fixedSize()
        .frame(width: tw)
        .offset(x: min(max(x - tw / 2, 0), max(w - tw, 0)), y: -(min(th, 160) + 24))
        .allowsHitTesting(false)
        .task(id: i) {
            guard m.keyframes.indices.contains(i), i != previewIndex else { return }
            let img = await m.thumb(at: m.keyframes[i])
            if !Task.isCancelled { preview = img; previewIndex = i }
        }
    }
}
