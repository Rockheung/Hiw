import AVFoundation
import SwiftUI

/// 재생 위치. 자주 바뀌므로 VideoModel 과 분리해 탐색 바만 다시 그린다.
@MainActor final class PlaybackClock: ObservableObject {
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var playing = false
    @Published var scrubbing = false        // 스와이프 스크럽 중
    @Published var scrubFactor = 1.0        // 지금 적용 중인 총 이득(속도 곡선 × Shift). 작을수록 촘촘한 탐색
    @Published var scrubFloor = 1.0         // 이 영상에서 가장 느린 배율 (프레임레이트에 따라)

    /// 손잡이 지름 (고정)
    static let knobBase: CGFloat = 13
    var knobDiameter: CGFloat { Self.knobBase }
    static let knobAnimation = Animation.easeOut(duration: 0.12)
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
            VolumeControl(m: m)
            Text(timeText(clock.position)).monospacedDigit()
            SeekBar(m: m, clock: clock)
            Text(timeText(clock.duration)).monospacedDigit().foregroundStyle(.secondary)
            Button { m.loop.toggle() } label: { Image(systemName: "repeat") }
                .foregroundStyle(m.loop ? Color.accentColor : Color.secondary)
                .help("반복 재생 (L)  ·  ←/→ 5초  ⇧←/⇧→ 키프레임  ,/. 프레임  ⌘←/⌘→ 파일  ↑/↓ 음량  M 음소거  F 전체 화면")
        }
        .buttonStyle(.plain).font(.caption)
    }
}

/// 볼륨: 스피커 아이콘(누르면 음소거), 마우스를 올리면 슬라이더가 펼쳐진다 (관례: 재생 버튼 옆).
struct VolumeControl: View {
    @ObservedObject var m: VideoModel
    @State private var hover = false
    @State private var editing = false
    @State private var keyed = false      // 키로 막 바꿈

    private var icon: String {
        if m.muted || m.volume <= 0 { return "speaker.slash.fill" }
        return m.volume < 0.34 ? "speaker.wave.1.fill" : m.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }
    var body: some View {
        HStack(spacing: 6) {
            Button { m.muted.toggle() } label: { Image(systemName: icon).frame(width: 20, alignment: .leading) }
                .help(m.muted ? "음소거 해제 (M)" : "음소거 (M)")
            if hover || editing || keyed {
                Slider(value: Binding(get: { Double(m.muted ? 0 : m.volume) },
                                      set: { m.volume = Float($0); if m.muted, $0 > 0 { m.muted = false } }),
                       in: 0...1) { e in editing = e }
                    .controlSize(.mini)
                    .frame(width: 72)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .task(id: m.volumeKeys) {
            guard m.volumeKeys > 0 else { return }
            keyed = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)      // 아래쪽 판이 떠 있는 시간과 같다
            if !Task.isCancelled { keyed = false }
        }
    }
}

struct SeekBar: View {
    @ObservedObject var m: VideoModel
    @ObservedObject var clock: PlaybackClock
    @State private var hoverX: CGFloat?
    @State private var overKnob = false
    @State private var cursorPushed = false
    @State private var dragging = false
    @State private var preview: NSImage?
    @State private var previewIndex = -1

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width, 1)
            let d = max(clock.duration, 0.001)
            let played = CGFloat(min(max(clock.position / d, 0), 1)) * w
            let active = hoverX != nil || dragging || clock.scrubbing
            let h: CGFloat = active ? 7 : 4
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28)).frame(height: h)
                if let x = hoverX { Capsule().fill(.white.opacity(0.25)).frame(width: min(max(x, 0), w), height: h) }
                // 재생한 쪽을 강조색으로 칠하지 않는다: 막대의 색은 프록시 지도만 (위치는 손잡이로)
                // 프록시 지도 (재생 위치 앞뒤 모두): 프록시가 있는 구간. 원본에 가까운 단계일수록 지금 색(강조색), 작은 단계일수록 밝게
                if m.proxyTiers > 0, !m.proxyMap.isEmpty {
                    let map = m.proxyMap, top = max(m.proxyTiers - 1, 1)
                    Canvas { c, size in
                        let bw = size.width / CGFloat(map.count)
                        let y = (size.height - h) / 2
                        var b = 0
                        while b < map.count {
                            let t = map[b]; var e = b + 1
                            while e < map.count && map[e] == t { e += 1 }
                            if t >= 0 {
                                let r = CGRect(x: CGFloat(b) * bw, y: y, width: CGFloat(e - b) * bw, height: h)
                                let light = 0.65 * (1 - Double(t) / Double(top))      // 맨 위 단계 0 … 가장 낮은 단계 0.65
                                c.fill(Path(r), with: .color(.accentColor.opacity(0.55)))
                                if light > 0 { c.fill(Path(r), with: .color(.white.opacity(light))) }
                            }
                            b = e
                        }
                    }
                    .frame(height: g.size.height).clipShape(Capsule().size(width: w, height: h).offset(y: (g.size.height - h) / 2))
                    .allowsHitTesting(false)
                }
                // 키프레임 눈금 (너무 촘촘하면 생략)
                if active, m.keyframes.count > 1, CGFloat(m.keyframes.count) * 4 < w {
                    Canvas { c, size in
                        for k in m.keyframes.dropFirst() {
                            let x = CGFloat(k.seconds / d) * size.width
                            c.fill(Path(CGRect(x: x, y: (size.height - h) / 2, width: 1, height: h)), with: .color(.black.opacity(0.55)))
                        }
                    }.allowsHitTesting(false)
                }
                // 항상 보이는 잡을 수 있는 손잡이. 호버하면 약간 커지고, 스와이프 탐색이 촘촘해질수록 더 커진다.
                let d = clock.knobDiameter + (overKnob && !dragging ? 3 : 0)
                Circle().fill(Color.accentColor)
                    .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .frame(width: d, height: d).offset(x: played - d / 2)
                    .animation(.easeOut(duration: 0.12), value: d)
                    .allowsHitTesting(false)
            }
            .frame(width: w, height: g.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase {
                    hoverX = p.x
                    let near = abs(p.x - played) <= clock.knobDiameter / 2 + 6          // 손잡이 위: 잡는 커서
                    overKnob = near
                    setCursor(near || dragging)
                } else { hoverX = nil; overKnob = false; setCursor(false) }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let first = !dragging
                    dragging = true; hoverX = v.location.x; setCursor(true, closed: true)
                    m.drag(to: Double(min(max(v.location.x / w, 0), 1)) * d, first: first)
                }
                .onEnded { _ in dragging = false; hoverX = nil; setCursor(false); m.endDrag() })
            .overlay(alignment: .topLeading) {
                if let x = hoverX { tooltip(time: Double(min(max(x / w, 0), 1)) * d, x: x, width: w) }
            }
        }
        .frame(height: 20)
    }

    private func setCursor(_ grab: Bool, closed: Bool = false) {
        if grab, !cursorPushed { (closed ? NSCursor.closedHand : NSCursor.openHand).push(); cursorPushed = true }
        else if grab, closed { NSCursor.closedHand.set() }
        else if !grab, cursorPushed { NSCursor.pop(); cursorPushed = false }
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
