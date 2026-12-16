import XCTest
@testable import Hiw

final class ScrubSettingsTests: XCTestCase {
    // 시험마다 새 도메인을 써서 사용자 설정·다른 시험과 섞이지 않게 한다.
    private var suite = ""
    private var saved: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "HiwTests.ScrubSettings.\(UUID().uuidString)"
        saved = ScrubSettings.defaults
        ScrubSettings.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        ScrubSettings.defaults = saved
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testSlowFactorClampsToRange() {
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1), 1)
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 0.0001), 0.02)
    }

    // 기본값(0.05 초/pt, 1 프레임)에서 구현과 따로 계산한 기준값
    func testSlowFactorReferenceValues() {
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1.0 / 30), 0.666666667, accuracy: 1e-9)
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1.0 / 60), 0.333333333, accuracy: 1e-9)
    }

    func testGainStartsAtFloorAndRisesMonotonicallyToOne() {
        let floor = 0.3
        XCTAssertEqual(ScrubSettings.gain(speed: 0, floor: floor), floor, accuracy: 1e-12)
        var previous = floor
        for speed in stride(from: 50.0, through: 5000, by: 50) {
            let g = ScrubSettings.gain(speed: speed, floor: floor)
            XCTAssertGreaterThanOrEqual(g, previous)
            XCTAssertLessThanOrEqual(g, 1)
            previous = g
        }
        XCTAssertEqual(ScrubSettings.gain(speed: 1e6, floor: floor), 1, accuracy: 1e-9)
    }

    // 기본 곡선(500 pt/초, 지수 2)의 여러 지점과 다른 하한. 계단식으로 1 로 뛰거나 하한을 무시하는 구현은 여기서 걸린다.
    // (기준점 사이만 계단으로 만든 구현까지 막지는 못한다.)
    func testGainReferenceValues() {
        XCTAssertEqual(ScrubSettings.gain(speed: 100, floor: 0.5), 0.519605280, accuracy: 1e-9)
        XCTAssertEqual(ScrubSettings.gain(speed: 250, floor: 0.3), 0.454839452, accuracy: 1e-9)
        XCTAssertEqual(ScrubSettings.gain(speed: 500, floor: 0.3), 0.742484391, accuracy: 1e-9)
        XCTAssertEqual(ScrubSettings.gain(speed: 750, floor: 0.3), 0.926220543, accuracy: 1e-9)
    }

    func testUserOverridesAreRead() {
        let d = ScrubSettings.defaults
        d.set(2.0, forKey: "scrub.slowFrames")
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1.0 / 60), 0.666666667, accuracy: 1e-9)
        d.set(1.0, forKey: "scrub.slowFrames")
        d.set(0.1, forKey: "scrub.secondsPerPoint")
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1.0 / 30), 0.333333333, accuracy: 1e-9)
        d.set(1000.0, forKey: "scrub.curveSpeed")
        XCTAssertEqual(ScrubSettings.gain(speed: 250, floor: 0.3), 0.342410856, accuracy: 1e-9)
        d.set(500.0, forKey: "scrub.curveSpeed")
        d.set(1.0, forKey: "scrub.curveExponent")
        XCTAssertEqual(ScrubSettings.gain(speed: 250, floor: 0.3), 0.575428538, accuracy: 1e-9)
        d.set(3.0, forKey: "scrub.shiftDivisor")
        XCTAssertEqual(ScrubSettings.shiftDivisor, 3)
    }
}
