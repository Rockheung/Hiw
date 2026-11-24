import AVFoundation
import AppKit

/// AVFoundation 이 디코딩하지 못하는 영상(AV1 등)용 소프트웨어 프레임 소스.
/// ffmpeg(libdav1d 등)로 GOP 를 디코딩해 프레임 캐시에 넣는다. 프레임 번호 = origin + idx * frameDur 격자.
final class SoftFrameSource: @unchecked Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    let url: URL
    let ffmpegPath: String
    let outW: Int, outH: Int      // 표시(회전 반영) 해상도 — 최대 1600 폭으로 축소
    let frameDur: Double
    let origin: Double
    let duration: Double
    let keyframes: [Double]
    var onFrames: (() -> Void)?

    private final class GOP {
        var frames: [Int: CVPixelBuffer] = [:]
        var proc: Process?
        var cancelled = false
        var done = false          // 끝까지 디코딩 완료
    }
    private let lock = NSLock()
    private var gops: [Int: GOP] = [:]
    private var lru: [Int] = []
    private let maxFrames = 200

    private init(url: URL, ffmpegPath: String, outW: Int, outH: Int, frameDur: Double, origin: Double, duration: Double, keyframes: [Double]) {
        self.url = url; self.ffmpegPath = ffmpegPath; self.outW = outW; self.outH = outH
        self.frameDur = frameDur; self.origin = origin; self.duration = duration; self.keyframes = keyframes
    }

    // MARK: 준비 (ffprobe)
    static func make(url: URL) async throws -> SoftFrameSource {
        try await Task.detached { () -> SoftFrameSource in
            guard let ffmpeg = Converter.ffmpeg, let ffprobe = Converter.ffprobe else {
                throw Failure(errorDescription: "ffmpeg 가 없습니다 (brew install ffmpeg)")
            }
            let (rc, data, _) = try Converter.run(ffprobe, ["-v", "error", "-select_streams", "v:0",
                "-show_entries", "stream=width,height,r_frame_rate:stream_side_data=rotation:format=duration", "-of", "json", url.path])
            guard rc == 0, let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let st = (j["streams"] as? [[String: Any]])?.first,
                  let w = st["width"] as? Int, let h = st["height"] as? Int else { throw Failure(errorDescription: "ffprobe 실패") }
            var fps = 30.0
            if let r = st["r_frame_rate"] as? String, case let p = r.split(separator: "/"), p.count == 2,
               let n = Double(p[0]), let d = Double(p[1]), d > 0, n > 0 { fps = n / d }
            let rot = ((st["side_data_list"] as? [[String: Any]])?.compactMap { $0["rotation"] as? Double }.first) ?? 0
            let swapped = Int(abs(rot)) % 180 == 90
            let dw = swapped ? h : w, dh = swapped ? w : h
            let ow = min(1600, dw) & ~1
            let oh = Int((Double(dh) * Double(ow) / Double(dw)).rounded()) & ~1
            let duration = Double(((j["format"] as? [String: Any])?["duration"] as? String) ?? "") ?? 0
            // 키프레임: 패킷 플래그만 읽으므로 디코딩 없이 빠르다.
            let (rc2, kd, _) = try Converter.run(ffprobe, ["-v", "error", "-select_streams", "v:0",
                "-show_entries", "packet=pts_time,flags", "-of", "csv=p=0", url.path])
            guard rc2 == 0 else { throw Failure(errorDescription: "키프레임 목록을 읽지 못했습니다") }
            var kfs: [Double] = []
            for line in String(data: kd, encoding: .utf8)?.split(separator: "\n") ?? [] {
                let f = line.split(separator: ",")
                if f.count >= 2, f[1].contains("K"), let t = Double(f[0]), t.isFinite { kfs.append(t) }
            }
            kfs.sort()
            guard !kfs.isEmpty else { throw Failure(errorDescription: "키프레임이 없습니다") }
            let fd = 1.0 / fps
            return SoftFrameSource(url: url, ffmpegPath: ffmpeg, outW: ow, outH: oh, frameDur: fd,
                                   origin: kfs[0].truncatingRemainder(dividingBy: fd), duration: duration, keyframes: kfs)
        }.value
    }

    // MARK: 프레임 격자
    var frameCount: Int { max(1, Int(((duration - origin) / frameDur + 1e-6).rounded(.down))) }
    func time(of idx: Int) -> Double { origin + Double(idx) * frameDur }
    func index(at t: Double) -> Int { Int(((t - origin) / frameDur + 1e-6).rounded(.down)) }
    private func frameIndex(round t: Double) -> Int { Int(((t - origin) / frameDur).rounded()) }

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
        let lo = max(0, frameIndex(round: keyframes[k]))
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
        let margin = 45 * frameDur
        if dir > 0, k + 1 < keyframes.count, time(of: idx) + margin >= keyframes[k + 1] { want.append(k + 1) }
        if dir < 0, k > 0, time(of: idx) - margin <= keyframes[k] { want.append(k - 1) }
        want.append(k)
        // 더 이상 필요 없는 GOP 의 진행 중 디코딩은 취소 (받은 프레임은 유지, 필요해지면 다시 시작)
        for (gk, g) in gops where !want.contains(gk) && !g.done && !g.cancelled {
            g.cancelled = true
            if g.proc?.isRunning == true { g.proc?.terminate() }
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
            if let g = gops[victim] { g.cancelled = true; if g.proc?.isRunning == true { g.proc?.terminate() } }
            gops[victim] = nil
            lru.removeAll { $0 == victim }
        }
    }

    // MARK: GOP 디코딩 (ffmpeg → raw NV12 → CVPixelBuffer)
    private func decode(_ k: Int, _ gop: GOP) {
        let start = keyframes[k]
        let end = k + 1 < keyframes.count ? keyframes[k + 1] : duration
        let lo = frameIndex(round: start), hi = frameIndex(round: end)      // [lo, hi)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpegPath)
        p.arguments = ["-nostdin", "-v", "error", "-ss", String(format: "%.6f", start), "-i", url.path,
                       "-map", "0:v:0", "-an", "-t", String(format: "%.6f", max(end - start - 0.25 * frameDur, frameDur)),
                       "-vf", "scale=\(outW):\(outH):flags=fast_bilinear", "-pix_fmt", "nv12", "-f", "rawvideo", "pipe:1"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        lock.lock(); gop.proc = p; let cancelled = gop.cancelled; lock.unlock()
        if cancelled { return }
        guard (try? p.run()) != nil else { return }
        let frameBytes = outW * outH * 3 / 2
        var buf = Data(); var idx = lo; var n = 0
        let fh = out.fileHandleForReading
        while true {
            lock.lock(); let c = gop.cancelled; lock.unlock()
            if c { break }
            guard let chunk = try? fh.read(upToCount: frameBytes), !chunk.isEmpty else { break }
            buf.append(chunk)
            while buf.count >= frameBytes {
                let fdata = buf.prefix(frameBytes)
                buf = Data(buf.dropFirst(frameBytes))
                if idx < hi, let pb = makeBuffer(fdata) {
                    lock.lock(); gop.frames[idx] = pb; lock.unlock()
                    n += 1; if n % 6 == 0 { onFrames?() }
                }
                idx += 1
            }
        }
        if p.isRunning { p.terminate() }
        lock.lock(); if !gop.cancelled { gop.done = true }; lock.unlock()
        onFrames?()
    }

    private func makeBuffer(_ d: Data) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, outW, outH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        d.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self).baseAddress!
            for plane in 0..<2 {
                let h = plane == 0 ? outH : outH / 2
                let dst = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                let srcBase = src + (plane == 0 ? 0 : outW * outH)
                for y in 0..<h { memcpy(dst + y * stride, srcBase + y * outW, outW) }
            }
        }
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return pb
    }

    // MARK: 키프레임 썸네일 (동시 실행 2개로 제한)
    private static let gate = Gate(limit: 2)
    func thumbnail(at t: Double, width: Int = 320) async -> NSImage? {
        let k = ThumbCache.shared.key(url, "soft\(Int((t * 1000).rounded()))/\(width)")
        if let i = ThumbCache.shared.get(k) { return i }
        await Self.gate.enter(); defer { Task { await Self.gate.leave() } }
        let data: Data? = await Task.detached { [ffmpegPath, url] () -> Data? in
            guard let (rc, d, _) = try? Converter.run(ffmpegPath, ["-nostdin", "-v", "error", "-ss", String(format: "%.6f", t), "-i", url.path,
                "-map", "0:v:0", "-an", "-frames:v", "1", "-vf", "scale=\(width):-2", "-f", "image2pipe", "-c:v", "mjpeg", "pipe:1"]), rc == 0, !d.isEmpty
            else { return nil }
            return d
        }.value
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return ThumbCache.shared.put(k, cg: cg)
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
