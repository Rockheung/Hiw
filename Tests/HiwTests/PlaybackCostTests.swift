import XCTest
import VideoToolbox
import Darwin
@testable import Hiw

/// 재생 방식 비교 측정 (HIW_NATIVE_FILE, 수동): AVPlayer 재생 vs 직접 그려 재생(HIW_OWN_PLAYBACK=1)
/// CPU 시간(프로세스 전체), 빠진 프레임, 재생 누른 뒤 실제 재생까지
@MainActor final class PlaybackCostTests: XCTestCase {
    static func userSys() -> (Double, Double) {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return (Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6, Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6)
    }
    static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    func testPlaybackCost() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        let seconds = Double(ProcessInfo.processInfo.environment["HIW_PLAY_SECONDS"] ?? "") ?? 20
        UserDefaults.standard.set(false, forKey: "play.autoplay")
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        let m = VideoModel(url: URL(fileURLWithPath: path))
        defer { m.close() }
        let t0 = Date()
        while (m.loading || m.keyframes.count < 6) && Date().timeIntervalSince(t0) < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 3_000_000_000)        // 미리 채우기가 가라앉게
        let mode = m.debugAVPlayerPlays ? "avplayer" : "own"
        // 재생 누른 뒤 실제 재생까지: 키프레임 사이 한가운데에서
        let k = min(5, m.keyframes.count - 2)
        let mid = (m.keyframes[k].seconds + m.keyframes[k + 1].seconds) / 2
        m.drag(to: mid, first: true); m.endDrag()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let p0 = m.player.currentTime().seconds
        let s0 = Date()
        m.toggle()
        while !(m.clock.playing && m.player.rate > 0 && m.player.currentTime().seconds > p0 + 0.05), Date().timeIntervalSince(s0) < 15 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let startMs = Date().timeIntervalSince(s0) * 1000
        // 재생 비용
        m.playStats.reset()
        let us0 = Self.userSys()
        let c0 = Self.cpuSeconds(), w0 = Date(), a0 = m.player.currentTime().seconds
        let drop0 = m.player.currentItem?.accessLog()?.events.last?.numberOfDroppedVideoFrames ?? 0
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        let cpu = Self.cpuSeconds() - c0, wall = Date().timeIntervalSince(w0), adv = m.player.currentTime().seconds - a0
        let drop = (m.player.currentItem?.accessLog()?.events.last?.numberOfDroppedVideoFrames ?? 0) - drop0
        let st = m.playStats
        let us1 = Self.userSys(); print(String(format: "PLAYCOST %@ user=%.2fs sys=%.2fs", mode, us1.0 - us0.0, us1.1 - us0.1))
        print(String(format: "PLAYCOST %@ start=%.0fms cpu=%.2fs/%.1fs (%.0f%% of a core) played=%.1fs avDropped=%d own: due=%d late=%d skipped=%d skewMax=%.1fms skewAvg=%.1fms",
                     mode, startMs, cpu, wall, cpu / wall * 100, adv, drop, st.due, st.late, st.skipped, st.maxSkew * 1000, st.due > 0 ? st.sumSkew / Double(st.due) * 1000 : 0))
    }
}
