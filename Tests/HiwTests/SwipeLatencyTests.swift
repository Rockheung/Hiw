import XCTest
@testable import Hiw

@MainActor
final class SwipeLatencyTests: XCTestCase {
    /// 목표가 뜬 시각 - 요청 시각, 못 뜬 목표, 기다린 시간·프레임 차를 재는가
    func testMeasures() {
        let l = SwipeLatency()
        let t0 = Perf.now()
        l.onScreen(10, at: t0, refresh: 1.0 / 120)       // 처음 화면
        l.requested(20)
        l.onScreen(15, at: Perf.now() + 0.010, refresh: 1.0 / 120)   // 대신 띄운 프레임
        l.onScreen(20, at: Perf.now() + 0.030, refresh: 1.0 / 120)   // 목표
        l.requested(30)
        usleep(20_000)                                   // 화면 갱신(8.3ms)보다 오래 머문 목표
        l.requested(40)                                  // 30 은 못 뜸
        l.requested(41)                                  // 갱신보다 짧게 머문 40 은 못 뜬 것으로 세지 않는다
        l.requested(40)
        l.onScreen(40, at: Perf.now() + 0.050, refresh: 1.0 / 120)
        l.gestureEnded()
        let s = l.last
        XCTAssertEqual(s.shown.count, 2)
        XCTAssertEqual(s.missed.count, 1)
        XCTAssertGreaterThan(s.shown[0], 0.029)
        XCTAssertEqual(s.maxGap, 20)                     // 40 을 기다리는 동안 화면은 20
        XCTAssertGreaterThan(s.behind, 0.03)
        XCTAssertEqual(s.refresh, 1.0 / 120, accuracy: 1e-9)
    }
}
