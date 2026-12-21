import Foundation

/// 디버그 추적: HIW_TRACE_PROXY=<파일> 이면 재생 위치·요청·구간 시작·프록시 저장을 한 줄씩 남긴다 (시각 ms, 종류, 값…)
enum PTrace {
    static let on = ProcessInfo.processInfo.environment["HIW_TRACE_PROXY"] != nil
    private static let q = DispatchQueue(label: "hiw.ptrace")
    private static let fh: FileHandle? = {
        guard let p = ProcessInfo.processInfo.environment["HIW_TRACE_PROXY"] else { return nil }
        FileManager.default.createFile(atPath: p, contents: nil)
        return FileHandle(forWritingAtPath: p)
    }()
    private static let t0 = ProcessInfo.processInfo.systemUptime
    static func log(_ s: @autoclosure () -> String) {
        guard on else { return }
        let line = String(format: "%.1f ", (ProcessInfo.processInfo.systemUptime - t0) * 1000) + s() + "\n"
        q.async { fh?.write(line.data(using: .utf8)!) }
    }
}

/// 성능 측정 (개발용). HIW_PERF=1 일 때만 기록하고 5초마다 이름별 분포(p50/p95/최대, ms)를 stderr 로 낸다.
/// 시험에서는 enabled 를 켜고 summary() 로 읽는다.
enum Perf {
    nonisolated(unsafe) static var enabled = ProcessInfo.processInfo.environment["HIW_PERF"] != nil
    private static let lock = NSLock()
    nonisolated(unsafe) private static var samples: [String: [Double]] = [:]
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    @inline(__always) static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    static func record(_ name: String, _ seconds: Double) {
        guard enabled else { return }
        lock.lock()
        samples[name, default: []].append(seconds)
        if timer == nil, ProcessInfo.processInfo.environment["HIW_PERF"] != nil {
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { let s = Perf.summary(reset: true); if !s.isEmpty { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) } }
            t.resume(); timer = t
        }
        lock.unlock()
    }

    /// 구간 시간을 잰다
    @inline(__always) static func measure<T>(_ name: String, _ f: () throws -> T) rethrows -> T {
        guard enabled else { return try f() }
        let t0 = now(); defer { record(name, now() - t0) }
        return try f()
    }

    struct Stat { let count: Int; let p50: Double; let p95: Double; let max: Double }
    static func stats(reset: Bool = false) -> [String: Stat] {
        lock.lock(); let s = samples; if reset { samples = [:] }; lock.unlock()
        return s.mapValues { v in
            let a = v.sorted()
            func q(_ p: Double) -> Double { a[min(a.count - 1, Int(Double(a.count - 1) * p))] }
            return Stat(count: a.count, p50: q(0.5), p95: q(0.95), max: a.last ?? 0)
        }
    }
    static func summary(reset: Bool = false) -> String {
        stats(reset: reset).sorted { $0.key < $1.key }.map { k, s in
            String(format: "PERF %@ n=%d p50=%.2fms p95=%.2fms max=%.2fms", k, s.count, s.p50 * 1000, s.p95 * 1000, s.max * 1000)
        }.joined(separator: "\n")
    }
}

/// 스와이프 목표 프레임 지연 (늘 켜져 있다). 목표마다 요청 → 화면에 뜰 때까지의 시간,
/// 뜨기 전에 다음 목표로 바뀌었으면 바뀔 때까지의 시간(못 뜬 목표)과 그때 화면과 목표의 프레임 차를 모은다.
/// 제스처가 끝나면 한 줄로 요약해 stderr 와 추적 파일에 남기고, 지난 제스처 값은 last 로 읽는다.
@MainActor
final class SwipeLatency {
    struct Summary { var shown: [Double] = []; var missed: [Double] = []; var gap: [Int] = [] }
    private(set) var current = Summary()
    private(set) var last = Summary()
    private var target = -1, at = 0.0

    func requested(_ idx: Int, displayed: Int) {
        guard idx != target else { return }
        let now = Perf.now()
        if target >= 0 { current.missed.append(now - at); if displayed >= 0 { current.gap.append(abs(target - displayed)) } }
        target = idx; at = now
    }
    func shown(_ idx: Int) {
        guard idx == target, at > 0 else { return }
        current.shown.append(Perf.now() - at); at = 0
    }
    func gestureEnded() {
        guard !current.shown.isEmpty || !current.missed.isEmpty else { return }
        last = current; current = Summary(); target = -1; at = 0
        func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] * 1000 }
        let g = last.gap.sorted()
        let line = String(format: "swipe latency: shown %d p50 %.1fms p95 %.1fms max %.1fms | missed %d p50 %.1fms | gap p50 %d max %d",
                          last.shown.count, pct(last.shown, 0.5), pct(last.shown, 0.95), pct(last.shown, 1),
                          last.missed.count, pct(last.missed, 0.5), g.isEmpty ? 0 : g[g.count / 2], g.last ?? 0)
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
        PTrace.log(line)
    }
}
