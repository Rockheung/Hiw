import VideoToolbox
import AVFoundation
import XCTest
@testable import Hiw

/// 네이티브 탐색 (샘플 표 + VideoToolbox, FFmpeg 없음)
/// HIW_NATIVE_FILE=영상: 표·프레임 내용 확인. HIW_BENCH_FILE + HIW_BENCH_NATIVE=0|1: 스텝 측정 (수동)
final class NativeScrubTests: XCTestCase {
    private func open(_ path: String, native: Bool) async throws -> SoftFrameSource {
        let url = URL(fileURLWithPath: path)
        if !native { return try await SoftFrameSource.make(url: url) }
        let retime = TimestampRepair.step(for: url) != nil
        return try await SoftFrameSource.makeNative(url: url, retime: retime)
    }

    private func wait(_ s: SoftFrameSource, _ i: Int, dir: Int, timeout: Double = 5) async -> Double {
        let t0 = Perf.now()
        s.request(i, dir: dir)
        while Perf.now() - t0 < timeout {
            if s.frame(i, wait: false) != nil { return Perf.now() - t0 }
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return 99
    }

    private static func luma(_ pb: CVPixelBuffer) -> [Double] {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        var out: [Double] = []
        for y in stride(from: h / 16, to: h, by: h / 8) { for x in stride(from: w / 16, to: w, by: w / 8) { out.append(Double(p[y * rb + x])) } }
        return out
    }

    /// 네이티브 프레임이 FFmpeg (소프트웨어, 보정 포함) 의 같은 번호 프레임과 같은 그림인가. 시각·키프레임 색인도 같은가
    func testNativeMatchesFFmpeg() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        let n = try await open(path, native: true)
        let f = try await open(path, native: false)
        f.allowHardware = false
        while !f.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        print(String(format: "native frames %d keys %d start %.4f / ffmpeg frames %d keys %d start %.4f",
                     n.frameCount, n.keyframes.count, n.time(of: 0), f.frameCount, f.keyframes.count, f.time(of: 0)))
        // 프레임 수는 편집 목록 때문에 다를 수 있다 (네이티브는 AVPlayer 와 같은 영화 시각)
        let kf = n.keyframes
        let g = min(3, kf.count - 1)
        var worst = 0.0, worstAt = 0
        let lo = n.frameIndex(round: kf[g])
        for i in stride(from: lo, to: min(lo + 60, n.frameCount), by: 7) {
            _ = await wait(n, i, dir: 0); _ = await wait(f, f.frameIndex(round: n.time(of: i)), dir: 0)
            guard let a = n.frame(i, wait: false), let b = f.frame(f.frameIndex(round: n.time(of: i)), wait: false) else { XCTFail("프레임 없음 \(i)"); continue }
            let la = Self.luma(a), lb = Self.luma(b)
            var sum = 0.0
            for (x, y) in zip(la, lb) { sum += abs(x - y) }
            let d: Double = sum / Double(la.count)
            if d > worst { worst = d; worstAt = i }
        }
        print(String(format: "native vs ffmpeg luma diff worst %.2f at %d", worst, worstAt))
        XCTAssertLessThan(worst, 6)
    }

