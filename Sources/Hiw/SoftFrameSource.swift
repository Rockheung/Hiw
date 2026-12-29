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
        var background = false      // 부분 프록시를 채우려고 미리 디코딩하는 구간: 프레임은 프록시에만 넣는다
        var startedBackground = false   // 미리 채우기로 엔진 자리를 잡았다 (도중에 지금 볼 구간이 돼도 bgBusy 는 이것으로 돌려준다)
        var rank = 0                // 미리 채우는 순서 (backgroundPlan 의 순서)
        var partial = false         // 미리 채우던 중 넘겨받음: 앞부분은 프록시에만 있을 수 있다
        var tiers: Set<Int>? = nil   // 미리 채우기: 채울 프록시 단계 (nil = 모두)
        var accel = false           // 시간표 보정 파일의 미리 채우기를 FFmpeg VideoToolbox 가속으로 (CPU 를 거의 안 쓴다)
        var paused = false          // 디코딩을 잠시 멈춤 (디코더 상태·받은 프레임은 그대로, 풀리면 이어서): 앞 구간에 CPU 를 넘길 때
    }
    private let lock = UnfairLock()      // 화면 스레드가 기다리면 쥐고 있는 (낮은 우선순위) 디코딩 스레드의 우선순위를 올린다 (NSLock 은 안 함)
    private var gops: [Int: GOP] = [:]
    private var lru: [Int] = []
    private var idle: [SoftwareVideoReader] = []      // 열어 둔 파일/디코더 재사용
    private var hwIdle: [HWVideoReader] = []
    private var hwBroken = false                // 하드웨어 경로가 이 파일에서 실패하면 이후로는 소프트웨어만 (강건함)
    /// 시간표를 다시 매기는 파일 (TimestampRepair)
    private(set) var retimed = false
    private(set) var usedHardware = false
    /// 네이티브 탐색 (AVFoundation 이 여는 H.264/HEVC): FFmpeg 없이 샘플 표 + VideoToolbox. 하드웨어가 실패할 때만 FFmpeg 소프트웨어로
    private(set) var native: NativeSampleTable?
    /// 동시에 돌리는 VideoToolbox 세션 수 (네이티브는 HIW_VT_SESSIONS, 기본 2)
    private var maxHardware = 1
    var allowHardware = true                    // false: 소프트웨어만 (비교 시험용)
    private var hwBusy = 0, swBusy = 0
    private var planCenter = -1
    private var planSeq = 0                           // 미리 채우기 계획 순번 (먼저 계획한 구간이 먼저)                       // 미리 채우기 계획을 짠 중심 구간
    private var lastReq: (idx: Int, at: Double)?      // 직전 요청 (스와이프 속도 측정)
    /// 비교 측정용: HIW_PREFETCH_LEGACY=1 이면 예전 고정 범위로 미리 푼다
    static let legacyPrefetch = ProcessInfo.processInfo.environment["HIW_PREFETCH_LEGACY"] == "1"
    private(set) var scrubFPS = 0.0
    private var reqStep = 0, reqInterval = 0.0        // 직전 두 요청 사이의 프레임 차·시간                   // 지금 스와이프 속도 (프레임/초, 직전 두 요청에서 잰 값)
    private var hwFPS = 0.0, swFPS = 0.0         // 이 파일에서 엔진별로 잰 디코딩 속도 (프레임/초, 평활)

    // MARK: 부분 인트라 프록시
    // 키프레임 간격이 길어 역방향으로 키프레임을 넘을 때 앞 구간 전체를 디코딩하는 시간이 체감될 만한 파일이면 저절로 켜진다 (needsProxy).
    // 켜지면 디코딩한 프레임을 모두 프록시에도 넣고, 재생 중이 아니면(멈춤·스와이프) 지금 위치 주변(뒤쪽 우선)을 남는 엔진으로 미리 채운다 (backgroundPlan):
    // 손이 쉬는 동안 채워 두면 처음 가는 구간을 거꾸로 넘을 때의 대기가 없어진다.
    private var proxy: TieredProxy?
    private var pressure: DispatchSourceMemoryPressure?
    private var playingNow = false
    /// 미리 채우기의 중심 프레임: 마지막 요청, 또는 (네이티브) AVPlayer 재생 위치 (follow)
    private var focusIdx: Int?
    private var focusAt: Double?
    /// 스와이프 중 (마지막 방향 있는 요청에서 swipeQuiet 안): 미리 채우기를 멈추고 목표 구간에 몰아 준다
    private var swipingUntil = Date.distantPast
    static let swipeQuiet = 0.3        // 색인 전에 알게 된 중심 (초)
    /// 미리 채우기로 끝까지 디코딩한 구간 → (단계, 시각). 압축이 밀려 아직 저장되지 않았어도 잠시 다시 고르지 않는다 (같은 구간을 두 번 디코딩하던 문제)
    private var filled: [Int: (Set<Int>, Date)] = [:]
    static let filledGrace = 2.0      // 압축 대기열이 비는 동안만 (그 뒤 프레임이 버려졌으면 다시 고른다)
    private var _indexedSnapshot = false
    /// 가장 낮은 단계로 파일 전체를 덮는 중 (lock): 그동안은 가장 낮은 단계만 만든다. 화면 쪽 디코딩은 맨 위 단계도 (어차피 디코딩한 프레임)
    private var firstPass = true
    /// lock 안에서: 화면 쪽 디코딩이 넣을 단계
    private var foregroundTiers: Set<Int>? { firstPass ? proxy.map { [0, $0.tiers.count - 1] } : nil }
    private var fillTries: [Int: Int] = [:]      // 구간별 미리 채우기 시도 (다 못 채우는 구간을 끝없이 다시 디코딩하지 않게)
    private var accelIdle: [SoftwareVideoReader] = []   // 보정 파일 미리 채우기 (VideoToolbox 가속)
    private var bgIdle: [SoftwareVideoReader] = []      // 미리 채우기 전용 (스레드를 코어의 7할로)
    /// 미리 채우기 소프트웨어 디코더의 스레드 수: 코어의 5할
    /// 미리 채우기 CPU 스레드: 사용자 지정 상한 (시스템 자원의 7할). 동시 디코더 수는 1: 잰 처리량이 디코더 수와 무관 (M1 Max 4K60 AV1:
    /// 1개 10스레드 176fps, 2개 193, 3개 188, 6개 173 — DecodeThroughputTests)
    static let fillThreads = max(1, ProcessInfo.processInfo.activeProcessorCount * 7 / 10)
    private var bgBusy = 0
    private var current = -1          // 지금 볼 구간 (마지막 request)
    private var lastRequest: (Int, Int)?
    /// 역방향으로 키프레임을 넘을 때 기다릴 시간(앞 구간 전체 디코딩)이 이보다 길면 프록시를 쓴다 (초)
    static let proxyCost = 0.15
    /// 미리 채우는 범위의 일 양 상한: 이 파일의 디코딩 속도로 이 시간 안에 끝낼 만큼 (초)
    static let proxyWorkSeconds = 20.0
    /// 시험 비교용: HIW_PROXY=0 이면 프록시를 쓰지 않는다
    static var proxyEnabled: Bool { ProcessInfo.processInfo.environment["HIW_PROXY"] != "0" }
    var proxyFrames: Int { lock.lock(); let p = proxy; lock.unlock(); return p?.count ?? 0 }
    /// 탐색 바의 프록시 지도 (칸마다 가장 높은 단계, -1 = 없음)와 단계 수
    func proxyCoverage(buckets: Int) -> (map: [Int8], tiers: Int) {
        lock.lock(); let p = proxy, n = pts.count; lock.unlock()
        guard let p else { return ([], 0) }
        return (p.coverage(frames: n, buckets: buckets), p.tiers.count)
    }
    /// 측정용: 단계별 (장 수, 메모리 바이트, 파일 바이트)
    var proxyTiers: [(count: Int, memory: Int, disk: Int)] {
        lock.lock(); let p = proxy; lock.unlock()
        return p?.tiers.map { ($0.count, $0.usedBytes, $0.diskBytes) } ?? []
    }
    /// 추적용: 프록시에 이 프레임이 있는가 (풀렸는지와 무관)
    func proxyHas(_ i: Int) -> Bool { lock.lock(); let p = proxy; lock.unlock(); return p?.has(i) ?? false }
    /// 프록시 압축 형식 (표시용). 프록시가 아직 없으면 nil
    var proxyCodec: String? { lock.lock(); let p = proxy; lock.unlock(); return p?.codecLabel }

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
    deinit { stopIndexing(); pressure?.cancel() }
    /// 뒤에서 하는 색인을 멈춘다 (화면을 떠날 때)
    func stopIndexing() { ix.lock(); scanStopped = true; ix.unlock() }
    /// 영상을 닫았다: 색인을 멈추고 모든 구간(미리 채우기 포함)을 취소, 새로 시작하지 않는다.
    /// 그러지 않으면 닫은 영상의 미리 채우기가 하드웨어 디코더를 20초 가까이 더 쓴다 (#33 측정)
    func shutdown() {
        stopIndexing()
        lock.lock(); shut = true; for g in gops.values { g.cancelled = true; g.paused = false }; lock.unlock()
        PTrace.log("source shutdown")
    }
    private var shut = false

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
            // 시간표 보정 파일: 하드웨어 경로(VideoToolbox)는 컨테이너 시각대로 내보내므로 쓰지 않는다 (소프트웨어 디코더가 표시 순서로 다시 매긴다)
            if reader.retime != nil { s.hwBroken = true; s.retimed = true }
            s.publish(all: all, keys: kfs, complete: complete)
            s.idle = [reader]
            return s
        }.value
        if !s.indexed { s.indexRest() }
        s.startFilling()      // 손대기 전부터 남는 자원으로 프록시를 채운다
        return s
    }

    /// 네이티브 탐색용 (FFmpeg 없이). 색인은 샘플 표에서 한 번에 (디코딩·훑기 없음). 재생은 호출자(AVPlayer) 몫
    static func makeNative(url: URL, retime: Bool, at: Double = 0) async throws -> SoftFrameSource {
        let table = try await NativeSampleTable.build(url: url, retime: retime)
        guard HWVideoReader.enabled, GPUScaler.shared.available, !table.keys.isEmpty else { throw NativeSampleTable.Bail(why: "하드웨어 경로 꺼짐") }
        let i = table.info
        let geo = FFScaler(sourceWidth: i.width, sourceHeight: i.height, rotation: i.rotation, maxWidth: maxWidth)
        let s = SoftFrameSource(url: url, outW: geo.displayWidth, outH: geo.displayHeight, frameDur: table.frameDur,
                                knownDuration: table.duration, startTime: table.startTime)
        s.native = table
        s.maxHardware = Int(ProcessInfo.processInfo.environment["HIW_VT_SESSIONS"] ?? "") ?? 2
        s.focusAt = at      // 미리 채우기는 지금 재생 위치부터 (색인을 넣자마자 채우기 시작)
        s.publish(all: table.visible, keys: table.keys, complete: true)
        s.startFilling()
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
            let px = proxy, again = current == oldTail ? lastRequest : nil
            lock.unlock()
            px?.remove(frameIndex(round: kf[oldTail]), Int.max)
            px?.keyFrames = kf.map { frameIndex(round: $0) }
            if let (i, d) = again { request(i, dir: d) }      // 지금 보던 구간을 버렸다: 새 범위로 다시
        }
        if grow || (complete && !wasIndexed) { onIndex?() }
        if grow { startFilling() }      // 새로 알게 된 구간도 채울 대상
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

    /// idx 가 속한 구간의 키프레임 프레임 번호
    func keyframeIndex(of idx: Int) -> Int? {
        let k = gopIndex(forFrame: idx), kf = keyframes
        return kf.indices.contains(k) ? frameIndex(round: kf[k]) : nil
    }

    /// 원본 디코딩이면 exact = true, 프록시에서 풀었으면 false
    func lookup(_ idx: Int) -> (CVPixelBuffer, exact: Bool)? {
        let k = gopIndex(forFrame: idx)
        lock.lock(); let pb = gops[k]?.frames[idx]; lock.unlock()
        if let pb { return (pb, true) }
        return frame(idx, wait: false).map { ($0, false) }      // 화면 스레드: 프록시는 미리 풀린 것만
    }

    /// 기다리는 동안 띄울 프레임: target 에서 from 쪽으로 (from 은 빼고) 훑어 이미 있는 것(원본·풀어 둔 프록시) 중 목표에 가장 가까운 것.
    /// 디코딩을 새로 시키지 않는다. 화면이 스와이프 반대로 가지 않게 호출자가 from(지금 그린 프레임)을 준다.
    func nearestAvailable(target: Int, from: Int, limit: Int = 600) -> (CVPixelBuffer, Int, exact: Bool)? {
        let step = from < target ? -1 : 1
        var i = target, n = 0
        lock.lock(); let px = proxy; lock.unlock()
        while i != from, n < limit {
            let k = gopIndex(forFrame: i)
            lock.lock(); let pb = gops[k]?.frames[i]; lock.unlock()
            if let pb { return (pb, i, true) }
            if let pb = px?.peekReady(i) { return (pb, i, false) }
            i += step; n += 1
        }
        return nil
    }

    /// 목표 프레임을 원본에서 디코딩한다 (입력이 멈췄는데 프록시 프레임을 보고 있을 때). 이미 원본을 디코딩 중이면 그대로 둔다.
    func refine(_ idx: Int) {
        let k = gopIndex(forFrame: idx)
        lock.lock(); defer { lock.unlock() }
        if gops[k]?.frames[idx] != nil { return }
        current = k
        for (gk, g) in gops where gk != k { g.urgent = false }
        if let g = gops[k], !g.background, !g.cancelled, !g.done {      // 원본으로 디코딩 중: 목표 프레임도 곧 온다
            g.urgent = true; schedule(); return
        }
        // 미리 채우던 구간(프레임을 프록시에만 넣는다)이나 프레임이 빠진 채 끝난 구간은 새로
        let g = GOP()
        g.urgent = true
        if let old = gops[k] { old.cancelled = true; g.frames = old.frames }
        gops[k] = g
        lru.removeAll { $0 == k }; lru.append(k)
        schedule()
    }

    /// wait: false 면 프록시는 미리 풀어 둔 것만 꺼낸다 (화면 스레드에서 풀지 않는다. 풀리면 onFrames 로 다시 묻는다)
    /// 추적용: 이 프레임이 든 구간의 상태
    func debugState(_ idx: Int) -> String {
        let k = gopIndex(forFrame: idx)
        lock.lock(); defer { lock.unlock() }
        guard let g = gops[k] else { return "gop=\(k) none cur=\(current)" }
        return "gop=\(k) have=\(g.frames.count) waiting=\(g.waiting) engines=\(g.engines.count) paused=\(g.paused) bg=\(g.background) done=\(g.done) cancelled=\(g.cancelled) px=\(proxy?.has(idx) ?? false)"
    }
    func frame(_ idx: Int, wait: Bool = true) -> CVPixelBuffer? {
        let k = gopIndex(forFrame: idx)
        lock.lock(); let pb = gops[k]?.frames[idx]; let px = proxy; lock.unlock()
        if let pb { return pb }
        guard let px, px.has(idx) else { return nil }
        if !wait { return px.readyImage(idx) }
        if let img = Perf.measure("lookup.proxyImage", { px.image(idx) }) { return img }
        // 프록시에서 풀지 못해 버렸다: 그 구간을 원본에서 다시 디코딩 (화면은 디코딩이 끝나면 onFrames 로 다시 묻는다)
        request(idx, dir: 0)
        return nil
    }

    /// lock 안에서: 이 파일에서 지금 디코딩에 쓰는 엔진의 속도 (아직 재지 않았으면 0)
    private var decodeFPS: Double {
        let hwFaster = swFPS == 0 || hwFPS >= swFPS
        return hwUsable && hwFaster && hwFPS > 0 ? hwFPS : swFPS
    }
    /// lock 안에서: 역방향으로 키프레임을 넘을 때 앞 구간 전체를 디코딩하는 시간이 체감될 만큼 긴가
    /// 엔진과 무관하게 (CPU·하드웨어), 지금 볼 구간을 맡는 엔진의 잰 속도로 판단한다. 재기 전에는 실시간의 4배로 디코딩한다고 보고 추정
    /// (재고 나서 켜면 첫 구간 디코딩 동안 — 4K AV1 CPU 는 십수 초 — 지나간 프레임을 놓친다).
    private func needsProxy(_ kf: [Double]) -> Bool {
        guard Self.proxyEnabled, !kf.isEmpty else { return false }
        let n = frameCount
        guard n > 0 else { return false }
        let gopFrames = Double(n) / Double(kf.count)
        let fps = decodeFPS
        let cost = fps > 0 ? gopFrames / fps : gopFrames * frameDur / 4
        return cost > Self.proxyCost
    }
    /// [lo, hi) 프레임 범위
    private func range(_ k: Int, _ kf: [Double]) -> (Int, Int) {
        let lo = frameIndex(round: kf[k])
        return (lo, k + 1 < kf.count ? frameIndex(round: kf[k + 1]) : frameCount)
    }
    /// lock 안에서: 프록시로 미리 채울 구간과 단계 (우선순위 순). 파일 전체가 대상이다.
    /// - 단계마다 담을 수 있는 만큼(메모리 + 파일 몫)만, 지금 위치에서 가까운 구간부터 (뒤쪽과 진행 방향은 더 가깝게 친다)
    /// - 가장 낮은 단계(긴 변 480)로 전체를 먼저 덮는다. 그중에서는 긴 구간(거꾸로 넘을 때 비싼 곳)·가까운 구간 먼저
    /// - 그다음 높은 단계를 가까운 순으로. 한 번 디코딩하며 그 구간에 빠진 단계를 모두 채운다
    private func fillPlan(_ k: Int, _ dir: Int, _ kf: [Double], limit: Int) -> [(Int, Set<Int>)] {
        guard let proxy, !kf.isEmpty, limit > 0 else { return [] }
        let center = min(max(k, 0), kf.count - 1)
        func eff(_ g: Int) -> Double {
            let d = g - center
            var e = Double(abs(d))
            if d < 0 { e *= 0.5 }                                   // 뒤쪽: 거꾸로 넘을 때 비싸다
            if dir != 0, d != 0, (d > 0) == (dir > 0) { e *= 0.75 }  // 진행 방향
            return e
        }
        // 재생 중: 지금 구간과 다음 구간은 재생 디코딩이 맡는다 (미리 채우기로 잡으면 재생이 기다리거나 같은 구간을 두 번 푼다)
        let playOwn: Set<Int> = playingNow ? [center, center + 1] : []
        let order = kf.indices.filter { !openTail($0) && !playOwn.contains($0) && (gops[$0].map { $0.cancelled } ?? true) && (fillTries[$0] ?? 0) < 3 }
            .sorted { eff($0) < eff($1) }
        var missing: [Int: Set<Int>] = [:]
        for (t, tier) in proxy.tiers.enumerated() {
            let per = max(tier.averageBytes(fallback: max(tier.width * tier.height / 8, 1)), 1)
            let cap = (tier.budget + proxy.diskShare(t)) / per * 9 / 10
            var used = 0
            for g in order {
                let (lo, hi) = range(g, kf)
                used += hi - lo
                if used > cap { break }
                if let (ts, at) = filled[g], ts.contains(t), Date().timeIntervalSince(at) < Self.filledGrace { continue }
                if tier.stored(inGOP: g) * 100 < (hi - lo) * 95 { missing[g, default: []].insert(t) }
            }
        }
        guard let t0 = missing.values.compactMap({ $0.min() }).min() else { firstPass = !_indexedSnapshot; return [] }
        firstPass = t0 == 0 || !_indexedSnapshot
        var cand = order.filter { missing[$0]?.contains(t0) ?? false }
        if t0 == 0 {
            func score(_ g: Int) -> Double { let (lo, hi) = range(g, kf); return Double(hi - lo) / (1 + eff(g)) }
            cand.sort { $0 == center || ($1 != center && score($0) > score($1)) }      // 지금 위치의 구간은 길이와 무관하게 먼저
        }
        // 첫 바퀴는 가장 낮은 단계만 (전체를 빨리 덮는다). 그 뒤로는 한 번 디코딩에 빠진 단계를 모두
        return cand.prefix(limit).map { ($0, firstPass ? [0] : missing[$0]!) }
    }

    /// lock 안에서: 미리 채우기 대기열을 (최대 2 구간) 채우고 배정한다. 재생 중에는 하지 않는다.
    private func refill() {
        guard proxy != nil else { return }      // 재생 중에도: 재생 디코딩이 쉬는 동안 채운다 (돌 때는 schedule 이 멈춘다)
        let kf = keyframes
        if focusIdx == nil, let a = focusAt { focusIdx = index(at: a) }
        let k = gopIndex(forFrame: focusIdx ?? lastRequest?.0 ?? 0)
        // 중심 구간이 바뀌었을 때만: 아직 시작하지 않은 미리 채우기는 버리고 지금 위치로 다시 짠다
        // (같은 구간 안의 요청마다 버리고 다시 잡으면 — 재생은 프레임마다 요청한다 — 미리 채우기가 시작도 못 하고 되풀이된다)
        if k != planCenter {
            planCenter = k
            if PTrace.on {
                PTrace.log("plan center=\(k) gops=" + gops.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.background ? "b" : "f")\($0.value.waiting ? "w" : "")\($0.value.cancelled ? "x" : "")\($0.value.done ? "d" : "")\($0.value.engines.isEmpty ? "" : "e")" }.joined(separator: ","))
            }
            for (gk, g) in gops where g.background && g.waiting && !g.cancelled { g.cancelled = true; gops[gk] = nil }
        }
        let queued = gops.values.filter { $0.background && !$0.cancelled && !$0.done }.count
        guard queued < 2 else { return }
        _indexedSnapshot = indexed
        let d = lastRequest?.1 ?? 0
        let planned = fillPlan(k, d, kf, limit: 2 - queued)
        if PTrace.on, !planned.isEmpty {
            PTrace.log("plan center=\(k) playing=\(playingNow) pick=\(planned.map(\.0)) gops=" + gops.sorted { $0.key < $1.key }.prefix(6).map { "\($0.key):\($0.value.background ? "b" : "f")\($0.value.waiting ? "w" : "")\($0.value.cancelled ? "x" : "")\($0.value.done ? "d" : "")" }.joined(separator: ","))
        }
        // 순위는 계획한 순서 그대로 이어 매긴다: 계획마다 0 부터 다시 매기면 먼저 잡혀 기다리던 구간이 새 계획에 끝없이 밀린다
        for (g, mask) in planned {
            planSeq += 1
            touch(g, background: true, rank: planSeq, tiers: mask, kf)
        }
    }

    /// 재생 위치를 알린다 (네이티브: AVPlayer 가 재생하는 동안. 디코딩은 하지 않고 미리 채우기의 중심만 옮긴다)
    func follow(_ idx: Int) {
        lock.lock(); defer { lock.unlock() }
        let moved = focusIdx.map { gopIndex(forFrame: $0) != gopIndex(forFrame: idx) } ?? true
        focusIdx = idx
        if moved { PTrace.log("follow \(idx) gop=\(gopIndex(forFrame: idx))"); refill(); schedule() }
    }

    /// 열자마자 (요청이 없어도) 프록시를 만들고 미리 채우기를 시작한다
    func startFilling() {
        let keyframes = self.keyframes
        lock.lock(); let make = proxy == nil && needsProxy(keyframes); lock.unlock()
        let made = make ? newProxy(keyframes) : nil
        lock.lock(); defer { lock.unlock() }
        if proxy == nil, let made { install(made) }
        refill(); schedule()
    }

    /// idx 가 속한 GOP 디코딩을 시작/유지. dir 쪽 경계가 가까우면 이웃 GOP 도 미리 디코딩.
    /// playing: 재생 중 (미리 채우기를 하지 않는다: 재생 디코딩과 CPU 를 나누지 않게)
    func request(_ idx: Int, dir: Int, playing: Bool = false) {
        let k = gopIndex(forFrame: idx)
        PTrace.log("req \(idx) dir=\(dir) gop=\(k) playing=\(playing)")
        let keyframes = self.keyframes
        // 재생·탐색을 시작하면 바로 : 지나가며 디코딩한 프레임을 모두 넣어 둔다.
        // 프록시(압축 세션)를 만드는 데 약 80ms: 잠금 밖에서 만든다. 잠금 안에서 만들면 그동안 화면 스레드의 lookup 이 기다린다.
        lock.lock(); let makeProxy = proxy == nil && needsProxy(keyframes); lock.unlock()
        let made = makeProxy ? newProxy(keyframes) : nil
        lock.lock(); defer { lock.unlock() }
        if proxy == nil, let made { install(made) }
        playingNow = playing
        proxy?.focus = idx
        // 순서가 우선순위: 지금 볼 구간을 먼저 등록하고(이웃이 먼저 엔진 자리를 차지하지 않게), 이웃은 나중에 등록한 쪽이 먼저 (진행 방향 쪽)
        var want = [k]
        // 스와이프 중(dir ≠ 0)에는 지금 목표가 나오기 전까지 이웃 구간을 디코딩하지 않는다: 이웃이 목표 구간과 하드웨어·CPU 를 나눠 쓰고,
        // 손이 이미 떠난 구간을 계속 푸는 몫이 컸다 (추적: 스와이프 중 프록시에 넣은 프레임의 1/4 이 이웃 구간 화면 쪽 디코딩)
        let targetReady = gops[k]?.frames[idx] != nil || (proxy?.has(idx) ?? false)
        // 손이 디코딩보다 빠르면(잰 스와이프 속도 > 잰 디코딩 속도) 지금 구간에서는 목표를 따라잡지 못한다: 손이 닿을 이웃도 같이 시작한다
        // (동시 디코더 수와 무관하게 총 처리량은 같다 — DecodeThroughputTests — 따라잡지 못할 나머지 대신 손이 닿을 구간 앞부분을 푼다)
        let outrun = dir != 0 && decodeFPS > 0 && scrubFPS > decodeFPS
        let neighbors = dir == 0 || playing || targetReady || outrun
        // 스와이프 속도: 직전 요청과의 프레임 차 ÷ 시간
        let now = ProcessInfo.processInfo.systemUptime
        if let l = lastReq, now > l.at { scrubFPS = Double(abs(idx - l.idx)) / (now - l.at); reqStep = idx - l.idx; reqInterval = now - l.at }
        lastReq = (idx, now)
        // 이웃 GOP 를 언제 준비하나: 지금 속도로 경계에 닿는 시간 ≤ 이웃 구간을 디코딩하는 시간(이 파일에서 잰 속도)이면 지금.
        // 아직 속도를 재지 못했으면(0) 바로 준비한다
        func reachBeforeDecoded(_ g: Int, framesToEdge: Int) -> Bool {
            guard keyframes.indices.contains(g) else { return false }
            if playing { return true }      // 재생: 다음 구간은 지금 구간이 끝나는 대로 바로 (재생에 닿기 전까지 남는 시간은 미리 채우기가 쓴다)
            let (lo, hi) = range(g, keyframes)
            let fps = playing ? 1 / frameDur : scrubFPS
            guard decodeFPS > 0, fps > 0 else { return true }
            return Double(max(framesToEdge, 0)) / fps <= Double(hi - lo) / decodeFPS
        }
        let (curLo, curHi) = range(k, keyframes)
        let next = neighbors && dir >= 0 && k + 1 < keyframes.count && reachBeforeDecoded(k + 1, framesToEdge: curHi - idx)
        // 멈춰 있으면(dir 0) 위치와 무관하게 앞 구간도: 거꾸로 키프레임을 넘을 때가 가장 비싸다 (앞 구간 전체 디코딩)
        let prev = neighbors && dir <= 0 && k > 0 && (dir == 0 || reachBeforeDecoded(k - 1, framesToEdge: idx - curLo))
        if dir <= 0 { if next { want.append(k + 1) }; if prev { want.append(k - 1) } }      // 멈춰 있으면 뒤쪽 먼저 (역방향이 비싸다)
        else { if prev { want.append(k - 1) }; if next { want.append(k + 1) } }
        // 미리 채우는 중인 구간은 (이웃이 되지 않는 한) 그대로 둔다: 배정 규칙(schedule)이 화면 쪽 일을 위해 소프트웨어 엔진에서 내린다
        let bg = gops.filter { $0.value.background && !$0.value.cancelled && !want.contains($0.key) }.map(\.key)
        lastRequest = (idx, dir); focusIdx = idx
        swipingUntil = dir != 0 && !playing ? Date().addingTimeInterval(Self.swipeQuiet) : .distantPast
        if dir != 0, !playing {      // 손이 멈추면 미리 채우기를 다시 연다
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.swipeQuiet + 0.02) { [weak self] in
                guard let self else { return }
                self.lock.lock(); if Date() >= self.swipingUntil { self.refill(); self.schedule() }; self.lock.unlock()
            }
        }
        for (gk, g) in gops where gk != k { g.urgent = false }      // 지금 볼 구간은 하나
        // 지난 요청의 이웃이었다가 이제 미리 채우기 계획에만 든 구간: 미리 채우기로 내린다 (프레임은 프록시로)
        // 더 이상 필요 없는 GOP 의 진행 중 디코딩은 취소 (받은 프레임은 유지, 필요해지면 다시 시작)
        for (gk, g) in gops where !want.contains(gk) && !bg.contains(gk) && !g.done && !g.cancelled {
            g.cancelled = true
        }
        // 시작도 못 하고 취소된 빈 구간은 지운다 (먼 곳을 거듭 오가면 쌓여 배정·버리기가 느려진다)
        for (gk, g) in gops where g.cancelled && g.engines.isEmpty && g.frames.isEmpty && !want.contains(gk) && !bg.contains(gk) { gops[gk] = nil }
        for g in want { touch(g, urgent: g == k, keyframes) }
        lru.removeAll { $0 == k }; lru.append(k)      // 버릴 때는 지금 구간이 가장 최근
        current = k
        refill()
        schedule()      // 모두 등록한 뒤 한 번에 배정 (등록하자마자 배정하면 먼저 등록한 이웃이 자리를 차지한다)
        evict(keep: Set(want))
        // 프록시에만 있는 프레임을 진행 방향으로 미리 풀어 둔다 (화면에 띄울 때 꺼내기만 하게). 멈춰 있으면 양쪽 몇 장.
        if let px = proxy {
            // 다음 요청들이 올 자리를 예측해 미리 푼다: 지금 요청 간격·프레임 차가 이어진다고 보고,
            // 한 장 푸는 시간(잰 값) 동안 올 요청 수만큼 (풀기가 요청보다 느리면 그만큼 앞의 자리부터 겹쳐 둔다)
            let d = px.decodeSeconds
            let count = dir == 0 || reqInterval <= 0 || d <= 0 ? 1 : Int((d / reqInterval).rounded(.up)) + 1
            let step = dir == 0 ? 1 : (reqStep != 0 ? reqStep : dir)
            let ahead = Self.legacyPrefetch ? (dir == 0 ? [1, -1, 2, -2, 3, -3] : (1...10).map { $0 * (dir > 0 ? 1 : -1) } + [-dir])
                : dir == 0 ? [1, -1] : (1...count).map { $0 * step }
            px.prefetch(([0] + ahead).map { idx + $0 }.filter { i in
                i >= 0 && gops[gopIndex(forFrame: i)]?.frames[i] == nil
            })
        }
    }

    /// 잠금 밖에서: 프록시를 만든다 (압축 세션을 단계마다 만드는 데 수십 ms)
    private func newProxy(_ keyframes: [Double]) -> TieredProxy? {
        guard let p = TieredProxy(width: outW, height: outH, source: url) else { return nil }
        p.keyFrames = keyframes.map { frameIndex(round: $0) }
        return p
    }
    /// lock 안에서
    private func install(_ p: TieredProxy) {
        // 기다리던 프레임(지금 보는 위치 근처)이 프록시에 들어오면 화면을 깨운다
        // 프록시가 풀지 못해 버린 프레임 (미리 풀다가): 지금 목표 근처면 다시 요청해 원본에서 디코딩하게 한다
        p.onLost = { [weak self] i in
            guard let self else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                self.lock.lock(); let last = self.lastRequest; self.lock.unlock()
                if let (j, d) = last, abs(j - i) <= 16 { self.request(j, dir: d) }
                self.onFrames?()
            }
        }
        p.onStored = { [weak self, weak p] i in
            guard let self, let p, abs(i - p.focus) <= 1 else { return }
            self.onFrames?()
        }
        // 메모리가 모자라면 프록시를 줄인다 (넘치는 것은 파일로)
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        src.setEventHandler { [weak p, weak src] in
            guard let src else { return }
            p?.shrink(src.data.contains(.critical) ? 0.25 : 0.5)
        }
        src.resume()
        pressure = src
        proxy = p
    }

    private func touch(_ k: Int, urgent: Bool = false, background: Bool = false, rank: Int = 0, tiers: Set<Int>? = nil, _ kf: [Double]) {
        // 프록시에 구간 전체가 있으면 디코딩하지 않는다 (frame() 이 프록시에서 꺼낸다)
        // 재생 중에는 예외: 프록시에서 한 장씩 풀면 매번 늦고(4K 아닌 H.264 30fps 에서도 그려야 할 때의 8할이 늦음) 화질도 압축본이다 → 원본을 하드웨어로
        if !background, !playingNow, gops[k] == nil, let proxy, kf.indices.contains(k), !openTail(k) {
            let (lo, hi) = range(k, kf)
            if proxy.tiers[proxy.tiers.count - 1].covers(lo, hi) { return }      // 맨 위 단계(화면 크기)로 다 있을 때만: 낮은 단계만 있으면 원본을 디코딩한다 (스와이프 대기 화질)
        }
        if !background { lru.removeAll { $0 == k }; lru.append(k) }
        // 끝까지 디코딩했는데 빠진 프레임이 있고 프록시에도 없으면 (미리 채우던 중 넘겨받아 앞부분이 프록시에만 있었는데 프록시가 버린 경우) 다시 디코딩
        if let old = gops[k], old.done, old.partial, kf.indices.contains(k), !openTail(k) {
            let (lo, hi) = range(k, kf)
            if old.frames.count < hi - lo, (lo..<hi).contains(where: { old.frames[$0] == nil && !(proxy?.has($0) ?? false) }) { old.cancelled = true; old.done = false }
        }
        if let old = gops[k], !old.cancelled || old.done {
            if background { old.rank = rank; if old.background { old.tiers = tiers } }
            if !background, old.background {      // 미리 채우던 구간이 지금 볼 구간·이웃이 됐다: 이제부터 프레임도 보관, 기다리던 중이면 바로 배정
                old.background = false
                if !old.waiting { old.partial = true }
                if old.waiting { old.urgent = urgent }
            }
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
        g.background = background
        g.rank = rank
        g.tiers = background ? tiers : nil
        if let old = gops[k] { g.frames = old.frames }      // 취소됐던 GOP: 받아둔 프레임은 이어서 사용
        gops[k] = g
    }

    // MARK: 엔진 자리 (동시 디코딩 상한: 하드웨어 1, 소프트웨어 2)
    // 빠르게 탐색해도 구간마다 디코더를 새로 띄우지 않는다. 자리가 없으면 기다리고, 기다리는 동안 필요 없어진 구간은 시작하지 않는다.
    static let maxSoftware = 2
    /// 멈춰 있을 때 지금 구간을 잠시 멈추고 앞 구간으로 넘어가기 전에 목표 뒤로 받아 둘 프레임 수 (60fps 에서 0.25초: 재생을 시작하면 디코딩이 그 사이에 따라잡는다)
    static let aheadBeforeHold = 15
    private var hwUsable: Bool { !hwBroken && allowHardware }
    /// lock 안에서
    private func free(_ hw: Bool) -> Bool {
        if hw { return hwUsable && hwBusy < maxHardware }
        if native != nil, !hwBroken { return false }      // 네이티브: CPU 디코딩은 하드웨어가 실패했을 때만
        return swBusy < Self.maxSoftware + (retimed ? 1 : 0)      // 보정 파일: 가속 미리 채우기 몫 하나 더
    }      // 보정 파일: 가속 미리 채우기 몫 하나 더
    /// lock 안에서: 자리를 잡고 디코딩 시작
    private func start(_ k: Int, _ g: GOP, hw: Bool) {
        PTrace.log("start gop=\(k) frames=\(String(describing: range(k, keyframes))) bg=\(g.background) hw=\(hw) tiers=\(String(describing: g.tiers))")
        if hw { hwBusy += 1 } else { swBusy += 1 }
        if g.background { bgBusy += 1; g.startedBackground = true }
        g.waiting = false
        g.engines.insert(hw)
        // 전용 스레드: 미리 채우기는 낮은 우선순위로 (화면과 지금 볼 구간이 코어를 먼저 쓰게), 도중에 지금 볼 구간이 되면 디코딩 루프가 올린다
        let t = Thread { [weak self] in self?.decode(k, g, hw: hw) }
        t.qualityOfService = g.background ? .utility : .userInitiated
        t.start()
    }
    /// lock 안에서: 기다리는 구간을 빈 자리에 배정 (지금 볼 구간 먼저, 그다음 최근에 요청된 순)
    /// 지금 보려는 구간은 이 파일에서 더 빠른 엔진으로, 미리 받는 이웃 구간은 남는 엔진으로.
    /// 엔진별 속도는 실제로 디코딩하며 잰다 (4K VP9 은 소프트웨어가, H.264 는 하드웨어가 빨랐음).
    private func schedule() {
        if shut { return }
        let order = gops.filter { $0.value.waiting && !$0.value.cancelled }
            .sorted { a, b in
                if a.value.urgent != b.value.urgent { return a.value.urgent }
                if a.value.background != b.value.background { return !a.value.background }
                if a.value.background { return a.value.rank < b.value.rank }      // 미리 채우는 구간은 계획 순서 (가까운 순, 뒤쪽 우선)
                return (lru.lastIndex(of: a.key) ?? -1) > (lru.lastIndex(of: b.key) ?? -1)
            }
        // 미리 채우기는 남는 시간에만: 지금 볼 구간·이웃을 디코딩하거나 기다리는 동안에는 멈추고 시작하지도 않는다.
        // 엔진 자리가 남아도 CPU 코어를 나눠 쓰므로 (dav1d 등은 한 엔진이 코어를 다 쓴다) 같이 돌리면 지금 볼 구간이 느려진다.
        // 멈춘 구간이 넣은 프레임은 프록시에 남는다.
        let foreground = gops.values.contains { !$0.background && !$0.cancelled && !$0.done && ($0.waiting || !$0.engines.isEmpty) }
        // 하드웨어 엔진은 따로라 미리 채우기가 계속 돈다 (놀리지 않는다). 소프트웨어(CPU)만 화면 쪽 일에 바로 내준다.
        if foreground {
            // 취소하지 않고 멈춘다 (아래 busyFront): 받던 디코더 상태를 두고, 화면 쪽이 끝나면 키프레임부터 다시 풀지 않고 이어서
        }
        let hwFaster = swFPS == 0 || hwFPS >= swFPS
        // CPU 디코딩: 지금 볼 구간이 다 디코딩되기 전에는 다른 구간을 소프트웨어로 같이 돌리지 않는다.
        // 소프트웨어 디코더 하나가 코어를 거의 다 쓰므로 같이 돌리면 지금 볼 구간이 절반 속도가 된다 (하드웨어 엔진은 따로라 괜찮다).
        let cur = gops[current]
        // 지금 볼 구간을 소프트웨어가 디코딩 중이거나 소프트웨어로 갈 차례일 때만 (못 시작하고 남은 구간·하드웨어가 맡은 구간은 막지 않는다)
        // 멈췄거나 거꾸로 가는 중이고 목표 프레임이 이미 나왔으면 막지 않는다: 남은 디코딩은 목표보다 뒤(앞으로 갈 때만 필요한) 프레임이고,
        // 거꾸로 키프레임을 넘으면 앞 구간을 처음부터 끝까지 디코딩해야 해서 늦게 시작할수록 기다림이 길어진다.
        let targetShown = lastRequest.map { r in r.1 <= 0 && cur?.frames[r.0] != nil } ?? false
        // 그리고 앞 구간이 아직이면 지금 구간의 나머지는 잠시 멈춘다 (CPU 를 나눠 쓰면 앞 구간이 절반 속도가 된다).
        // 멈춘 디코더는 자리와 상태를 그대로 두고 기다리므로 앞으로 돌아가도 키프레임부터 다시 디코딩하지 않는다. 앞 구간이 끝나면(schedule) 풀린다.
        let prevG = current > 0 ? gops[current - 1] : nil
        // 멈춰 있을 때(dir 0)는 목표 뒤로 aheadBeforeHold 장을 받아 둔 뒤에 멈춘다: 바로 앞으로 가거나 재생해도 기다리지 않게
        let lead = lastRequest.map { r in r.1 < 0 || cur?.frames[r.0 + Self.aheadBeforeHold] != nil } ?? false
        let swiping = Date() < swipingUntil
        // 거꾸로 스와이프 중 목표가 나왔으면 지금 구간의 나머지(목표 뒤, 다시 볼 일 없는 쪽)는 멈춘다. 손이 멈추면 풀린다
        let hold = targetShown && ((lead && (prevG.map { !$0.done && !$0.cancelled && !$0.background } ?? false))
                                   || (swiping && (lastRequest?.1 ?? 0) < 0))
        for g in gops.values { g.paused = hold && g === cur }
        // 네이티브 (세션 여럿): 화면 쪽 디코딩이 도는 동안 미리 채우기 세션은 잠시 멈춘다 (하드웨어 디코더를 나눠 쓰면 지금 볼 구간이 절반 속도)
        let busyFront = gops.values.contains { !$0.background && !$0.cancelled && !$0.done && !$0.paused && ($0.waiting || !$0.engines.isEmpty) }
        // 디코드 엔진은 하나: 화면 쪽 디코딩이 도는 동안만 미리 채우기를 멈춘다. 스와이프 중이라도 화면 쪽이 쉬면 엔진을 놀리지 않는다
        // 화면 쪽(재생 포함) 디코딩이 도는 동안은 미리 채우기를 멈춰 엔진(하드웨어·CPU)을 모두 넘긴다. 끝나면 이어서 (재생 중 남는 시간을 놀리지 않는다)
        if busyFront { for g in gops.values where g.background { g.paused = true } }
        var bgSoft = gops.values.filter { $0.background && $0.engines.contains(false) && !$0.accel }.count
        var accelBusy = gops.values.filter { $0.accel && !$0.engines.isEmpty }.count
        let curPending = !targetShown && cur.map { c in
            !c.done && !c.cancelled && (c.engines.contains(false) || (c.waiting && !(hwFaster && hwUsable)))
        } ?? false
        for (k, g) in order {
            if g.background {      // 미리 채우기: 하드웨어는 늘, 소프트웨어는 화면 쪽 일이 없을 때 한 구간만
                if busyFront { continue }      // 화면 쪽 디코딩이 엔진을 쓰는 동안은 새로 시작하지 않는다
                // 네이티브 (세션 여럿): 하나는 화면 쪽 몫으로 늘 비워 둔다 (미리 채우는 구간이 끝나기를 기다리지 않게)
                // 엔진은 하나: 실제로 디코딩 중인 하드웨어 세션(멈춰 둔 세션은 빼고)이 없을 때 한 구간
                let activeHW = gops.values.filter { $0.engines.contains(true) && !$0.paused && !$0.done && !$0.cancelled }.count
                let bgHW = maxHardware > 1 ? activeHW == 0 : !(foreground && hwFaster)
                if hwUsable, free(true), bgHW { start(k, g, hw: true) }
                else if retimed, accelBusy == 0, free(false) { g.accel = true; start(k, g, hw: false); accelBusy += 1 }      // 보정 파일: 가속 몫 하나는 늘 (CPU 를 다투지 않는다)
                else if !foreground, bgSoft == 0, free(false) { start(k, g, hw: false); bgSoft += 1 }
                continue
            }
            let swOK = !curPending || k == current
            func usable(_ hw: Bool) -> Bool { free(hw) && (hw || swOK) }
            let first = hwFaster && hwUsable
            if usable(first) { start(k, g, hw: first) }
            else if usable(!first) { start(k, g, hw: !first) }
            if !free(true), !free(false) { break }
        }
    }

    private func evict(keep: Set<Int>) {
        func total() -> Int { gops.values.reduce(0) { $0 + $1.frames.count } }
        var dead: [GOP] = []
        while total() > maxFrames, let victim = lru.first(where: { !keep.contains($0) }) {
            if let g = gops.removeValue(forKey: victim) { g.cancelled = true; dead.append(g) }
            lru.removeAll { $0 == victim }
        }
        // 프레임 수백 장(IOSurface)의 해제는 수십 ms 걸린다: 화면 스레드·잠금 밖에서
        if !dead.isEmpty { DispatchQueue.global(qos: .utility).async { withExtendedLifetime(dead) {} } }
    }

    // MARK: GOP 디코딩 (프로세스 없이 라이브러리로)
    /// 자리는 start() 에서 잡았다. 끝나면 자리를 돌려주고 기다리는 구간을 배정한다.
    private func decode(_ k: Int, _ gop: GOP, hw: Bool) {
        defer {
            lock.lock()
            gop.engines.remove(hw); gop.engines.remove(false)
            PTrace.log("done gop=\(k) bg=\(gop.background) hw=\(hw) cancelled=\(gop.cancelled)")
            if gop.startedBackground { bgBusy -= 1; gop.startedBackground = false }
            if gop.background, gop.done, !gop.cancelled { fillTries[k, default: 0] += 1 }      // 끝까지 디코딩한 시도만 센다 (취소는 세지 않는다)
            if gop.background, gop.done, !gop.cancelled { filled[k] = ((filled[k]?.0 ?? []).union(gop.tiers ?? Set(0..<(proxy?.tiers.count ?? 1))), Date()) }
            if gop.background, gops[k] === gop { gops[k] = nil }      // 프레임은 프록시에만 있다: 다음에 필요하면 프록시에서, 프록시가 버렸으면 다시 디코딩
            refill()
            schedule()
            lock.unlock()
        }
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
        let fresh: HWVideoReader? = pooled != nil ? nil : native.map { t in (try? NativePacketSource(t)).flatMap { try? HWVideoReader(source: $0, maxWidth: Self.maxWidth) } }
            ?? (try? HWVideoReader(url: url, maxWidth: Self.maxWidth))
        guard let reader = pooled ?? fresh else {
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
            holdIfPaused(gop)
            lock.lock(); let c = gop.cancelled || gop.done; lock.unlock()
            if c { return false }
            // 다음 키프레임 뒤로 몇 패킷 더: 열린 GOP 에서 앞 구간에 보이는 프레임이 뒤늦게 디코딩되는 경우 대비
            if t >= next - 0.0005 { beyond += 1; if beyond > 8 { return false } }
            return true
        }) { [weak self] t, pb in
            guard let self else { return }
            let idx = self.frameIndex(round: t)
            guard idx >= lo, idx < hi else { return }
            if abs(self.time(of: idx) - t) > self.frameDur * 0.5 { return }      // 아직 색인되지 않은 프레임·편집 목록 밖 프레임
            self.lock.lock()
            let px = !gop.cancelled ? self.proxy : nil      // 취소된 구간은 넣지 않는다 (색인이 바뀌었을 수 있다)
            let pgen = px?.currentGeneration, mask = gop.background ? gop.tiers : self.foregroundTiers
            if !gop.cancelled, gop.frames[idx] == nil {
                if !gop.background { gop.frames[idx] = pb; if let r = self.lastRequest?.0, idx == r || idx == r + Self.aheadBeforeHold { self.schedule() } }
                got += 1
            }
            let n = got
            self.lock.unlock()
            if n % 6 == 0 { self.onFrames?() }
            px?.add(idx, pb, generation: pgen, tiers: mask)
            if PTrace.on, px != nil { PTrace.log("add \(idx) gop=\(k) tiers=\(String(describing: mask)) bg=\(gop.background) hw=1") }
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

    /// 멈춘 구간이면 풀리거나 취소될 때까지 기다린다 (디코딩 스레드에서, 잠금 밖)
    private func holdIfPaused(_ gop: GOP) {
        while true {
            lock.lock(); let p = gop.paused && !gop.cancelled && !gop.done; lock.unlock()
            if !p { return }
            usleep(5_000)
        }
    }

    private func decodeSoftware(_ k: Int, _ gop: GOP) {
        let keyframes = self.keyframes, count = frameCount, tail = openTail(k)
        guard keyframes.indices.contains(k) else { return }
        let start = keyframes[k]
        let lo = frameIndex(round: start)
        let hi = k + 1 < keyframes.count ? frameIndex(round: keyframes[k + 1]) : count      // [lo, hi)
        // 시간표 보정 파일의 미리 채우기는 FFmpeg 의 VideoToolbox 가속 (CPU 를 거의 안 쓴다: 화면 쪽 디코딩과 같이 돌린다).
        // 화면 쪽은 소프트웨어 (실측 4K H.264: 소프트웨어 233fps·CPU 10코어, 가속 61fps·CPU 1코어 미만)
        // 미리 채우기는 전용 리더 (디코딩 스레드를 코어의 5할로: CPU 를 다 쓰지 않게)
        lock.lock(); let fill = gop.background, accel = gop.accel
        let pooled = accel ? takeFresh(&accelIdle) { $0.source.preciseSeek } : fill ? takeFresh(&bgIdle) { $0.source.preciseSeek } : takeFresh(&idle) { $0.source.preciseSeek }
        let cancelled = gop.cancelled; lock.unlock()
        defer { if let pooled { recycle(pooled, fill: fill, accel: accel) } }
        if cancelled { return }
        let fresh = pooled == nil ? try? SoftwareVideoReader(url: url, maxWidth: Self.maxWidth, threads: fill ? Self.fillThreads : 0, hardware: accel) : nil
        guard let reader = pooled ?? fresh else { return }
        defer { if let fresh { recycle(fresh, fill: fill, accel: accel) } }
        var n = 0
        var wasBackground = gop.background
        reader.decode(from: start) { t, f in
            holdIfPaused(gop)
            let idx = frameIndex(round: t)
            if idx >= hi { return false }
            if tail, t > time(of: count - 1) + frameDur * 0.5 { return false }      // 아직 색인되지 않은 프레임
            lock.lock()
            let c = gop.cancelled || gop.done, bg = gop.background
            let px = !gop.cancelled ? proxy : nil      // 취소된 구간은 넣지 않는다 (색인이 바뀌었을 수 있다)
            if bg != wasBackground { wasBackground = bg; pthread_set_qos_class_self_np(bg ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0) }      // 미리 채우던 구간이 지금 볼 구간이 됐다
            let pgen = px?.currentGeneration
            let mask = gop.tiers, fgTiers = foregroundTiers
            let have = bg ? (px?.contains(idx, tiers: mask) ?? true) : gop.frames[idx] != nil
            lock.unlock()
            // 이미 디코딩한 프레임은 취소됐더라도 저장한다 (빠른 탐색에서는 키프레임 한 장이 나오기 전에 목표가 다음 구간으로 넘어가곤 한다)
            if idx >= lo, !have, let pb = reader.image(f) {
                lock.lock()
                if !gop.background { gop.frames[idx] = pb; if let r = lastRequest?.0, idx == r || idx == r + Self.aheadBeforeHold { schedule() } }      // 목표가 나왔다: 앞 구간을 바로 시작할 수 있다
                lock.unlock()
                n += 1; if n == 1 || n % 6 == 0 || c { onFrames?() }      // 첫 프레임은 바로 알린다
                px?.add(idx, pb, generation: pgen, tiers: bg ? mask : fgTiers)
                if PTrace.on, px != nil { PTrace.log("add \(idx) gop=\(k) tiers=\(String(describing: (bg ? mask : fgTiers))) bg=\(bg) hw=0") }
                if bg, let px { while px.backlogged, !gop.cancelled { usleep(2_000) } }      // 압축이 밀리면 기다린다 (버리지 않게)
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

    private func recycle(_ r: SoftwareVideoReader, fill: Bool = false, accel: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if accel { if accelIdle.isEmpty { accelIdle.append(r) } }
        else if fill { if bgIdle.isEmpty { bgIdle.append(r) } }
        else if idle.count < 3 { idle.append(r) }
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

/// os_unfair_lock: 기다리는 스레드의 우선순위를 쥔 스레드에 넘긴다. 같은 스레드에서 풀어야 하고 재진입하면 멈춘다 (NSLock 과 같은 쓰임).
final class UnfairLock: @unchecked Sendable {
    private let p: UnsafeMutablePointer<os_unfair_lock>
    init() { p = .allocate(capacity: 1); p.initialize(to: os_unfair_lock()) }
    deinit { p.deinitialize(count: 1); p.deallocate() }
    @inline(__always) func lock() { os_unfair_lock_lock(p) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(p) }
}
