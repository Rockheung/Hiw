import AVFoundation
import AppKit
import CFFmpeg
import VideoToolbox

/// AVFoundation 이 디코딩하지 못하는 영상(AV1 등)용 소프트웨어 프레임 소스.
/// FFmpeg 라이브러리(libdav1d 등)로 GOP 를 디코딩해 프레임 캐시에 넣는다. 프레임 번호 = origin + idx * frameDur 격자.
final class SoftFrameSource: @unchecked Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    let url: URL
    let outW: Int, outH: Int      // 표시(회전 반영) 해상도 — 최대 1600 폭으로 축소
    let frameDur: Double          // 프레임 간격 중앙값 (참고용; 실제 시각은 pts 배열)
    let startTime: Double         // 컨테이너 start_time
    var onFrames: (() -> Void)?
    /// 뒤에서 하는 색인(키프레임·프레임 시각)이 늘어날 때마다 (임의 스레드)
    var onIndex: (() -> Void)?

    // 색인: 처음에는 앞부분만 훑고 바로 재생을 시작한 뒤, 나머지는 뒤에서 끝까지 훑으며 늘린다.
    // 여러 스레드(디코더·화면)가 읽으므로 잠금으로 보호하고, 읽을 때는 배열 사본(CoW)을 쓴다.
    private let ix = NSLock()
    private var _keyframes: [Double], _pts: [Double], _duration: Double
    private var _indexed = false          // 파일 끝까지 색인 완료
    private var scanStopped = false
    private let knownDuration: Double?    // 컨테이너가 알려 준 길이 (인덱스가 없으면 nil)
    var keyframes: [Double] { ix.lock(); defer { ix.unlock() }; return _keyframes }
    /// 모든 프레임의 표시 시각 (정렬) — 가변 프레임률도 정확
    var pts: [Double] { ix.lock(); defer { ix.unlock() }; return _pts }
    var duration: Double { ix.lock(); defer { ix.unlock() }; return _duration }
    var indexed: Bool { ix.lock(); defer { ix.unlock() }; return _indexed }

    private final class GOP {
        var frames: [Int: CVPixelBuffer] = [:]
        var cancelled = false
        var done = false          // 끝까지 디코딩 완료
        var urgent = false        // 지금 보려는 프레임이 있는 구간
        var engines: Set<Bool> = [] // 지금 이 구간을 디코딩 중인 엔진 (true = 하드웨어)
        var waiting = true          // 엔진 자리가 나기를 기다리는 중 (아직 시작 안 함)
    }
    private let lock = NSLock()
    private var gops: [Int: GOP] = [:]
    private var lru: [Int] = []
    private var idle: [SoftwareVideoReader] = []      // 열어 둔 파일/디코더 재사용
    private var hwIdle: [HWVideoReader] = []
    private var hwBroken = false                // 하드웨어 경로가 이 파일에서 실패하면 이후로는 소프트웨어만 (강건함)
    private(set) var usedHardware = false
    var allowHardware = true                    // false: 소프트웨어만 (비교 시험용)
    private var hwBusy = 0, swBusy = 0
    private var hwFPS = 0.0, swFPS = 0.0         // 이 파일에서 엔진별로 잰 디코딩 속도 (프레임/초, 평활)

    private func record(_ fps: inout Double, _ gop: GOP, since t: Date, frames n: Int) {
        lock.lock(); defer { lock.unlock() }
        guard n >= 10 else { return }                                   // 중간에 취소된 구간도 10프레임 이상이면 측정
        let v = Double(n) / max(Date().timeIntervalSince(t), 0.001)
        fps = fps == 0 ? v : fps * 0.5 + v * 0.5
    }
    private let maxFrames = 200
    /// 이 시간 안에 못 열면 '느린 파일'로 보고 색인 없이 연다
    static let quickOpen = 1.5
    static let maxWidth = 1600

    private init(url: URL, outW: Int, outH: Int, frameDur: Double, knownDuration: Double?, startTime: Double) {
        self.url = url; self.outW = outW; self.outH = outH
        self.frameDur = frameDur; self.knownDuration = knownDuration; self.startTime = startTime
        _keyframes = []; _pts = []; _duration = knownDuration ?? 0
    }
    deinit { stopIndexing() }
    /// 뒤에서 하는 색인을 멈춘다 (화면을 떠날 때)
    func stopIndexing() { ix.lock(); scanStopped = true; ix.unlock() }

    // MARK: 준비 (패킷만 훑어 프레임 시각·키프레임 수집 — 디코딩 없음)
    /// 앞부분(첫 GOP 남짓)만 훑고 바로 돌려준다. 나머지는 뒤에서 끝까지 훑으며 색인을 늘린다 (onIndex).
    /// 인덱스가 없는 영상(스트리밍 청크를 이어붙인 파일 등)도 재생은 바로 시작한다.
    static func make(url: URL) async throws -> SoftFrameSource {
        let s = try await Task.detached { () -> SoftFrameSource in
            // 여는 데 오래 걸리면(네트워크 저장소의 조각난 mp4 등) 색인 없이 빠르게 열고, 색인은 뒤에서 데운다
            let reader: SoftwareVideoReader
            do { reader = try SoftwareVideoReader(url: url, maxWidth: maxWidth, openTimeout: SlowOpen.contains(url) ? FFDeadline.seconds : quickOpen) }
            catch is FFSkip {
                SlowOpen.warm(url) {}
                reader = try SoftwareVideoReader(url: url, maxWidth: maxWidth)
            }
            let source = reader.source
            source.limitReads(seconds: FFDeadline.seconds)      // 앞부분 읽기가 멈춰 버리는 파일 대비
            defer { source.unlimitReads() }
            var kfs: [Double] = [], all: [Double] = []
            let started = Date()
            var complete = true, after = 0
            while let p = source.read() {
                guard let t = p.pts else { continue }
                all.append(t)
                if p.key { kfs.append(t) }
                // 두 번째 키프레임 뒤로 몇 패킷 더(순서가 바뀐 B 프레임) 또는 0.3초가 지나면 일단 멈춘다.
                if kfs.count >= 2 { after += 1 }
                if after > 32 || (!kfs.isEmpty && Date().timeIntervalSince(started) > 0.3) { complete = false; break }
            }
            if kfs.isEmpty { throw source.timedOut ? FFSkip() : Failure(errorDescription: "키프레임이 없습니다") }
            if source.timedOut { complete = false }
            let sorted = all.sorted()
            var gaps: [Double] = []
            for i in 1..<max(sorted.count, 1) where i < sorted.count && sorted[i] - sorted[i - 1] > 1e-6 { gaps.append(sorted[i] - sorted[i - 1]) }
            let fd = gaps.isEmpty ? 1.0 / 30 : gaps.sorted()[gaps.count / 2]
            let s = SoftFrameSource(url: url, outW: reader.scaler.displayWidth, outH: reader.scaler.displayHeight, frameDur: fd,
                                    knownDuration: source.duration, startTime: source.startTime)
            s.publish(all: all, keys: kfs, complete: complete)
            s.idle = [reader]
            return s
        }.value
        if !s.indexed { s.indexRest() }
        return s
    }

    /// 파일 처음부터 끝까지 패킷만 훑는다 (따로 연 리더로, 시간 제한 없이). 0.5초마다 색인을 늘린다.
    private func indexRest() {
        Thread.detachNewThread { [weak self] in
            guard let url = self?.url, let source = try? openVideoSource(url, timeout: nil) else { self?.publish(all: nil, keys: nil, complete: true); return }
            source.unlimitReads()
            if !source.preciseSeek { Thread.sleep(forTimeInterval: 2) }      // 느린 저장소: 첫 화면·소리가 먼저
            var kfs: [Double] = [], all: [Double] = []
            var last = Date()
            while let p = source.read() {
                guard let self else { return }
                if let t = p.pts { all.append(t); if p.key { kfs.append(t) } }
                if Date().timeIntervalSince(last) > 0.5 {
                    last = Date()
                    self.ix.lock(); let stop = self.scanStopped; self.ix.unlock()
                    if stop { return }
                    self.publish(all: all, keys: kfs, complete: false)
                }
            }
            self?.publish(all: all, keys: kfs, complete: true)
        }
    }

    /// 새 색인을 반영한다. 지금보다 짧으면 무시 (처음 빠르게 훑은 것보다 뒤의 전체 훑기가 앞부분에서는 짧을 수 있다).
    private func publish(all: [Double]?, keys: [Double]?, complete: Bool) {
        var pts: [Double] = [], kf: [Double] = []
        if let all, let keys {
            for t in all.sorted() where pts.isEmpty || t - pts[pts.count - 1] > 1e-6 { pts.append(t) }
            for t in keys.sorted() where kf.isEmpty || t - kf[kf.count - 1] > 1e-6 { kf.append(t) }
        }
        ix.lock()
        let grow = pts.count >= _pts.count && kf.count >= _keyframes.count && !pts.isEmpty
        let oldTail = _keyframes.count - 1
        if grow {
            _pts = pts; _keyframes = kf
            // 길이 정보가 없는 파일(녹화 직후 webm, 인덱스 없는 파일 등)은 마지막 프레임 시각으로 대신한다.
            _duration = max(knownDuration ?? 0, pts[pts.count - 1] + frameDur)
        }
        let wasIndexed = _indexed
        if complete { _indexed = true }
        ix.unlock()
        if grow, oldTail >= 0 {
            // 색인이 늘어나면 이전의 마지막 GOP 는 범위가 바뀐다 → 받아 둔 프레임을 버리고 필요할 때 다시 디코딩
            lock.lock()
            if let g = gops[oldTail] { g.cancelled = true; gops[oldTail] = nil; lru.removeAll { $0 == oldTail } }
            lock.unlock()
        }
        if grow || (complete && !wasIndexed) { onIndex?() }
    }

    /// 아직 색인이 끝나지 않은 마지막 GOP (끝이 어디인지 모른다)
    private func openTail(_ k: Int) -> Bool {
        ix.lock(); defer { ix.unlock() }
        return !_indexed && k == _keyframes.count - 1
    }

    // MARK: 프레임 격자 (pts 배열 기반)
    var frameCount: Int { pts.count }
    func time(of idx: Int) -> Double { let pts = self.pts; return pts[min(max(idx, 0), pts.count - 1)] }
    /// t 이하(1e-4 허용)의 마지막 프레임 번호. t 가 첫 프레임 이전이면 -1.
    func index(at t: Double) -> Int {
        let pts = self.pts
        var lo = 0, hi = pts.count
        while lo < hi { let m = (lo + hi) / 2; if pts[m] <= t + 1e-4 { lo = m + 1 } else { hi = m } }
        return lo - 1
    }
    /// t 에 가장 가까운 프레임 번호
    func frameIndex(round t: Double) -> Int {
        let pts = self.pts
        let i = index(at: t)
        if i + 1 < pts.count, abs(pts[i + 1] - t) < abs(t - pts[max(i, 0)]) { return i + 1 }
        return max(i, 0)
    }

    private func gopIndex(forFrame idx: Int) -> Int {
        let t = time(of: idx) + 0.0005
        let keyframes = self.keyframes
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m] <= t { lo = m + 1 } else { hi = m } }
        return max(lo - 1, 0)
    }

    func frame(_ idx: Int) -> CVPixelBuffer? {
        let k = gopIndex(forFrame: idx)
        lock.lock(); defer { lock.unlock() }
        return gops[k]?.frames[idx]
    }

    /// idx 이하(시간상 이전)에서 이미 디코딩된, idx 에 가장 가까운 프레임 — 구간과 무관. 목표 프레임이 속한 구간의 키프레임이 디코딩돼 있으면 그것도 후보.
    func decoded(atOrBefore idx: Int) -> (Int, CVPixelBuffer)? {
        lock.lock(); defer { lock.unlock() }
        var best: (Int, CVPixelBuffer)?
        for g in gops.values { for (j, pb) in g.frames where j <= idx && (best == nil || j > best!.0) { best = (j, pb) } }
        return best
    }

    /// from(제외)과 to(포함) 사이에서 이미 디코딩된, to 에 가장 가까운 프레임 — 구간(GOP)과 무관 (빠른 탐색에서 진행 방향으로 대신 보여 줄 프레임)
    func decoded(after from: Int, toward to: Int) -> (Int, CVPixelBuffer)? {
        lock.lock(); defer { lock.unlock() }
        var best: (Int, CVPixelBuffer)?
        for g in gops.values {
            for (j, pb) in g.frames {
                let inRange = to >= from ? (j > from && j <= to) : (j < from && j >= to)
                guard inRange else { continue }
                if best == nil || abs(to - j) < abs(to - best!.0) { best = (j, pb) }
            }
        }
        return best
    }

    /// idx 가 속한 구간의 키프레임 (idx 이하에서 가장 가까운 키프레임)의 프레임 번호
    func keyframeIndex(atOrBefore idx: Int) -> Int? {
        let k = gopIndex(forFrame: idx); let kf = keyframes
        return kf.indices.contains(k) ? frameIndex(round: kf[k]) : nil
    }

    /// idx 이하에서 같은 GOP 안에 이미 디코딩된 가장 가까운 프레임 (목표 프레임이 아직 없을 때의 대체 표시용)
    func nearest(atOrBefore idx: Int) -> (Int, CVPixelBuffer)? {
        let k = gopIndex(forFrame: idx)
        let keyframes = self.keyframes
        guard keyframes.indices.contains(k) else { return nil }
        let lo = frameIndex(round: keyframes[k])
        lock.lock(); defer { lock.unlock() }
        guard let g = gops[k] else { return nil }
        var j = idx
        while j >= lo { if let pb = g.frames[j] { return (j, pb) }; j -= 1 }
        return nil
    }

    /// idx 가 속한 GOP 디코딩을 시작/유지. dir 쪽 경계가 가까우면 이웃 GOP 도 미리 디코딩.
    func request(_ idx: Int, dir: Int) {
        let k = gopIndex(forFrame: idx)
        let keyframes = self.keyframes
        lock.lock(); defer { lock.unlock() }
        var want: [Int] = []
        let margin = 150 * frameDur       // 이웃 GOP 를 일찍 준비 (4K AV1 은 GOP 하나 디코딩에 수 초)
        if dir >= 0, k + 1 < keyframes.count, time(of: idx) + margin >= keyframes[k + 1] { want.append(k + 1) }
        if dir <= 0, k > 0, time(of: idx) - margin <= keyframes[k] { want.append(k - 1) }
        want.append(k)
        // 더 이상 필요 없는 GOP 의 진행 중 디코딩은 취소 (받은 프레임은 유지, 필요해지면 다시 시작)
        for (gk, g) in gops where !want.contains(gk) && !g.done && !g.cancelled {
            g.cancelled = true
        }
        for g in want { touch(g, urgent: g == k) }
        evict(keep: Set(want))
    }

    private func touch(_ k: Int, urgent: Bool = false) {
        lru.removeAll { $0 == k }; lru.append(k)
        if let old = gops[k], !old.cancelled || old.done {
            if urgent, !old.urgent {
                old.urgent = true
                // 미리 받던 구간이 '지금 볼 구간'이 됐는데 느린 엔진이 처리 중이면, 빠른 엔진도 붙여 경쟁시킨다 (먼저 채운 쪽이 이김)
                let hwFaster = swFPS == 0 || hwFPS >= swFPS
                if !old.done, !old.engines.isEmpty, !old.engines.contains(hwFaster), free(hwFaster) { start(k, old, hw: hwFaster) }
            }
            return
        }
        let g = GOP()
        g.urgent = urgent
        if let old = gops[k] { g.frames = old.frames }      // 취소됐던 GOP: 받아둔 프레임은 이어서 사용
        gops[k] = g
        schedule()
    }

    // MARK: 엔진 자리 (동시 디코딩 상한: 하드웨어 1, 소프트웨어 2)
    // 빠르게 탐색해도 구간마다 디코더를 새로 띄우지 않는다. 자리가 없으면 기다리고, 기다리는 동안 필요 없어진 구간은 시작하지 않는다.
    static let maxSoftware = 2
    private var hwUsable: Bool { !hwBroken && allowHardware }
    /// 지금 보려는 구간이 CPU(소프트웨어) 디코딩으로 가는가 — 하드웨어를 못 쓰거나, 이 파일에서 소프트웨어가 더 빠르다고 잰 경우
    var cpuDecoding: Bool {
        lock.lock(); defer { lock.unlock() }
        return !(hwUsable && (swFPS == 0 || hwFPS >= swFPS))
    }
    /// lock 안에서
    private func free(_ hw: Bool) -> Bool { hw ? hwUsable && hwBusy == 0 : swBusy < Self.maxSoftware }
    /// lock 안에서: 자리를 잡고 디코딩 시작
    private func start(_ k: Int, _ g: GOP, hw: Bool) {
        if hw { hwBusy += 1 } else { swBusy += 1 }
        g.waiting = false
        g.engines.insert(hw)
        Task.detached(priority: .userInitiated) { [weak self] in self?.decode(k, g, hw: hw) }
    }
    /// lock 안에서: 기다리는 구간을 빈 자리에 배정 (지금 볼 구간 먼저, 그다음 최근에 요청된 순)
    /// 지금 보려는 구간은 이 파일에서 더 빠른 엔진으로, 미리 받는 이웃 구간은 남는 엔진으로.
    /// 엔진별 속도는 실제로 디코딩하며 잰다 (4K VP9 은 소프트웨어가, H.264 는 하드웨어가 빨랐음).
    private func schedule() {
        let order = gops.filter { $0.value.waiting && !$0.value.cancelled }
            .sorted { a, b in
                if a.value.urgent != b.value.urgent { return a.value.urgent }
                return (lru.lastIndex(of: a.key) ?? -1) > (lru.lastIndex(of: b.key) ?? -1)
            }
        let hwFaster = swFPS == 0 || hwFPS >= swFPS
        for (k, g) in order {
            let first = hwFaster && hwUsable
            if free(first) { start(k, g, hw: first) }
            else if free(!first), !first || hwUsable { start(k, g, hw: !first) }
            else if !hwUsable, free(false) { start(k, g, hw: false) }
            if !free(true), !free(false) { break }
        }
    }

    private func evict(keep: Set<Int>) {
        func total() -> Int { gops.values.reduce(0) { $0 + $1.frames.count } }
        while total() > maxFrames, let victim = lru.first(where: { !keep.contains($0) }) {
            gops[victim]?.cancelled = true
            gops[victim] = nil
            lru.removeAll { $0 == victim }
        }
    }

    // MARK: GOP 디코딩 (프로세스 없이 라이브러리로)
    /// 자리는 start() 에서 잡았다. 끝나면 자리를 돌려주고 기다리는 구간을 배정한다.
    private func decode(_ k: Int, _ gop: GOP, hw: Bool) {
        defer { lock.lock(); gop.engines.remove(hw); gop.engines.remove(false); schedule(); lock.unlock() }
        lock.lock(); let before = gop.frames.count; lock.unlock()
        func made(since b: Int) -> Int { lock.lock(); defer { lock.unlock() }; return gop.frames.count - b }
        if hw {
            let t0 = Date()
            let ok = decodeHardware(k, gop)
            lock.lock(); hwBusy -= 1; lock.unlock()
            if ok { record(&hwFPS, gop, since: t0, frames: made(since: before)); return }
            lock.lock(); swBusy += 1; gop.engines.insert(false); lock.unlock()      // 하드웨어 실패 → 같은 구간을 소프트웨어로 (강건함)
        }
        let t1 = Date()
        lock.lock(); let before2 = gop.frames.count; lock.unlock()
        decodeSoftware(k, gop)
        lock.lock(); swBusy -= 1; lock.unlock()
        record(&swFPS, gop, since: t1, frames: made(since: before2))
    }

    /// 하드웨어(VideoToolbox 비동기 + Metal 축소). 실패하면 false → 소프트웨어로 다시.
    private func decodeHardware(_ k: Int, _ gop: GOP) -> Bool {
        lock.lock(); let pooled = takeFresh(&hwIdle) { $0.source.preciseSeek }; lock.unlock()
        guard let reader = pooled ?? (try? HWVideoReader(url: url, maxWidth: Self.maxWidth)) else {
            lock.lock(); hwBroken = true; lock.unlock(); return false
        }
        let keyframes = self.keyframes, count = frameCount, tail = openTail(k)
        guard keyframes.indices.contains(k) else { return true }
        let start = keyframes[k]
        let lo = frameIndex(round: start)
        let hi = k + 1 < keyframes.count ? frameIndex(round: keyframes[k + 1]) : count      // [lo, hi)
        let next = k + 1 < keyframes.count ? keyframes[k + 1] : .infinity
        var beyond = 0
        nonisolated(unsafe) var got = 0
        let ok = reader.run(from: start, keepGoing: { t, _ in
            lock.lock(); let c = gop.cancelled || gop.done; lock.unlock()
            if c { return false }
            // 다음 키프레임 뒤로 몇 패킷 더: 열린 GOP 에서 앞 구간에 보이는 프레임이 뒤늦게 디코딩되는 경우 대비
            if t >= next - 0.0005 { beyond += 1; if beyond > 8 { return false } }
            return true
        }) { [weak self] t, pb in
            guard let self else { return }
            let idx = self.frameIndex(round: t)
            guard idx >= lo, idx < hi else { return }
            if tail, abs(self.time(of: idx) - t) > self.frameDur * 0.5 { return }      // 아직 색인되지 않은 프레임
            self.lock.lock()
            if gop.frames[idx] == nil { gop.frames[idx] = pb; got += 1 }      // 취소됐더라도 디코딩한 프레임은 저장
            let n = got
            self.lock.unlock()
            if n == 1 || n % 6 == 0 { self.onFrames?() }
        }
        lock.lock()
        let cancelled = gop.cancelled
        if !ok || (got == 0 && !cancelled) { hwBroken = true }      // 넣기 실패·프레임 없음 → 이 파일은 소프트웨어로
        else { usedHardware = true; if !cancelled, !tail { gop.done = true } }
        if hwIdle.count < 3, !hwBroken { hwIdle.append(reader) }
        let fine = !hwBroken
        lock.unlock()
        if fine { onFrames?() }
        return fine
    }

    private func decodeSoftware(_ k: Int, _ gop: GOP) {
        let keyframes = self.keyframes, count = frameCount, tail = openTail(k)
        guard keyframes.indices.contains(k) else { return }
        let start = keyframes[k]
        let lo = frameIndex(round: start)
        let hi = k + 1 < keyframes.count ? frameIndex(round: keyframes[k + 1]) : count      // [lo, hi)
        lock.lock(); let pooled = takeFresh(&idle) { $0.source.preciseSeek }; let cancelled = gop.cancelled; lock.unlock()
        defer { if let pooled { recycle(pooled) } }
        if cancelled { return }
        let fresh = pooled == nil ? try? SoftwareVideoReader(url: url, maxWidth: Self.maxWidth) : nil
        guard let reader = pooled ?? fresh else { return }
        defer { if let fresh { recycle(fresh) } }
        var n = 0
        reader.decode(from: start) { t, f in
            let idx = frameIndex(round: t)
            if idx >= hi { return false }
            if tail, t > time(of: count - 1) + frameDur * 0.5 { return false }      // 아직 색인되지 않은 프레임
            lock.lock(); let c = gop.cancelled || gop.done; let have = gop.frames[idx] != nil; lock.unlock()
            // 이미 디코딩한 프레임은 취소됐더라도 저장한다 (빠른 탐색에서는 키프레임 한 장이 나오기 전에 목표가 다음 구간으로 넘어가곤 한다)
            if idx >= lo, !have, let pb = reader.scaler.convert(f) {
                lock.lock(); gop.frames[idx] = pb; lock.unlock()
                n += 1; if n == 1 || n % 6 == 0 || c { onFrames?() }      // 첫 프레임은 바로 알린다
            }
            return !c
        }
        lock.lock(); if !gop.cancelled, !tail { gop.done = true }; lock.unlock()
        onFrames?()
    }

    /// 풀에서 리더 하나. 색인 없이 열었던 리더는 색인이 준비됐으면 버린다 (새로 열면 탐색이 정확).
    private func takeFresh<R>(_ pool: inout [R], _ precise: (R) -> Bool) -> R? {
        let slow = SlowOpen.contains(url)
        while let r = pool.popLast() { if precise(r) || slow { return r } }
        return nil
    }

    private func recycle(_ r: SoftwareVideoReader) {
        lock.lock(); defer { lock.unlock() }
        if idle.count < 3 { idle.append(r) }
    }

    // MARK: 키프레임 썸네일 (동시 실행 2개로 제한)
    private static let gate = Gate(limit: 2)
    func thumbnail(at t: Double, width: Int = 320) async -> NSImage? {
        let k = ThumbCache.shared.key(url, "soft\(Int((t * 1000).rounded()))/\(width)")
        if let i = ThumbCache.shared.get(k) { return i }
        await Self.gate.enter(); defer { Task { await Self.gate.leave() } }
        guard let cg = await Self.still(url: url, at: t, width: width) else { return nil }
        return ThumbCache.shared.put(k, cg: cg)
    }

    private static func still(url: URL, at t: Double, width: Int) async -> CGImage? {
        await Task.detached { () -> CGImage? in
            guard let r = try? SoftwareVideoReader(url: url, maxWidth: width), let pb = r.frame(at: t) else { return nil }
            var cg: CGImage?
            VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cg)
            return cg
        }.value
    }

    // MARK: 그리드용 대표 프레임 (QuickLook 이 못 만드는 webm/mkv 등)
    static func poster(url: URL, size: CGFloat) async -> NSImage? {
        await gate.enter(); defer { Task { await gate.leave() } }
        let w = Int(size * 2)
        var cg = await still(url: url, at: 1, width: w)
        if cg == nil { cg = await still(url: url, at: 0, width: w) }
        return cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
    }
}

/// 간단한 동시 실행 제한
actor Gate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }
    func enter() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func leave() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}