    /// 스텝 측정: 한 장 뒤로 ×30, 한 장 앞으로 ×30, 키프레임 넘어 뒤로 한 장, 빠른 훑기 표시 비율, 화면 스레드 lookup
    func testScrubSteps() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let native = env["HIW_BENCH_NATIVE"] != "0"
        if env["HIW_BENCH_PROXY"] == "0" { setenv("HIW_PROXY", "0", 1) }
        let t0 = Perf.now()
        let s = try await open(path, native: native)
        let opened = Perf.now() - t0
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        Perf.enabled = true; _ = Perf.stats(reset: true)
        let stop = LockedCounter(), target = LockedCounter()
        let ui = Thread { while stop.n == 0 { let t = Perf.now(); _ = s.lookup(target.n); Perf.record("bench.uiLookup", Perf.now() - t); Thread.sleep(forTimeInterval: 1.0 / 120) } }
        ui.qualityOfService = .userInteractive; ui.start()
        defer { stop.add() }
        let kf = s.keyframes.map { s.frameIndex(round: $0) }
        let g = kf.count / 2
        let k = kf[g], gop = (g + 1 < kf.count ? kf[g + 1] : s.frameCount) - k
        func med(_ v: [Double]) -> String { let x = v.sorted(); return String(format: "med %.0f / max %.0f ms", x[x.count / 2] * 1000, x.last! * 1000) }
        var cold: [String] = []
        for off in [5, gop / 2, gop - 5] where off > 0 && off < gop {
            target.set(k + off); let w = await wait(s, k + off, dir: 0)
            cold.append(String(format: "KF+%d %.0fms", off, w * 1000))
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        // 한 장 뒤로 30번 (구간 가운데서)
        let mid = k + min(gop - 1, 130)
        target.set(mid); _ = await wait(s, mid, dir: 0)
        var back: [Double] = []
        for i in 1...min(30, mid - k) { target.set(mid - i); back.append(await wait(s, mid - i, dir: -1)); try await Task.sleep(nanoseconds: 16_000_000) }
        var fwd: [Double] = []
        for i in 1...30 { target.set(mid + i); fwd.append(await wait(s, mid + i, dir: 1)); try await Task.sleep(nanoseconds: 16_000_000) }
        // 처음 가는 구간에서 키프레임을 거꾸로 넘는다
        let g2 = min(g + 5, kf.count - 2), k2 = kf[g2]
        target.set(k2 + 3); _ = await wait(s, k2 + 3, dir: 0)
        var cross: [Double] = []
        for i in 1...6 { target.set(k2 + 3 - i); cross.append(await wait(s, k2 + 3 - i, dir: -1)) }
        // 빠른 훑기: 8ms 마다 6장씩 20번, 끝나고 1.5초 안에 마지막 목표
        let g3 = min(g + 10, kf.count - 2), st = kf[g3] + 40
        var hit = 0
        for j in 0..<20 {
            let i = st + j * 6; target.set(i); s.request(i, dir: 1)
            try await Task.sleep(nanoseconds: 8_000_000)
            if s.frame(i, wait: false) != nil { hit += 1 }
        }
        let last = await wait(s, st + 19 * 6, dir: 1, timeout: 1.5)
        print(String(format: "SCRUB %@ open %.2fs frames %d gop %d | %@ | back-1 %@ | fwd+1 %@ | cross %@ (first %.0fms) | swipe hit %d/20 last %.0fms",
                     native ? "native" : "ffmpeg", opened, s.frameCount, gop, cold.joined(separator: " "), med(back), med(fwd), med(cross), cross[0] * 1000, hit, last * 1000))
        print(Perf.summary())
    }
}

/// VideoModel 에 붙인 네이티브 탐색: 스텝 지연과 재생 넘기기 (HIW_NATIVE_FILE, 수동)
@MainActor final class NativeModelTests: XCTestCase {
    func testStepAndHandoff() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        UserDefaults.standard.set(false, forKey: "play.autoplay")
        if ProcessInfo.processInfo.environment["HIW_REGISTER_VP9"] != nil { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9) }
        let m = VideoModel(url: URL(fileURLWithPath: path))
        defer { m.close() }
        let t0 = Date()
        while (m.loading || m.keyframes.count < 6 || m.scanning) && Date().timeIntervalSince(t0) < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        if m.keyframes.count < 6 { throw XCTSkip("키프레임 \(m.keyframes.count)개: 시험은 6개 이상인 파일로") }
        func settle(_ want: Int) async -> Double {
            let s = Date()
            while m.displayedIdx != want, Date().timeIntervalSince(s) < 5 { try? await Task.sleep(nanoseconds: 1_000_000) }
            return Date().timeIntervalSince(s) * 1000
        }
        m.seek(toKeyframe: 5)
        try await Task.sleep(nanoseconds: 800_000_000)
        let base = m.displayedIdx
        XCTAssertGreaterThan(base, 0)
        m.step(60); _ = await settle(base + 60)
        var back: [Double] = []
        for i in 1...20 { m.step(-1); back.append(await settle(base + 60 - i)) }
        let sorted = back.sorted()
        print(String(format: "MODEL back-1 med %.0f max %.0f ms (frame %d)", sorted[sorted.count / 2], sorted.last!, m.displayedIdx))
        // 재생 넘기기: 보던 프레임 시각에서 AVPlayer 가 이어 재생한다
        let shownT = m.debugTime(of: m.displayedIdx)
        m.toggle()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        // 소프트 경로(AVFoundation 이 못 여는 코덱 등)는 넘기지 않고 직접 재생한다: 그때는 재생 시계로 본다
        let avf = m.debugAVPlayerPlays
        let pt = avf ? m.player.currentTime().seconds : m.clock.position
        print(String(format: "MODEL handoff (%@) shown≈%.2fs at %.2fs rate %.1f ownMode %d", avf ? "avplayer" : "soft", shownT, pt, m.player.rate, m.ownMode ? 1 : 0))
        if avf { XCTAssertGreaterThan(m.player.rate, 0) } else { XCTAssertTrue(m.clock.playing) }
        XCTAssertEqual(pt, shownT + 1, accuracy: 0.6)
        m.toggle()
        try await Task.sleep(nanoseconds: 300_000_000)
        let paused = avf ? m.player.currentTime().seconds : m.clock.position
        _ = await settle(max(m.displayedIdx, 0))
        try await Task.sleep(nanoseconds: 500_000_000)
        print(String(format: "MODEL pause at %.2fs → native frame %d (%.2fs)", paused, m.displayedIdx, m.debugTime(of: m.displayedIdx)))
    }
}

