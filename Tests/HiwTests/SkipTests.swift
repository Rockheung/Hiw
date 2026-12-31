import XCTest
@testable import Hiw

/// 실제 파일 (HIW_NATIVE_FILE, 30초 이상): 건너뛰기·처음·끝·음량
@MainActor final class SkipTests: XCTestCase {
    func testSkip() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_NATIVE_FILE"] else { throw XCTSkip("HIW_NATIVE_FILE 없음") }
        let auto = UserDefaults.standard.object(forKey: "play.autoplay")
        UserDefaults.standard.set(true, forKey: "play.autoplay"); defer { UserDefaults.standard.set(auto, forKey: "play.autoplay") }
        let m = VideoModel(url: URL(fileURLWithPath: path))
        let (vol, muted, loop) = (m.volume, m.muted, m.loop)
        defer { m.close(); m.volume = vol; m.muted = muted; m.loop = loop }
        m.muted = true; m.loop = false
        func wait(_ what: String, _ sec: Double = 8, _ ok: () -> Bool) async throws {
            let t0 = Date()
            while !ok() { if Date().timeIntervalSince(t0) > sec { XCTFail("\(what) pos=\(m.clock.position) playing=\(m.clock.playing)"); return }; try await Task.sleep(nanoseconds: 10_000_000) }
        }
        try await wait("재생 시작", 20) { m.clock.playing && m.clock.position > 0.3 }
        // 재생 중 연달아 세 번: 5초씩 쌓이고, 이어서 재생한다
        let p = m.clock.position
        for _ in 0..<3 { m.skip(5); try await Task.sleep(nanoseconds: 30_000_000) }
        XCTAssertEqual(m.clock.position, p + 15, accuracy: 0.3)
        try await wait("이어서 재생") { m.clock.playing && m.clock.position > p + 15.3 }
        XCTAssertLessThan(m.clock.position, p + 17)
        // 멈춘 채로 건너뛰면 멈춘 채로
        m.toggle(); let q = m.clock.position
        m.skip(-5); try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(m.clock.playing); XCTAssertEqual(m.clock.position, q - 5, accuracy: 0.1)
        m.goToStart(); XCTAssertEqual(m.clock.position, 0, accuracy: 0.05)
        m.skip(-5); XCTAssertEqual(m.clock.position, 0, accuracy: 0.05)
        // 재생 중 끝으로: 마지막 프레임에서 멈춘다
        try await Task.sleep(nanoseconds: 400_000_000)
        m.toggle(); try await wait("다시 재생") { m.clock.playing && m.clock.position > 0.2 }
        m.goToEnd(); try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(m.clock.playing); XCTAssertGreaterThan(m.clock.position, m.clock.duration - 0.2)
        m.skip(5); XCTAssertGreaterThan(m.clock.position, m.clock.duration - 0.2)
        // 음량
        m.volume = 0.93; m.changeVolume(0.05); m.changeVolume(0.05); XCTAssertEqual(m.volume, 1); XCTAssertFalse(m.muted)
        for _ in 0..<25 { m.changeVolume(-0.05) }
        XCTAssertEqual(m.volume, 0)
        m.muted = true; m.changeVolume(-0.05); XCTAssertTrue(m.muted)
    }
}
