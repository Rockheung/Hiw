import XCTest
@testable import Hiw

/// 불릿 모드 역방향 스텝 측정 (수동 실행). HIW_BENCH_FILE=영상 경로, HIW_BENCH_MODE=old|prefetch|proxy
/// old: bullet·프록시 없음 (스케줄러 변경은 포함 — 변경 전 코드와 같지 않다) / prefetch: bullet 이웃 구간 미리 디코딩만 / proxy: 부분 인트라 프록시까지
final class ProxyBench: XCTestCase {
    func testBulletBackwardSteps() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let mode = env["HIW_BENCH_MODE"] ?? "proxy"
        setenv("HIW_PROXY", mode == "proxy" ? "1" : "0", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = false
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        s.bullet = mode != "old"
        let top = Int(env["HIW_BENCH_TOP"] ?? "") ?? 1210, bottom = Int(env["HIW_BENCH_BOTTOM"] ?? "") ?? 810
        let interval = Double(env["HIW_BENCH_INTERVAL"] ?? "") ?? 0.05

        func show(_ i: Int, dir: Int) async -> Double {
            let t0 = Date()
            s.request(i, dir: dir)
            while s.frame(i) == nil, Date().timeIntervalSince(t0) < 60 { try? await Task.sleep(nanoseconds: 2_000_000) }
            if s.frame(i) == nil { XCTFail("프레임 \(i) 가 60초 안에 나오지 않음") }
            return Date().timeIntervalSince(t0)
        }
        _ = await show(top, dir: 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        func pass(_ name: String, from a: Int, to b: Int) async {
            var waits: [Double] = []
            let d = b > a ? 1 : -1
            var i = a
            while i != b {
                i += d
                let w = await show(i, dir: d)
                waits.append(w)
                if w > 0.05 { print(String(format: "LATE %@ idx=%d wait=%.3f", name, i, w)) }
                if w < interval { try? await Task.sleep(nanoseconds: UInt64((interval - w) * 1e9)) }
            }
            let late = waits.filter { $0 > 0.05 }
            print(String(format: "BENCH %@ %@ %@: steps=%d late(>50ms)=%d stall=%.2fs max=%.3fs proxyFrames=%d",
                         mode, (path as NSString).lastPathComponent, name, waits.count, late.count, late.reduce(0, +), waits.max() ?? 0, s.proxyFrames))
        }
        await pass("back1", from: top, to: bottom)
        await pass("fwd", from: bottom, to: top)
        await pass("back2", from: top, to: bottom)
    }
}