/// 미리 채우기 추적 (HIW_NATIVE_FILE + HIW_TRACE_PROXY, 수동): 재생 위치를 따라가는가, 같은 구간을 두 번 디코딩하지 않는가
final class NativeFillTraceTests: XCTestCase {
    func testFillFollowsPlayback() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        let url = URL(fileURLWithPath: path)
        let at = Double(env["HIW_FILL_AT"] ?? "") ?? 8.27
        let s = try await SoftFrameSource.makeNative(url: url, retime: TimestampRepair.step(for: url) != nil, at: at)
        let kf = s.keyframes.map { s.frameIndex(round: $0) }
        print("FILL first keys", kf.prefix(4), "frame0 t", s.time(of: 0))
        XCTAssertEqual(kf.first, 0)
        // 1× 재생처럼 위치를 알린다 (10초)
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 10 {
            s.follow(s.index(at: at + Date().timeIntervalSince(t0)))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// 스와이프 추적: 앞으로 600장 · 뒤로 600장 (8ms 마다 3장) 를 세 번, 사이사이 0.3초 쉼
    func testSwipeTrace() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        let url = URL(fileURLWithPath: path)
        let native = env["HIW_BENCH_NATIVE"] != "0"
        let s = native ? try await SoftFrameSource.makeNative(url: url, retime: TimestampRepair.step(for: url) != nil, at: 300)
                       : try await SoftFrameSource.make(url: url)
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        var i = s.index(at: 300), hit = 0, n = 0
        for _ in 0..<3 {
            for d in [1, -1] {
                for _ in 0..<200 {
                    i += 3 * d; s.request(i, dir: d); n += 1
                    try await Task.sleep(nanoseconds: 8_000_000)
                    if s.frame(i, wait: false) != nil { hit += 1 }
                }
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        print("SWIPETRACE hit \(hit)/\(n)")
    }
}

/// 연달아 스와이프해도 재생 중이었음을 잊지 않는가 (HIW_NATIVE_FILE, 수동)
@MainActor final class GestureResumeTests: XCTestCase {
    func testRapidSwipesKeepPlaying() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        UserDefaults.standard.set(false, forKey: "play.autoplay")
        let m = VideoModel(url: URL(fileURLWithPath: path))
        defer { m.close() }
        let t0 = Date()
        while (m.loading || m.keyframes.count < 6) && Date().timeIntervalSince(t0) < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        m.toggle()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(m.clock.playing, "재생 시작")
        // 묶음마다: 몇 번 문지르고, 제스처가 끝나 다시 재생을 거는 순간 직후에 다음 묶음 (gestureQuiet 를 살짝 넘겨서)
        var resumedAfter: [Bool] = []
        for k in 0..<8 {
            for _ in 0..<6 { m.scrub(dx: 20, shift: false); try await Task.sleep(nanoseconds: 16_000_000) }
            let wait = VideoModel.gestureQuiet + 0.005 * Double(k + 1)
            try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
        }
        try await Task.sleep(nanoseconds: UInt64((VideoModel.gestureQuiet + 1) * 1e9))
        resumedAfter.append(m.clock.playing)
        print("GESTURE playing after bursts: \(m.clock.playing) rate \(m.player.rate)")
        XCTAssertTrue(m.clock.playing, "스와이프 묶음이 끝난 뒤 다시 재생")
    }
}

/// 재생 의도와 늦게 오는 콜백 (#34, HIW_NATIVE_FILE)
@MainActor final class PlayIntentTests: XCTestCase {
    private func open() async throws -> VideoModel {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        UserDefaults.standard.set(false, forKey: "play.autoplay")
        if ProcessInfo.processInfo.environment["HIW_REGISTER_VP9"] != nil { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9) }
        let m = VideoModel(url: URL(fileURLWithPath: path))
        let t0 = Date()
        while (m.loading || m.keyframes.count < 6) && Date().timeIntervalSince(t0) < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return m
    }
    private func state(_ m: VideoModel) -> String { "\(m.debugAVPlayerPlays ? "avplayer" : "soft") clock=\(m.clock.playing) rate=\(m.player.rate) own=\(m.ownMode)" }

