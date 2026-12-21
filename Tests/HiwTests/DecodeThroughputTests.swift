import XCTest
@testable import Hiw

/// 동시 디코딩 수에 따른 처리량 (수동): HIW_BENCH_FILE=영상. 엔진 수 n 마다 구간 n 개를 동시에, 코어를 n 으로 나눠
final class DecodeThroughputTests: XCTestCase {
    func testConcurrency() throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let url = URL(fileURLWithPath: path)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let frames = Int(ProcessInfo.processInfo.environment["HIW_BENCH_FRAMES"] ?? "") ?? 120
        let gopSeconds = Double(ProcessInfo.processInfo.environment["HIW_BENCH_GOP"] ?? "") ?? 0
        for n in 1...min(cores, 6) {
            let threads = max(1, cores / n)
            let readers = try (0..<n).map { _ in try SoftwareVideoReader(url: url, maxWidth: SoftFrameSource.maxWidth, threads: threads) }
            let t0 = Perf.now()
            DispatchQueue.concurrentPerform(iterations: n) { i in
                var c = 0
                readers[i].decode(from: Double(i + 1) * gopSeconds) { _, f in _ = readers[i].image(f); c += 1; return c < frames }
            }
            let dt = Perf.now() - t0
            print(String(format: "decoders %d threads %d: %.1f fps total", n, threads, Double(n * frames) / dt))
        }
    }
}
