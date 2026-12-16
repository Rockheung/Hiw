import Foundation

/// 스와이프 스크럽 강도. 나중에 설정 화면에서 조절할 값 — 지금은 UserDefaults 키만 읽고 기본값을 쓴다.
/// 기준: QuickTime Player 에서 스와이프 한 번(관성 포함 약 4500pt)이 약 3분(180초)을 움직인다는 관찰에서 0.04 로 잡았다가 0.05 초/pt 로 조정. 영상 길이와 무관.
enum ScrubSettings {
    static let defaultSecondsPerPoint = 0.05
    static let defaultShiftDivisor = 6.0
    /// 스크롤 1pt 당 이동하는 영상 시간(초)
    static var secondsPerPoint: Double { value("scrub.secondsPerPoint", defaultSecondsPerPoint) }
    /// Shift 를 누르면 이 값으로 나눈다 (정밀 탐색)
    static var shiftDivisor: Double { value("scrub.shiftDivisor", defaultShiftDivisor) }
    /// 가장 느린 스와이프의 배율. 프레임레이트에 따라 정해진다: 가장 느린 입력(1pt)이 정확히 한 프레임이 되도록
    /// (pt당 초 = 프레임 간격). 30fps → 약 0.67, 60fps → 약 0.33. 설정에서 이 프레임 수(slowFrames)를 바꿀 수 있다.
    static func slowFactor(frameDur: Double) -> Double {
        min(1, max(frameDur * slowFrames / secondsPerPoint, 0.02))
    }
    /// 가장 느린 입력 1pt 가 움직이는 프레임 수
    static var slowFrames: Double { value("scrub.slowFrames", 1) }
    /// 곡선의 기준 속도(pt/초)와 가파름. 평탄한 구간 없이 속도에 따라 이득이 끊김 없이 올라간다.
    static var curveSpeed: Double { value("scrub.curveSpeed", 500) }
    static var curveExponent: Double { value("scrub.curveExponent", 2) }
    /// 이득 = slow + (1 - slow) · (1 − e^(−(v/v0)^p)). 모든 속도에서 매끄럽고 단조 증가, 느릴수록 slow(영상 프레임레이트에 따른 하한), 빠를수록 1 에 수렴.
    static func gain(speed v: Double, floor slow: Double) -> Double {
        let x = pow(max(v, 0) / curveSpeed, curveExponent)
        return slow + (1 - slow) * (1 - exp(-x))
    }
    /// 설정을 읽는 저장소. 시험에서 빈 저장소로 바꿔 사용자 설정과 분리한다.
    nonisolated(unsafe) static var defaults: UserDefaults = .standard
    private static func value(_ key: String, _ fallback: Double) -> Double {
        let v = defaults.double(forKey: key)
        return v > 0 ? v : fallback
    }
}