    /// 넘기는 중(AVPlayer 가 옮기는 중)에 멈춤을 누르면, 옮기기가 끝나도 재생하지 않는다
    func testPauseDuringHandoffStaysPaused() async throws {
        let m = try await open(); defer { m.close() }
        m.step(30); try await Task.sleep(nanoseconds: 500_000_000)       // 네이티브로 그리는 중
        m.toggle(); m.toggle()                                          // 재생 → 바로 멈춤
        try await Task.sleep(nanoseconds: 1_500_000_000)
        print("INTENT pause-during-handoff: \(state(m))")
        XCTAssertFalse(m.clock.playing); XCTAssertFalse(m.debugSoundPlaying, "소리도 멈춤")
    }

    /// 재생 중 탐색 바를 끌었다 놓으면 이어서 재생한다
    func testDragWhilePlayingResumes() async throws {
        let m = try await open(); defer { m.close() }
        m.toggle(); try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(m.clock.playing)
        m.drag(to: 5, first: true); try await Task.sleep(nanoseconds: 50_000_000)
        m.drag(to: 6, first: false); try await Task.sleep(nanoseconds: 50_000_000)
        m.endDrag()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        print("INTENT drag-while-playing: \(state(m))")
        XCTAssertTrue(m.clock.playing, "끌기를 놓은 뒤 재생"); XCTAssertTrue(m.debugSoundPlaying)
    }

    /// 재생을 누른 직후(넘기는 중) 끌기 시작해도 재생하려던 뜻을 기억한다
    func testDragDuringHandoffResumes() async throws {
        let m = try await open(); defer { m.close() }
        m.step(30); try await Task.sleep(nanoseconds: 500_000_000)
        m.toggle()
        m.drag(to: 5, first: true); m.endDrag()
        // AVPlayer 의 정확 탐색이 끝나야 재생된다 (VP9 4K 는 키프레임에서 먼 곳이면 수 초): 재생될 때까지 기다리며 잰다
        let s0 = Date()
        while !(m.clock.playing && m.debugSoundPlaying), Date().timeIntervalSince(s0) < 15 { try await Task.sleep(nanoseconds: 20_000_000) }
        print(String(format: "INTENT drag-during-handoff: %@ after %.0fms", state(m), Date().timeIntervalSince(s0) * 1000))
        XCTAssertTrue(m.clock.playing); XCTAssertTrue(m.debugSoundPlaying, "표시만이 아니라 실제로 재생")
    }

    /// 멈춘 상태에서 끌었다 놓으면 멈춘 채
    func testDragWhilePausedStaysPaused() async throws {
        let m = try await open(); defer { m.close() }
        m.drag(to: 5, first: true); m.endDrag()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(m.clock.playing)
    }
}
