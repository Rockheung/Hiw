import XCTest
@testable import Hiw

final class ScrubSettingsTests: XCTestCase {
    func testSlowFactorClampsToRange() {
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 1), 1)
        XCTAssertEqual(ScrubSettings.slowFactor(frameDur: 0.0001), 0.02)
        let f30 = ScrubSettings.slowFactor(frameDur: 1.0 / 30)
        XCTAssertEqual(f30, (1.0 / 30) / ScrubSettings.secondsPerPoint, accuracy: 1e-9)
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
}
