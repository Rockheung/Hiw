import XCTest
@testable import Hiw

final class ScrubSettingsTests: XCTestCase {
    private let suite = "HiwTests.ScrubSettings"

    // 사용자의 UserDefaults 에 scrub.* 값이 있어도 기본값으로 시험한다.
    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        ScrubSettings.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        ScrubSettings.defaults = .standard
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

    // 기본 곡선(500 pt/초, 지수 2)의 중간 지점. 계단식으로 1 로 뛰는 구현은 여기서 걸린다.
    func testGainReferenceValues() {
        XCTAssertEqual(ScrubSettings.gain(speed: 250, floor: 0.3), 0.454839452, accuracy: 1e-9)
        XCTAssertEqual(ScrubSettings.gain(speed: 500, floor: 0.3), 0.742484391, accuracy: 1e-9)
    }

    func testUserOverrideIsRead() {
        ScrubSettings.defaults.set(2.0, forKey: "scrub.slowFrames")
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1.0 / 60), 0.666666667, accuracy: 1e-9)
    }
}
