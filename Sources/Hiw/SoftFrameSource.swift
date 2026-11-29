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
    let duration: Double
    let keyframes: [Double]
    let pts: [Double]             // 모든 프레임의 표시 시각 (정렬) — 가변 프레임률도 정확
    let startTime: Double         // 컨테이너 start_time
    var onFrames: (() -> Void)?

    private final class GOP {
        var frames: [Int: CVPixelBuffer] = [:]
        var cancelled = false
        var done = false          // 끝까지 디코딩 완료
    }
    private let lock = NSLock()
    private var gops: [Int: GOP] = [:]
    private var lru: [Int] = []
    private var idle: [FFVideoReader] = []      // 열어 둔 파일/디코더 재사용
    private let maxFrames = 200
    static let maxWidth = 1600

    private init(url: URL, outW: Int, outH: Int, frameDur: Double, duration: Double, keyframes: [Double], pts: [Double], startTime: Double) {
        self.url = url; self.outW = outW; self.outH = outH
        self.frameDur = frameDur; self.duration = duration; self.keyframes = keyframes; self.pts = pts; self.startTime = startTime
    }

    // MARK: 준비 (패킷만 훑어 프레임 시각·키프레임 수집 — 디코딩 없음)
    static func make(url: URL) async throws -> SoftFrameSource {
        try await Task.detached { () -> SoftFrameSource in
            let reader = try FFVideoReader(url: url, maxWidth: maxWidth)
            let input = reader.input, v = reader.decoder.index, tb = input.timeBase(v)
            var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
            defer { av_packet_free(&packet) }
            var kfs: [Double] = [], all: [Double] = []
            while av_read_frame(input.fmt, packet) >= 0 {
                if packet!.pointee.stream_index == Int32(v), packet!.pointee.pts != hiw_NOPTS {
                    let t = Double(packet!.pointee.pts) * tb
                    all.append(t)
                    if packet!.pointee.flags & AV_PKT_FLAG_KEY != 0 { kfs.append(t) }
                }
                av_packet_unref(packet)
            }
            all.sort(); kfs.sort()
            guard !kfs.isEmpty, !all.isEmpty else { throw Failure(errorDescription: "키프레임이 없습니다") }
            var pts: [Double] = []
            for t in all where pts.isEmpty || t - pts[pts.count - 1] > 1e-6 { pts.append(t) }
            var gaps: [Double] = []
            for i in 1..<max(pts.count, 1) where i < pts.count { gaps.append(pts[i] - pts[i - 1]) }
            let fd = gaps.isEmpty ? 1.0 / 30 : gaps.sorted()[gaps.count / 2]
            // 길이 정보가 없는 파일(녹화 직후 webm 등)은 마지막 프레임 시각으로 대신한다.
            let duration = max(input.duration, pts[pts.count - 1] + fd)
            let s = SoftFrameSource(url: url, outW: reader.scaler.displayWidth, outH: reader.scaler.displayHeight, frameDur: fd,
                                    duration: duration, keyframes: kfs, pts: pts, startTime: input.startTime)
            s.idle = [reader]
            return s
        }.value
    }

    // MARK: 프레임 격자 (pts 배열 기반)
    var frameCount: Int { pts.count }
    func time(of idx: Int) -> Double { pts[min(max(idx, 0), pts.count - 1)] }
    /// t 이하(1e-4 허용)의 마지막 프레임 번호. t 가 첫 프레임 이전이면 -1.
    func index(at t: Double) -> Int {
        var lo = 0, hi = pts.count
        while lo < hi { let m = (lo + hi) / 2; if pts[m] <= t + 1e-4 { lo = m + 1 } else { hi = m } }
        return lo - 1
    }
    /// t 에 가장 가까운 프레임 번호
    func frameIndex(round t: Double) -> Int {
        let i = index(at: t)
        if i + 1 < pts.count, abs(pts[i + 1] - t) < abs(t - pts[max(i, 0)]) { return i + 1 }
        return max(i, 0)
    }

    private func gopIndex(forFrame idx: Int) -> Int {
        let t = time(of: idx) + 0.0005
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m] <= t { lo = m + 1 } else { hi = m } }
        return max(lo - 1, 0)
    }

    func frame(_ idx: Int) -> CVPixelBuffer? {
        let k = gopIndex(forFrame: idx)
        lock.lock(); defer { lock.unlock() }
        return gops[k]?.frames[idx]
    }

    /// idx 이하에서 같은 GOP 안에 이미 디코딩된 가장 가까운 프레임 (목표 프레임이 아직 없을 때의 대체 표시용)
    func nearest(atOrBefore idx: Int) -> (Int, CVPixelBuffer)? {
        let k = gopIndex(forFrame: idx)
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
        for g in want { touch(g) }
        evict(keep: Set(want))
    }

    private func touch(_ k: Int) {
        lru.removeAll { $0 == k }; lru.append(k)
        if let old = gops[k], !old.cancelled || old.done { return }
        let g = GOP()
        if let old = gops[k] { g.frames = old.frames }      // 취소됐던 GOP: 받아둔 프레임은 이어서 사용
        gops[k] = g
        Task.detached(priority: .userInitiated) { [weak self] in self?.decode(k, g) }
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
    private func decode(_ k: Int, _ gop: GOP) {
        let start = keyframes[k]
        let lo = frameIndex(round: start)
        let hi = k + 1 < keyframes.count ? frameIndex(round: keyframes[k + 1]) : pts.count      // [lo, hi)
        lock.lock(); let pooled = idle.popLast(); let cancelled = gop.cancelled; lock.unlock()
        defer { if let pooled { recycle(pooled) } }
        if cancelled { return }
        let fresh = pooled == nil ? try? FFVideoReader(url: url, maxWidth: Self.maxWidth) : nil
        guard let reader = pooled ?? fresh else { return }
        defer { if let fresh { recycle(fresh) } }
        var n = 0
        reader.decode(from: start) { t, f in
            let idx = frameIndex(round: t)
            if idx >= hi { return false }
            lock.lock(); let c = gop.cancelled; let have = gop.frames[idx] != nil; lock.unlock()
            if c { return false }
            if idx >= lo, !have, let pb = reader.scaler.convert(f) {
                lock.lock(); gop.frames[idx] = pb; lock.unlock()
                n += 1; if n % 6 == 0 { onFrames?() }
            }
            return true
        }
        lock.lock(); if !gop.cancelled { gop.done = true }; lock.unlock()
        onFrames?()
    }

    private func recycle(_ r: FFVideoReader) {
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
            guard let r = try? FFVideoReader(url: url, maxWidth: width), let pb = r.frame(at: t) else { return nil }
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

    // MARK: 소리·시계용 오디오 추출 (AVFoundation 이 컨테이너를 못 여는 파일용)
    /// 오디오를 ALAC(무손실) m4a 로 뽑는다. 오디오가 없으면 같은 길이의 무음 파일. 결과는 캐시된다.
    static func extractAudio(url: URL, duration: Double) async -> URL? {
        guard let ffmpeg = Converter.ffmpeg else { return nil }
        return await Task.detached { () -> URL? in
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Hiw/audio")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = dir.appendingPathComponent(ThumbCache.shared.key(url, "audio") + ".m4a")
            if FileManager.default.fileExists(atPath: out.path) { return out }
            let tmp = dir.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: tmp) }
            func ok() -> Bool { ((try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0) > 1024 }
            if let (rc, _, _) = try? Converter.run(ffmpeg, ["-nostdin", "-v", "error", "-y", "-i", url.path, "-map", "0:a:0", "-vn", "-c:a", "alac", tmp.path]),
               rc == 0, ok() { try? FileManager.default.moveItem(at: tmp, to: out); return out }
            try? FileManager.default.removeItem(at: tmp)
            if let (rc, _, _) = try? Converter.run(ffmpeg, ["-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo",
                                                           "-t", String(format: "%.3f", duration + 1), "-c:a", "alac", tmp.path]),
               rc == 0, ok() { try? FileManager.default.moveItem(at: tmp, to: out); return out }
            return nil
        }.value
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
