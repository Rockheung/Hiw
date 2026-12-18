import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 인트라 프록시 (편집기의 프록시·최적화 미디어와 같은 생각): 디코딩한 프레임을 한 장씩 따로 풀 수 있는 형식(ProRes 또는 JPEG)으로 압축해 메모리에 둔다.
/// 키프레임 간격이 긴 영상은 역방향으로 키프레임을 넘을 때 앞 구간 전체를 다시 디코딩해야 하는데, 프록시에 있는 프레임은 한 장만 풀면 된다.
/// 압축·해제는 VideoToolbox (Apple Silicon 에서는 하드웨어). 프레임 번호로 찾고, 용량을 넘으면 지금 보는 위치에서 먼 것부터 버린다.
final class IntraProxy: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [Int: CMSampleBuffer] = [:]
    private var pending: Set<Int> = []
    private var bytes = 0
    private(set) var budget: Int
    private var _focus = 0
    /// 버릴 때의 기준 위치 (지금 보는 프레임)
    var focus: Int {
        get { lock.lock(); defer { lock.unlock() }; return _focus }
        set { lock.lock(); _focus = newValue; lock.unlock() }
    }
    /// 버릴 때마다 늘어난다: 그 전에 맡긴 압축 결과는 받지 않는다 (색인이 바뀌어 프레임 번호가 달라졌을 수 있다)
    private var generation = 0
    /// 한 장이 들어갈 때마다 (VideoToolbox 스레드). 그 프레임을 기다리던 화면을 깨운다.
    var onStored: ((Int) -> Void)?
    /// 풀지 못해 버렸을 때 (어느 스레드에서나). 원본을 다시 디코딩하게 한다.
    var onLost: ((Int) -> Void)?
    private var encoder: VTCompressionSession?
    private let encodeQueue = DispatchQueue(label: "hiw.proxy.encode", qos: .utility)
    /// 압축을 기다리는 장 수 상한: 넘치면 새 프레임은 받지 않는다 (디코딩이 압축보다 빠를 때 원본 프레임이 쌓이지 않게)
    static let maxPending = 48
    private var decoder: VTDecompressionSession?
    private var decoderFormat: CMFormatDescription?
    private let decodeLock = NSLock()
    private var colors: [String: Any]?           // 원본 프레임의 색 정보 (해제한 프레임에 다시 붙인다)

    /// 메모리 용량: 실제 메모리의 1/16, 256MB~1GB
    static var defaultBudget: Int {
        let m = Int(ProcessInfo.processInfo.physicalMemory / 16)
        return min(max(m, 256 << 20), 1 << 30)
    }

    enum Codec: String, CaseIterable { case prores, jpeg }
    /// 압축 형식: ProRes 하드웨어(압축·해제 모두)가 있으면 ProRes 422 LT (편집기의 프록시 관례), 없으면 JPEG (모든 Apple Silicon 에 하드웨어).
    let codec: Codec
    /// 표시용 이름 (상단 칩)
    var codecLabel: String { codec == .prores ? "prores lt" : "jpeg" }

    /// prefer: 시험용으로 형식을 정한다 (없으면 하드웨어 유무로). HIW_PROXY_CODEC=jpeg|prores 로도 정할 수 있다.
    init?(width: Int, height: Int, budget: Int = IntraProxy.defaultBudget, prefer: Codec? = nil) {
        self.budget = budget
        let src: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height]
        func make(_ type: CMVideoCodecType, hardware: Bool) -> VTCompressionSession? {
            var s: VTCompressionSession?
            let spec: [String: Any]? = hardware ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] : nil
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                             encoderSpecification: spec as CFDictionary?, imageBufferAttributes: src as CFDictionary,
                                             compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr else { return nil }
            return s
        }
        let want = prefer ?? Codec(rawValue: ProcessInfo.processInfo.environment["HIW_PROXY_CODEC"] ?? "")
        let proresType = kCMVideoCodecType_AppleProRes422LT
        var chosen: (Codec, VTCompressionSession)?
        if want != .jpeg, VTIsHardwareDecodeSupported(proresType), let s = make(proresType, hardware: want != .prores) { chosen = (.prores, s) }
        if chosen == nil, want != .prores, let s = make(kCMVideoCodecType_JPEG, hardware: false) {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: 0.8 as CFNumber)
            chosen = (.jpeg, s)
        }
        guard let (c, s) = chosen else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        codec = c
        encoder = s
    }
    deinit {
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return store.count }
    var usedBytes: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    /// 한 장의 평균 크기 (아직 없으면 추정)
    func averageBytes(fallback: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return store.isEmpty ? fallback : max(bytes / store.count, 1)
    }
    /// 들어 있거나 압축 중인가 (다시 맡기지 않으려고)
    func contains(_ idx: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return store[idx] != nil || pending.contains(idx) }
    /// 압축이 끝나 바로 꺼낼 수 있는가
    func has(_ idx: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return store[idx] != nil }
    /// [lo, hi) 의 모든 프레임을 바로 꺼낼 수 있는가 (압축 중인 것은 없는 것으로 친다: 실패하면 원본을 다시 디코딩해야 하므로)
    func covers(_ lo: Int, _ hi: Int) -> Bool {
        guard hi > lo else { return false }
        lock.lock(); defer { lock.unlock() }
        for i in lo..<hi where store[i] == nil { return false }
        return true
    }

    /// 지금 세대. 프레임 번호를 정할 때 함께 읽어 add 에 넘기면, 그 사이에 버려졌을 때(색인 변경) 받지 않는다.
    var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }
    private var inFlight = 0      // 압축 맡기기를 기다리며 원본을 붙잡고 있는 장 수 (세대와 무관하게 실제 보유량)

    /// 압축해 넣는다 (비동기). 이미 있으면 무시. generation: 프레임 번호를 정할 때 읽은 세대 (다르면 무시)
    func add(_ idx: Int, _ pb: CVPixelBuffer, generation gen0: Int? = nil) {
        lock.lock()
        if let gen0, gen0 != generation { lock.unlock(); return }
        if store[idx] != nil || pending.contains(idx) || inFlight >= Self.maxPending { lock.unlock(); return }
        pending.insert(idx)
        inFlight += 1
        if colors == nil { colors = CVBufferCopyAttachments(pb, .shouldPropagate) as? [String: Any] }
        let gen = generation
        lock.unlock()
        // 디코딩 스레드를 붙잡지 않게 압축 맡기기는 따로 (VideoToolbox 가 바쁘면 맡기는 호출이 기다린다)
        encodeQueue.async { [weak self] in self?.encode(idx, pb, gen) }
    }

    private func encode(_ idx: Int, _ pb: CVPixelBuffer, _ gen: Int) {
        defer { lock.lock(); inFlight -= 1; lock.unlock() }
        lock.lock(); let stale = gen != generation; lock.unlock()
        guard !stale, let encoder else { lock.lock(); if gen == generation { pending.remove(idx) }; lock.unlock(); return }
        let rc = VTCompressionSessionEncodeFrame(encoder, imageBuffer: pb, presentationTimeStamp: CMTime(value: Int64(idx), timescale: 1),
                                                 duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.lock.lock()
            if gen == self.generation { self.pending.remove(idx) }
            guard gen == self.generation, status == noErr, let sample, self.store[idx] == nil else { self.lock.unlock(); return }
            if self.store.isEmpty, let fmt = CMSampleBufferGetFormatDescription(sample) {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self else { return }
                    self.decodeLock.lock(); _ = self.session(for: fmt); self.decodeLock.unlock()
                }
            }
            self.store[idx] = sample
            self.bytes += CMSampleBufferGetTotalSampleSize(sample)
            if self.bytes > self.budget { self.evict() }
            let notify = self.onStored
            self.lock.unlock()
            notify?(idx)
        }
        if rc != noErr { lock.lock(); if gen == generation { pending.remove(idx) }; lock.unlock() }
    }

    private var _keyFrames: [Int] = []
    /// 키프레임의 프레임 번호 (정렬). 버릴 순서를 정하는 데 쓴다.
    var keyFrames: [Int] {
        get { lock.lock(); defer { lock.unlock() }; return _keyFrames }
        set { lock.lock(); _keyFrames = newValue; lock.unlock() }
    }

    /// 원본에서 다시 디코딩하는 비용 (프레임 수): 자기 구간의 키프레임부터 이 프레임까지. 클수록 오래 걸리므로 오래 남긴다.
    static func decodeCost(_ i: Int, keys: [Int]) -> Int {
        guard !keys.isEmpty else { return 0 }
        var lo = 0, hi = keys.count
        while lo < hi { let m = (lo + hi) / 2; if keys[m] <= i { lo = m + 1 } else { hi = m } }
        return lo > 0 ? i - keys[lo - 1] : i
    }

    /// 프레임이 속한 구간 번호 (키프레임 기준)
    static func gop(_ i: Int, keys: [Int]) -> Int {
        var lo = 0, hi = keys.count
        while lo < hi { let m = (lo + hi) / 2; if keys[m] <= i { lo = m + 1 } else { hi = m } }
        return lo - 1
    }

    /// lock 안에서: 용량의 90% 까지 버린다. 남기는 순서:
    /// 1. 지금 위치(재생·보는 프레임)에 가까운 순 — 몇 구간 떨어졌는가로 잰다 (프레임 단위로 재면 2 가 쓰일 일이 없다)
    /// 2. 같은 거리 안에서는 다시 디코딩하는 비용이 큰 순 (자기 구간 키프레임에서 먼 순: 역방향으로 넘을 때 가장 오래 걸린다)
    private func evict() {
        let keys = _keyFrames, fg = Self.gop(_focus, keys: keys)
        // 버릴 순서: 먼 구간부터, 같은 구간에서는 키프레임에 가까운(싼) 것부터
        // 키프레임을 아직 모르면 프레임 거리로
        let f = _focus
        let order = store.keys.map { i in (i, keys.isEmpty ? abs(i - f) : abs(Self.gop(i, keys: keys) - fg), Self.decodeCost(i, keys: keys)) }
            .sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.2 < b.2 }
        for (k, _, _) in order {
            if bytes <= budget * 9 / 10 { break }
            if let s = store.removeValue(forKey: k) { bytes -= CMSampleBufferGetTotalSampleSize(s) }
        }
    }

    /// 버리고 다시 (색인이 바뀌어 프레임 번호가 달라졌을 때)
    /// 압축 중인 것도 버린다 (generation 으로 결과를 받지 않는다)
    func removeAll() { lock.lock(); store.removeAll(); pending.removeAll(); bytes = 0; generation += 1; ready.removeAll(); readyOrder.removeAll(); prefetchList.removeAll(); lock.unlock() }
    func remove(_ lo: Int, _ hi: Int) {
        lock.lock(); defer { lock.unlock() }
        for k in store.keys where k >= lo && k < hi { if let s = store.removeValue(forKey: k) { bytes -= CMSampleBufferGetTotalSampleSize(s) } }
        pending.removeAll()
        generation += 1
        ready.removeAll(); readyOrder.removeAll(); prefetchList.removeAll()
    }

    // MARK: 미리 풀기 — 화면에 띄울 때는 꺼내기만 하게 (메인 스레드에서 풀지 않게)
    private var ready: [Int: CVPixelBuffer] = [:]      // 미리 푼 프레임 (lock)
    private var readyOrder: [Int] = []
    private var prefetchList: [Int] = []                // 지금 풀어 둘 목록 (lock, 새 요청이 바꾼다)
    private var prefetching = false
    private let prefetchQueue = DispatchQueue(label: "hiw.proxy.prefetch", qos: .userInitiated)
    /// 미리 푼 프레임을 둘 장 수: 약 96MB
    private var _readyCap = 8

    /// 이 프레임들을 (순서대로) 미리 풀어 둔다. 이전 목록은 버린다 (지난 방향·위치는 필요 없다).
    func prefetch(_ idxs: [Int]) {
        lock.lock()
        prefetchList = idxs.filter { store[$0] != nil && ready[$0] == nil }
        let start = !prefetching && !prefetchList.isEmpty
        if start { prefetching = true }
        lock.unlock()
        guard start else { return }
        prefetchQueue.async { [weak self] in self?.prefetchLoop() }
    }
    private func prefetchLoop() {
        while true {
            lock.lock()
            guard !prefetchList.isEmpty else { prefetching = false; lock.unlock(); return }
            let i = prefetchList.removeFirst()
            let skip = ready[i] != nil || store[i] == nil
            lock.unlock()
            if skip { continue }
            Perf.measure("proxy.prefetch") { _ = decodeOne(i) }
        }
    }
    /// lock 안에서: 미리 푼 프레임을 넣는다 (넘치면 오래된 것부터)
    private func keepReady(_ i: Int, _ pb: CVPixelBuffer) {
        if ready[i] == nil { readyOrder.append(i) }
        ready[i] = pb
        if _readyCap == 8 {      // 한 장 크기로 장 수를 정한다 (처음 한 번)
            let bytes = CVPixelBufferGetDataSize(pb)
            _readyCap = max(4, min(32, (96 << 20) / max(bytes, 1)))
        }
        while readyOrder.count > _readyCap {      // 오래된 것부터, 지금 보는 프레임은 남긴다
            guard let j = readyOrder.firstIndex(where: { $0 != _focus }) else { break }
            ready[readyOrder.remove(at: j)] = nil
        }
    }

    /// 한 장을 돌려준다. 미리 풀어 두었으면 바로, 아니면 여기서 푼다 (동기). 없으면 nil.
    func image(_ idx: Int) -> CVPixelBuffer? {
        lock.lock(); let hit = ready[idx]; lock.unlock()
        if let hit { return hit }
        return decodeOne(idx)
    }

    private func decodeOne(_ idx: Int) -> CVPixelBuffer? {
        lock.lock(); let sample = store[idx]; let colors = self.colors; let hit = ready[idx]; lock.unlock()
        guard let sample else { return nil }
        if let hit { return hit }
        // 풀 수 없는 항목은 버린다: 남겨 두면 covers 가 원본 디코딩을 계속 막는다
        func drop() {
            lock.lock(); if let s = store[idx], s === sample { store[idx] = nil; bytes -= CMSampleBufferGetTotalSampleSize(s) }; let lost = onLost; lock.unlock()
            lost?(idx)
        }
        guard let fmt = CMSampleBufferGetFormatDescription(sample) else { drop(); return nil }
        decodeLock.lock(); defer { decodeLock.unlock() }
        // 기다리는 동안 미리 풀기가 같은 프레임을 풀었으면 그것을
        lock.lock(); let late = ready[idx]; lock.unlock()
        if let late { return late }
        guard let decoder = session(for: fmt) else { drop(); return nil }
        let t0 = Perf.now()
        nonisolated(unsafe) var out: CVPixelBuffer?
        let rc = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { out = image }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        Perf.record("proxy.decode", Perf.now() - t0)
        guard rc == noErr, var out else { drop(); return nil }
        // ProRes 는 10비트 4:2:2 로 풀어 여기서 반올림해 8비트 4:2:0 으로 바꾼다 (M1 Max, 4K 실측):
        // - 4:2:0 으로 바로 풀면 VideoToolbox 변환에 밝기 이득 오차 (Y 192 에서 +0.8)
        // - 8비트 4:2:2 로 풀면 10→8 비트를 버림으로 깎아 색차가 가운데(128) 쪽으로 눌린다 (색차 평균 오차 0.68, 끝값에서 1.7 단계: 채도가 살짝 빠져 보임)
        // - 10비트로 풀어 직접 반올림: 색차 평균 오차 0.07, 밝기 치우침 ≤ 0.2
        // VideoToolbox 가 풀며 추측해 붙인 색 정보(색 공간 Composite NTSC, 원색 SMPTE-C 등)를 지우고 원본 프레임의 것만:
        // 픽셀 값은 원본과 같은데 이 추측대로 색 변환되면 밝기·색이 달라 보인다.
        // 4:2:0 으로 바꾸기 전에 해야 한다: 추측한 행렬(601)이 남아 있으면 변환이 709 로 색 변환까지 해 색차가 약 2% 눌린다
        CVBufferRemoveAllAttachments(out)
        if let colors { CVBufferSetAttachments(out, colors as CFDictionary, .shouldPropagate) }
        if codec == .prores {
            guard let converted = Perf.measure("proxy.convert", { to420(out) }) else { drop(); return nil }
            out = converted
            CVBufferRemoveAllAttachments(out)
            if let colors { CVBufferSetAttachments(out, colors as CFDictionary, .shouldPropagate) }
        }
        // 푸는 동안 버려졌으면(색인 변경 등) 돌려주지 않는다: 다른 프레임일 수 있다
        lock.lock(); let valid = store[idx] === sample; if valid { keepReady(idx, out) }; lock.unlock()
        return valid ? out : nil
    }

    /// decodeLock 안에서: 이 형식의 해제 세션 (만드는 데 0.1초 남짓 걸려, 첫 장을 넣을 때 미리 만든다)
    private func session(for fmt: CMFormatDescription) -> VTDecompressionSession? {
        if decoder == nil || decoderFormat.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: fmt) }) ?? true {
            if let decoder { VTDecompressionSessionInvalidate(decoder) }
            decoder = nil
            let pixel = codec == .prores ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let dst: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixel,
                                      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
            var d: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                               imageBufferAttributes: dst as CFDictionary, outputCallback: nil,
                                               decompressionSessionOut: &d) == noErr, let d else { return nil }
            decoder = d; decoderFormat = fmt
        }
        return decoder
    }

    private var transfer: VTPixelTransferSession?
    /// decodeLock 안에서: 4:2:2 → 원본과 같은 4:2:0 (NV12, video range)
    private func to420(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange { return from10(pb) }
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        guard let transfer else { return nil }
        var o: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &o)
        guard let o, VTPixelTransferSessionTransferImage(transfer, from: pb, to: o) == noErr else { return nil }
        return o
    }

    /// 10비트 4:2:2 (x422: 16비트 칸의 위 10비트) → NV12 8비트, 반올림
    private func from10(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var o: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &o)
        guard let o else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly); CVPixelBufferLockBaseAddress(o, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly); CVPixelBufferUnlockBaseAddress(o, []) }
        let sy = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self), sys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        let sc = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self), scs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
        let y = CVPixelBufferGetBaseAddressOfPlane(o, 0)!.assumingMemoryBound(to: UInt8.self), ys = CVPixelBufferGetBytesPerRowOfPlane(o, 0)
        let c = CVPixelBufferGetBaseAddressOfPlane(o, 1)!.assumingMemoryBound(to: UInt8.self), cs = CVPixelBufferGetBytesPerRowOfPlane(o, 1)
        // 밝기: 10비트 전 범위를 8비트 전 범위로 (t·255/1023 반올림. 실측 이 방식이 원본에 가장 가깝다: 치우침 ≤ 0.2)
        // 줄을 나눠 여러 코어로 (한 장 4.5M 화소를 한 코어로 하면 수 ms)
        let bands = 8, ch = h / 2
        DispatchQueue.concurrentPerform(iterations: bands) { b in
            for r in (h * b / bands)..<(h * (b + 1) / bands) {
                let src = sy + r * sys, dst = y + r * ys
                for x in 0..<w { dst[x] = UInt8(min((Int(src[x] >> 6) * 255 + 511) / 1023, 255)) }
            }
            for r in (ch * b / bands)..<(ch * (b + 1) / bands) {      // 색차 칸 (Cb, Cr 교대) — 위아래 두 줄 평균
                let s0 = sc + (2 * r) * scs, s1 = sc + (2 * r + 1) * scs, dst = c + r * cs
                for x in 0..<w { dst[x] = UInt8(min((Int(s0[x] >> 6) + Int(s1[x] >> 6) + 4) >> 3, 255)) }
            }
        }
        return o
    }

    /// 압축 중인 것을 모두 끝낸다 (시험용)
    func flush() {
        encodeQueue.sync { if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) } }
    }
}
