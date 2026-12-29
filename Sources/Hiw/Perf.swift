import Foundation

/// 디버그 추적: HIW_TRACE_PROXY=<파일> 이면 재생 위치·요청·구간 시작·프록시 저장을 한 줄씩 남긴다 (시각 ms, 종류, 값…)
enum PTrace {
    static let on = ProcessInfo.processInfo.environment["HIW_TRACE_PROXY"] != nil
    private static let q = DispatchQueue(label: "hiw.ptrace")
    private static let fh: FileHandle? = {
        guard let p = ProcessInfo.processInfo.environment["HIW_TRACE_PROXY"] else { return nil }
        return appendHandle(p, header: "trace")
    }()
    /// 덧붙여 쓴다 (다시 띄워도 지난 기록을 지우지 않는다). 실행마다 머리줄
    static func appendHandle(_ p: String, header: String) -> FileHandle? {
        if !FileManager.default.fileExists(atPath: p) {
            try? FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: p, contents: nil)
        }
        guard let h = FileHandle(forWritingAtPath: p) else { return nil }
        h.seekToEndOfFile()
        h.write("=== \(header) \(Date()) pid \(ProcessInfo.processInfo.processIdentifier) \(CommandLine.arguments.dropFirst().joined(separator: " "))\n".data(using: .utf8)!)
        return h
    }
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

/// 스와이프 목표 프레임 지연 (늘 켜져 있다). 시각은 모두 화면에 실제로 뜬 시각 (표시 계층의 화면 갱신 목표 시각).
/// - 목표별: 요청 → 그 목표가 화면에 뜬 시각 (shown), 뜨기 전에 다음 목표로 바뀌었으면 바뀔 때까지 (missed)
/// - 기다리는 동안: 화면 프레임이 목표와 다른 시간의 합 (behind), 그 동안 프레임 차의 시간 가중 평균과 최대
/// 제스처가 끝나면 한 줄로 요약해 stderr 와 추적 파일에 남긴다.
@MainActor
final class SwipeLatency {
    struct Summary {
        var shown: [Double] = [], missed: [Double] = []
        var span = 0.0, behind = 0.0, gapTime = 0.0, maxGap = 0
        /// 화면 갱신 한 번 동안 목표가 움직인 만큼(그리자마자 떠도 생기는 차이)을 뺀 차이: 줄일 수 있는 지연
        var excessTime = 0.0, maxExcess = 0
        var refresh = 0.0
    }
    /// 지금 시각 (시험에서는 정해진 시각으로 바꿔 끼운다: 스케줄링에 따라 결과가 흔들리지 않게)
    var clock: () -> Double = { Perf.now() }
    private(set) var current = Summary()
    private(set) var last = Summary()
    /// 늘 남기는 기록: ~/Library/Logs/Hiw/swipe-latency.log (덧붙임)
    private static let file: FileHandle? = PTrace.appendHandle(
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Hiw/swipe-latency.log").path, header: "swipe latency")
    private var target = -1, at = 0.0          // 지금 목표와 요청 시각 (0 = 이미 뜸)
    private var screen = -1                    // 화면에 떠 있는 프레임
    private var mark = 0.0                     // 마지막으로 누적한 시각
    private var history: [(t: Double, idx: Int)] = []      // 최근 화면 갱신 한 번 동안의 목표 (요청 시각순)
    /// 지금부터 화면 갱신 한 번 전까지 목표가 움직인 프레임 수
    private func motion(at t: Double) -> Int {
        guard current.refresh > 0, target >= 0 else { return 0 }
        history.removeAll { $0.t < t - current.refresh * 2 }
        let then = history.last(where: { $0.t <= t - current.refresh })?.idx ?? history.first?.idx ?? target
        return abs(target - then)
    }

    private func advance(to t: Double) {
        guard mark > 0, t > mark else { mark = max(mark, t); return }
        let dt = t - mark
        current.span += dt
        if target >= 0, screen >= 0, screen != target {
            current.behind += dt
            current.gapTime += Double(abs(target - screen)) * dt
            current.maxGap = max(current.maxGap, abs(target - screen))
            // 기준 시각은 지금 (t 는 화면 갱신 목표 시각이라 미래: 그 기준으로 재면 움직임이 0 으로 잡힌다)
            let ex = max(0, abs(target - screen) - motion(at: clock()))
            current.excessTime += Double(ex) * dt
            current.maxExcess = max(current.maxExcess, ex)
        }
        mark = t
    }
    func requested(_ idx: Int) {
        guard idx != target else { return }
        let now = clock()
        if mark == 0 { mark = now }
        advance(to: now)
        // 못 뜬 목표: 화면 갱신 한 번보다 오래 머문 것만 (그보다 짧으면 입력이 갱신보다 잦아 원래 띄울 수 없다)
        if target >= 0, at > 0, now - at >= current.refresh, current.refresh > 0 { current.missed.append(now - at) }
        target = idx; at = now
        history.append((now, idx))
    }
    /// 표시 계층이 알려 준: 프레임 idx 가 화면에 뜬 시각
    func onScreen(_ idx: Int, at t: Double, refresh: Double) {
        PTrace.log("screen \(idx) target=\(target) vsyncIn=\(String(format: "%.1f", (t - clock()) * 1000))")
        advance(to: t)
        screen = idx
        current.refresh = refresh
        if idx == target, at > 0 { current.shown.append(t - at); at = 0 }
    }
    func gestureEnded() {
        advance(to: clock())
        guard !current.shown.isEmpty || !current.missed.isEmpty else { current = Summary(); mark = 0; return }
        last = current; current = Summary(); target = -1; at = 0; mark = 0; history = []
        func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] * 1000 }
        let l = last
        let line = String(format: "swipe latency: refresh %.1fms | shown %d p50 %.1fms p95 %.1fms max %.1fms | missed %d p50 %.1fms | behind %.0f%% of %.2fs, gap avg %.1f max %d frames | beyond refresh motion avg %.1f max %d",
                          l.refresh * 1000, l.shown.count, pct(l.shown, 0.5), pct(l.shown, 0.95), pct(l.shown, 1),
                          l.missed.count, pct(l.missed, 0.5),
                          l.span > 0 ? l.behind / l.span * 100 : 0, l.span, l.behind > 0 ? l.gapTime / l.behind : 0, l.maxGap,
                          l.behind > 0 ? l.excessTime / l.behind : 0, l.maxExcess)
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
        PTrace.log(line)
        Self.file?.write("\(Date()) \(line)\n".data(using: .utf8)!)
    }
}
