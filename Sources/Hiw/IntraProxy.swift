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
    /// 압축 줄: 세션 하나 + 직렬 큐. 모든 줄이 바쁘고 기다리는 프레임이 있으면 줄을 하나 더 연다 (상한: 코어의 7할).
    /// 세션 수에 따라 처리량이 는다 (1600x2844 ProRes LT: 1개 270fps, 2개 498, 4개 771 — ProResThroughputTests)
    private final class Lane { let session: VTCompressionSession; let queue: DispatchQueue; var busy = 0
        init(_ s: VTCompressionSession, _ q: DispatchQueue) { session = s; queue = q } }
    private var lanes: [Lane] = []                 // lock 안에서
    private var makeSession: (() -> VTCompressionSession?)?
    private static let maxLanes = max(1, ProcessInfo.processInfo.activeProcessorCount * 7 / 10)
    private func lane() -> Lane? {
        lock.lock(); defer { lock.unlock() }
        if lanes.isEmpty, let encoder { lanes.append(Lane(encoder, encodeQueue)) }
        guard var best = lanes.min(by: { $0.busy < $1.busy }) else { return nil }
        // 가장 한가한 줄에도 하나가 돌고 하나가 기다린다: 줄을 하나 더
        if best.busy > 1, lanes.count < Self.maxLanes, let s = makeSession?() {
            best = Lane(s, DispatchQueue(label: "hiw.proxy.encode.\(lanes.count)", qos: .utility)); lanes.append(best)
            PTrace.log("lane w=\(width) n=\(lanes.count)")
        }
        best.busy += 1
        return best
    }
    private let encodeQueue = DispatchQueue(label: "hiw.proxy.encode", qos: .utility)
    /// 압축을 기다리는 장 수 상한: 넘치면 새 프레임은 받지 않는다 (디코딩이 압축보다 빠를 때 원본 프레임이 쌓이지 않게)
    private var decoder: VTDecompressionSession?
    private var decoderFormat: CMFormatDescription?
    private let decodeLock = NSLock()
    private var colors: [String: Any]?           // 원본 프레임의 색 정보 (해제한 프레임에 다시 붙인다)
    /// 프록시 크기. 넣는 프레임이 이와 다르면 압축 전에 줄인다 (원본 디코딩 한 번으로 여러 단계를 만든다)
    let width: Int, height: Int
    private var scaler: VTPixelTransferSession?      // encodeQueue 에서만
    // MARK: 디스크로 넘치기 — 메모리 용량을 넘으면 버리는 대신 압축된 바이트를 그대로 임시 파일에 (spill 이 있을 때)
    private let spill: ProxySpill?
    private var spilling: [Int: CMSampleBuffer] = [:]      // 파일에 쓰는 중 (lock)
    private var disk: [Int: (offset: Int64, length: Int)] = [:]      // 파일에 있는 것 (lock)
    private var diskFormat: CMFormatDescription?
    /// 구간별 들어 있는 장 수 (메모리 + 파일, lock): 구간 전체가 있는지 빨리 본다
    private var perGOP: [Int: Int] = [:]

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
    init?(width: Int, height: Int, budget: Int = IntraProxy.defaultBudget, prefer: Codec? = nil, spill: ProxySpill? = nil) {
        self.budget = budget
        self.width = width; self.height = height; self.spill = spill
        let src: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height]
        func make(_ type: CMVideoCodecType, hardware: Bool) -> VTCompressionSession? {
            var s: VTCompressionSession?
            // HIW_PROXY_SW_ENCODER=1: 시험용, 하드웨어 인코더를 쓰지 않는다 (하드웨어가 없는 Mac·가상 머신과 같은 조건)
            let spec: [String: Any]? = hardware ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
                : ProcessInfo.processInfo.environment["HIW_PROXY_SW_ENCODER"] != nil ? [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false] : nil
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                             encoderSpecification: spec as CFDictionary?, imageBufferAttributes: src as CFDictionary,
                                             compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr else { return nil }
            return s
        }
        let want = prefer ?? Codec(rawValue: ProcessInfo.processInfo.environment["HIW_PROXY_CODEC"] ?? "")
        let proresType = kCMVideoCodecType_AppleProRes422LT
        var chosen: (Codec, VTCompressionSession)?
        // ProRes 는 하드웨어 인코더로만: 소프트웨어 인코더는 평균 밝기가 약 0.3 어두워진다 (VM·HIW_PROXY_SW_ENCODER 실측). 형식을 정해도 마찬가지
        if want != .jpeg, VTIsHardwareDecodeSupported(proresType), let s = make(proresType, hardware: true) { chosen = (.prores, s) }
        if chosen == nil, want != .prores, let s = make(kCMVideoCodecType_JPEG, hardware: false) {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: 0.8 as CFNumber)
            chosen = (.jpeg, s)
        }
        guard let (c, s) = chosen else { return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        let hw = true
        makeSession = c == .prores ? {
            guard let n = make(proresType, hardware: hw) else { return nil }
            VTSessionSetProperty(n, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse); return n
        } : nil
        codec = c
        encoder = s
    }
    deinit {
        for l in lanes where l.session !== encoder { VTCompressionSessionInvalidate(l.session) }
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        if let scaler { VTPixelTransferSessionInvalidate(scaler) }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return store.count + spilling.count + disk.count }
    /// 가진 프레임 번호 (메모리·파일). 탐색 바의 프록시 지도용
    func heldIndices() -> [Int] { lock.lock(); defer { lock.unlock() }; return Array(store.keys) + Array(spilling.keys) + Array(disk.keys) }
    /// 파일로 넘긴 장 수·바이트
    var diskCount: Int { lock.lock(); defer { lock.unlock() }; return disk.count }
    var diskBytes: Int { spill?.size ?? 0 }
    var spills: Bool { spill != nil }
    var backlog: Int { lock.lock(); defer { lock.unlock() }; return inFlight }
    /// 압축을 기다리는 원본이 이 단계 메모리 용량의 남은 자리를 다 썼는가 (더 받으면 넘친다)
    var backlogFull: Bool { lock.lock(); defer { lock.unlock() }; return inFlightBytes > 0 && inFlightBytes >= budget - bytes }
    /// lock 안에서: 어디든(메모리·쓰는 중·파일) 들어 있는가
    private func held(_ i: Int) -> Bool { store[i] != nil || spilling[i] != nil || disk[i] != nil }
    /// lock 안에서: 새로 들어왔다 / 아주 빠졌다 (구간별 장 수)
    private func noteIn(_ i: Int) { let g = Self.gop(i, keys: _keyFrames); perGOP[g, default: 0] += 1 }
    private func noteOut(_ i: Int) {
        let g = Self.gop(i, keys: _keyFrames); if let n = perGOP[g] { perGOP[g] = n > 1 ? n - 1 : nil }
        if PTrace.on { droppedLog[g, default: 0] += 1 }
    }
    private var droppedLog: [Int: Int] = [:]      // 추적: 이번 evict 에서 버린 장 수 (구간별)
    /// 구간 g (키프레임 번호 기준) 에 들어 있는 장 수
    func stored(inGOP g: Int) -> Int { lock.lock(); defer { lock.unlock() }; return perGOP[g] ?? 0 }
    /// 메모리 압박: 용량을 줄이고 그만큼 넘긴다(파일) 또는 버린다
    func shrink(_ factor: Double) {
        lock.lock(); budget = max(Int(Double(budget) * factor), 16 << 20); if bytes > budget { evict() }; lock.unlock()
    }
    var usedBytes: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    /// 한 장의 평균 크기 (아직 없으면 추정)
    func averageBytes(fallback: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return store.isEmpty ? fallback : max(bytes / store.count, 1)
    }
    /// 들어 있거나 압축 중인가 (다시 맡기지 않으려고)
    func contains(_ idx: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return held(idx) || pending.contains(idx) }
    /// 압축이 끝나 바로 꺼낼 수 있는가
    func has(_ idx: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return held(idx) }
    /// [lo, hi) 의 모든 프레임을 바로 꺼낼 수 있는가 (압축 중인 것은 없는 것으로 친다: 실패하면 원본을 다시 디코딩해야 하므로)
    func covers(_ lo: Int, _ hi: Int) -> Bool {
        guard hi > lo else { return false }
        lock.lock(); defer { lock.unlock() }
        for i in lo..<hi where !held(i) { return false }
        return true
    }

    /// 지금 세대. 프레임 번호를 정할 때 함께 읽어 add 에 넘기면, 그 사이에 버려졌을 때(색인 변경) 받지 않는다.
    var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }
    private var inFlightBytes = 0      // 압축을 기다리는 원본의 바이트 (상한 = 이 단계 메모리 용량의 남은 자리)
    private var inFlight = 0      // 압축 맡기기를 기다리며 원본을 붙잡고 있는 장 수 (세대와 무관하게 실제 보유량)

    /// 압축해 넣는다 (비동기). 이미 있으면 무시. generation: 프레임 번호를 정할 때 읽은 세대 (다르면 무시)
    func add(_ idx: Int, _ pb: CVPixelBuffer, generation gen0: Int? = nil) {
        lock.lock()
        if let gen0, gen0 != generation { lock.unlock(); return }
        if held(idx) || pending.contains(idx) { lock.unlock(); return }
        let size = CVPixelBufferGetDataSize(pb)
        // 상한은 장 수가 아니라 메모리: 이 단계 용량에서 이미 쓴 만큼을 뺀 자리까지 원본을 붙잡고 압축을 기다린다
        if inFlight > 0, inFlightBytes + size > budget - bytes {
            lock.unlock()
            PTrace.log("full w=\(width) idx=\(idx) inFlight=\(inFlight)")      // 메모리 자리가 없어 버림
            return
        }
        inFlightBytes += size
        pending.insert(idx)
        inFlight += 1
        if colors == nil { colors = CVBufferCopyAttachments(pb, .shouldPropagate) as? [String: Any] }
        let gen = generation
        lock.unlock()
        // 디코딩 스레드를 붙잡지 않게 압축 맡기기는 따로 (VideoToolbox 가 바쁘면 맡기는 호출이 기다린다)
        encodeQueue.async { [weak self] in self?.encode(idx, pb, gen) }
    }

    /// 줄이기: GPU(Metal) 비동기로 (VTPixelTransfer 동기 축소는 4K→270 에 p50 8ms 라 압축 대기열이 디코딩을 못 따라갔다). 안 되는 형식은 VTPixelTransfer
    private func encode(_ idx: Int, _ pb: CVPixelBuffer, _ gen: Int) {
        let size = CVPixelBufferGetDataSize(pb)
        let release: @Sendable () -> Void = { [weak self] in guard let self else { return }; self.lock.lock(); self.inFlight -= 1; self.inFlightBytes -= size; self.lock.unlock() }
        lock.lock(); let stale = gen != generation; lock.unlock()
        let dropPending: @Sendable () -> Void = { [weak self] in guard let self else { return }; self.lock.lock(); if gen == self.generation { self.pending.remove(idx) }; self.lock.unlock() }
        guard !stale, encoder != nil else { dropPending(); release(); return }
        if CVPixelBufferGetWidth(pb) == width && CVPixelBufferGetHeight(pb) == height, let l = lane() {
            l.queue.async { [weak self] in guard let self else { release(); return }; self.submit(idx, pb, gen, l.session); self.lock.lock(); l.busy -= 1; self.lock.unlock(); release() }
            return
        }
        let w = width, h = height, t0 = Perf.now()
        GPUScaler.shared.scale(pb, width: w, height: h) { [weak self] small in
            Perf.record("proxy.fit.\(w)", Perf.now() - t0)
            guard let self else { release(); return }
            let out = small ?? self.encodeQueue.sync { self.fit(pb) }
            if let out, let l = self.lane() {
                l.queue.async { self.submit(idx, out, gen, l.session); self.lock.lock(); l.busy -= 1; self.lock.unlock(); release() }
            } else { dropPending(); release() }
        }
    }

    private func submit(_ idx: Int, _ src: CVPixelBuffer, _ gen: Int, _ encoder: VTCompressionSession) {
        let w = width
        let encAt = Perf.now()
        defer { Perf.record("proxy.submit.\(w)", Perf.now() - encAt) }
        let rc = VTCompressionSessionEncodeFrame(encoder, imageBuffer: src, presentationTimeStamp: CMTime(value: Int64(idx), timescale: 1),
                                                 duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.lock.lock()
            if gen == self.generation { self.pending.remove(idx) }
            guard gen == self.generation, status == noErr, let sample, !self.held(idx) else {
                self.lock.unlock(); PTrace.log("encfail w=\(self.width) idx=\(idx) status=\(status) stale=\(gen != self.generation)"); return
            }
            PTrace.log("stored w=\(self.width) idx=\(idx)")
            if self.store.isEmpty, let fmt = CMSampleBufferGetFormatDescription(sample) {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self else { return }
                    self.decodeLock.lock(); _ = self.session(for: fmt); self.decodeLock.unlock()
                }
            }
            self.store[idx] = sample; self.noteIn(idx)
            self.bytes += CMSampleBufferGetTotalSampleSize(sample)
            if self.bytes > self.budget { self.evict() }
            let notify = self.onStored
            self.lock.unlock()
            notify?(idx)
        }
        if rc != noErr { lock.lock(); if gen == generation { pending.remove(idx) }; lock.unlock() }
    }

    /// encodeQueue 에서: 프록시 크기로 줄인다 (GPU). 같은 크기면 그대로
    private func fit(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(pb) == width && CVPixelBufferGetHeight(pb) == height { return pb }
        if scaler == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler) }
        guard let scaler else { return nil }
        var o: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, width, height, CVPixelBufferGetPixelFormatType(pb), attrs, &o)
        guard let o, VTPixelTransferSessionTransferImage(scaler, from: pb, to: o) == noErr else { return nil }
        if let a = CVBufferCopyAttachments(pb, .shouldPropagate) { CVBufferSetAttachments(o, a, .shouldPropagate) }
        return o
    }

    private var _keyFrames: [Int] = []
    /// 키프레임의 프레임 번호 (정렬). 버릴 순서를 정하는 데 쓴다.
    var keyFrames: [Int] {
        get { lock.lock(); defer { lock.unlock() }; return _keyFrames }
        set {
            lock.lock(); _keyFrames = newValue
            perGOP = [:]; for i in store.keys { noteIn(i) }; for i in spilling.keys { noteIn(i) }; for i in disk.keys { noteIn(i) }
            lock.unlock()
        }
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
        defer {
            if PTrace.on, !droppedLog.isEmpty {
                PTrace.log("evict w=\(width) focus=\(_focus) gop=\(fg) mem=\(bytes >> 20)/\(budget >> 20)MB dropped=\(droppedLog.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ","))")
                droppedLog = [:]
            }
        }
        // 버릴 순서: 먼 구간부터, 같은 구간에서는 키프레임에 가까운(싼) 것부터
        // 키프레임을 아직 모르면 프레임 거리로
        let f = _focus
        // 넘칠 때: 파일이 있으면 압축된 바이트를 그대로 파일로 (먼 것부터), 파일도 가득이면 버린다
        let order = store.keys.map { i in (i, keys.isEmpty ? abs(i - f) : abs(Self.gop(i, keys: keys) - fg), Self.decodeCost(i, keys: keys)) }
            .sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.2 < b.2 }
        func dist(_ i: Int) -> Int { keys.isEmpty ? abs(i - f) : abs(Self.gop(i, keys: keys) - fg) }
        // 파일이 가득 차면: 파일에 있는 것 중 이 프레임보다 먼 것을 지워 자리를 낸다 (먼 구간부터, 같은 구간에서는 싼 것부터) — 파일에도 가까운 것이 남게
        var far: [(Int, Int, Int)]?
        for (k, dk, _) in order {
            if bytes <= budget * 9 / 10 { break }
            guard let s = store.removeValue(forKey: k) else { continue }
            let n = CMSampleBufferGetTotalSampleSize(s)
            bytes -= n
            guard let spill else { noteOut(k); continue }
            var off = spill.alloc(n)
            if off == nil {
                if far == nil { far = disk.keys.map { ($0, dist($0), Self.decodeCost($0, keys: keys)) }.sorted { a, b in a.1 != b.1 ? a.1 < b.1 : a.2 > b.2 } }
                while off == nil, let last = far?.last, last.1 > dk {
                    far?.removeLast()
                    if let e = disk.removeValue(forKey: last.0) { spill.release(e.offset, e.length); noteOut(last.0) }
                    off = spill.alloc(n)
                }
            }
            guard let off else { noteOut(k); continue }
            if diskFormat == nil { diskFormat = CMSampleBufferGetFormatDescription(s) }
            spilling[k] = s
            let gen = generation
            spill.write(s, at: off, length: n) { [weak self] ok in
                guard let self else { return }
                self.lock.lock()
                if gen == self.generation, self.spilling.removeValue(forKey: k) != nil {
                    if ok { self.disk[k] = (off, n) } else { spill.release(off, n); self.noteOut(k) }
                } else { spill.release(off, n) }
                self.lock.unlock()
            }
        }
    }
    /// lock 밖에서: 파일에 있는 한 장을 읽어 압축된 상태 그대로 되살린다
    private func loadDisk(_ idx: Int) -> CMSampleBuffer? {
        lock.lock(); let e = disk[idx]; let fmt = diskFormat; lock.unlock()
        guard let e, let fmt, let spill, let data = spill.read(e.offset, e.length) else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: e.length, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: e.length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: e.length) }
        var sb: CMSampleBuffer?
        var size = e.length
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0,
                                        sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }

    /// 버리고 다시 (색인이 바뀌어 프레임 번호가 달라졌을 때)
    /// 압축 중인 것도 버린다 (generation 으로 결과를 받지 않는다)
    func removeAll() { lock.lock(); for e in disk.values { spill?.release(e.offset, e.length) }; store.removeAll(); spilling.removeAll(); disk.removeAll(); perGOP.removeAll(); pending.removeAll(); bytes = 0; generation += 1; ready.removeAll(); readyOrder.removeAll(); prefetchList.removeAll(); lock.unlock() }
    func remove(_ lo: Int, _ hi: Int) {
        lock.lock(); defer { lock.unlock() }
        for k in store.keys where k >= lo && k < hi { if let s = store.removeValue(forKey: k) { bytes -= CMSampleBufferGetTotalSampleSize(s) } }
        for k in spilling.keys where k >= lo && k < hi { spilling[k] = nil }
        for k in disk.keys where k >= lo && k < hi { if let e = disk.removeValue(forKey: k) { spill?.release(e.offset, e.length) } }
        perGOP = [:]; for i in store.keys { noteIn(i) }; for i in spilling.keys { noteIn(i) }; for i in disk.keys { noteIn(i) }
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
    /// 마지막으로 잰 한 장 풀기 시간 (초, 0 = 아직)
    private var lastDecode = 0.0
    var decodeSeconds: Double { lock.lock(); defer { lock.unlock() }; return lastDecode }
    func prefetch(_ idxs: [Int]) {
        lock.lock()
        prefetchList = idxs.filter { held($0) && ready[$0] == nil }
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
            let skip = ready[i] != nil || !held(i)
            lock.unlock()
            if skip { continue }
            let pb = Perf.measure("proxy.prefetch") { decodeOne(i) }
            if pb != nil { lock.lock(); let n = onStored; lock.unlock(); n?(i) }      // 기다리던 화면을 깨운다 (화면은 풀린 것만 꺼낸다)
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

    /// 미리 풀어 둔 것만 (화면 스레드용: 풀지 않는다)
    func ready(_ idx: Int) -> CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return ready[idx] }
    /// 이 프레임을 가장 먼저 풀게 한다 (목록의 나머지는 그대로)
    func want(_ idx: Int) {
        lock.lock()
        guard held(idx), ready[idx] == nil else { lock.unlock(); return }
        prefetchList.removeAll { $0 == idx }; prefetchList.insert(idx, at: 0)
        let start = !prefetching
        if start { prefetching = true }
        lock.unlock()
        if start { prefetchQueue.async { [weak self] in self?.prefetchLoop() } }
    }

    /// 한 장을 돌려준다. 미리 풀어 두었으면 바로, 아니면 여기서 푼다 (동기). 없으면 nil.
    func image(_ idx: Int) -> CVPixelBuffer? {
        lock.lock(); let hit = ready[idx]; lock.unlock()
        if let hit { return hit }
        return decodeOne(idx)
    }

    private func decodeOne(_ idx: Int) -> CVPixelBuffer? {
        lock.lock(); let mem = store[idx] ?? spilling[idx]; let colors = self.colors; let hit = ready[idx]; let gen0 = generation; lock.unlock()
        if let hit { return hit }
        guard let sample = mem ?? loadDisk(idx) else {      // 파일에서 읽지 못함: 없는 것으로 (남겨 두면 covers 가 원본 디코딩을 막는다)
            lock.lock(); if gen0 == generation, let e = disk.removeValue(forKey: idx) { spill?.release(e.offset, e.length); noteOut(idx) }; lock.unlock()
            return nil
        }
        // 풀 수 없는 항목은 버린다: 남겨 두면 covers 가 원본 디코딩을 계속 막는다
        func drop() {
            lock.lock()
            if gen0 == generation, held(idx) {
                if let s = store.removeValue(forKey: idx) { bytes -= CMSampleBufferGetTotalSampleSize(s) }
                spilling[idx] = nil; if let e = disk.removeValue(forKey: idx) { spill?.release(e.offset, e.length) }; noteOut(idx)
            }
            let lost = onLost; lock.unlock()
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
        lock.lock(); lastDecode = Perf.now() - t0; lock.unlock()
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
        lock.lock(); let valid = gen0 == generation && held(idx); if valid { keepReady(idx, out) }; lock.unlock()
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
        // GPU 축소·압축 줄에 넘어간 것까지 기다린다
        while true { lock.lock(); let n = inFlight; lock.unlock(); if n == 0 { break }; usleep(1_000) }
        lock.lock(); let ls = lanes; lock.unlock()
        encodeQueue.sync { if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) } }
        for l in ls { l.queue.sync { VTCompressionSessionCompleteFrames(l.session, untilPresentationTimeStamp: .invalid) } }
    }
}

/// 프록시가 넘친 것을 담는 임시 파일 하나 (프록시 하나에 하나, 이 실행에서만 쓰고 닫을 때 지운다).
/// 모든 파일을 합친 크기는 diskCap (기본 20GB, HIW_PROXY_DISK_GB) 을 넘지 않는다.
final class ProxySpill: @unchecked Sendable {
    static let dir: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiw/proxy", isDirectory: true)
    static let diskCap: Int = {
        if let g = Double(ProcessInfo.processInfo.environment["HIW_PROXY_DISK_GB"] ?? "") { return Int(g * 1e9) }
        return 20_000_000_000
    }()
    private static let total = NSLock()
    nonisolated(unsafe) private static var used = 0
    nonisolated(unsafe) private static var cleaned = false

    private let fd: Int32
    let url: URL
    private let queue = DispatchQueue(label: "hiw.proxy.spill", qos: .utility)
    private let lock = NSLock()
    private var end: Int64 = 0
    private var reserved = 0
    var size: Int { lock.lock(); defer { lock.unlock() }; return Int(end) }

    /// source: 원본 파일 (이름에 경로·크기·수정 시각을 넣는다: 원본이 바뀌면 다른 파일)
    init?(source: URL, tag: String) {
        Self.cleanOnce()
        let a = try? FileManager.default.attributesOfItem(atPath: source.path)
        let key = "\(source.path)|\((a?[.size] as? NSNumber)?.intValue ?? 0)|\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        var h: UInt64 = 1469598103934665603
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        url = Self.dir.appendingPathComponent(String(format: "%016llx-%@-p%d-%@.bin", h, tag, getpid(), String(UUID().uuidString.prefix(8))))
        fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        if fd < 0 { return nil }
    }
    deinit {
        close(fd); try? FileManager.default.removeItem(at: url)
        Self.total.lock(); Self.used -= reserved; Self.total.unlock()
    }
    /// 처음 한 번: 지난 실행이 남긴 파일 (비정상 종료) 을 오래된 것부터 지운다 — 남은 합이 상한의 절반 아래가 되게
    private static func cleanOnce() {
        total.lock(); defer { total.unlock() }
        guard !cleaned else { return }
        cleaned = true
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        var files = items.compactMap { u -> (URL, Date, Int)? in
            let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (u, v?.contentModificationDate ?? .distantPast, v?.fileSize ?? 0)
        }.sorted { $0.1 < $1.1 }
        var sum = files.reduce(0) { $0 + $1.2 }
        while sum > diskCap / 2, !files.isEmpty { let f = files.removeFirst(); try? fm.removeItem(at: f.0); sum -= f.2 }
        // 끝난 실행의 파일 (이름의 프로세스 번호가 살아 있지 않음) 은 모두 지운다. 다른 실행이 쓰는 중인 파일은 둔다
        for f in files {
            let parts = f.0.deletingPathExtension().lastPathComponent.split(separator: "-")
            guard let p = parts.first(where: { $0.hasPrefix("p") }).flatMap({ Int32($0.dropFirst()) }) else { try? fm.removeItem(at: f.0); continue }
            if kill(p, 0) != 0, errno == ESRCH { try? fm.removeItem(at: f.0) }
        }
    }
    private var free: [(offset: Int64, length: Int)] = []      // 지운 항목의 빈 자리 (다시 쓴다)
    /// 자리 잡기: 빈 자리(먼저 맞는 것) 또는 파일 끝 (전체 상한 안에서). 없으면 nil
    func alloc(_ n: Int) -> Int64? {
        lock.lock()
        if let j = free.firstIndex(where: { $0.length >= n }) {
            let f = free[j]
            if f.length - n >= 4096 { free[j] = (f.offset + Int64(n), f.length - n) } else { free.remove(at: j) }
            lock.unlock(); return f.offset
        }
        lock.unlock()
        Self.total.lock(); defer { Self.total.unlock() }
        guard Self.used + n <= Self.diskCap else { return nil }
        Self.used += n
        lock.lock(); defer { lock.unlock() }
        reserved += n
        let off = end; end += Int64(n)
        return off
    }
    func release(_ off: Int64, _ n: Int) { lock.lock(); free.append((off, n)); lock.unlock() }
    /// 압축된 바이트를 자리에 쓴다 (비동기)
    func write(_ s: CMSampleBuffer, at off: Int64, length n: Int, done: @escaping @Sendable (Bool) -> Void) {
        nonisolated(unsafe) let s = s
        queue.async { [self] in
            guard let block = CMSampleBufferGetDataBuffer(s) else { done(false); return }
            var buf = [UInt8](repeating: 0, count: n)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: &buf) == noErr else { done(false); return }
            let w = buf.withUnsafeBytes { pwrite(fd, $0.baseAddress, n, off) }
            done(w == n)
        }
    }
    func read(_ off: Int64, _ n: Int) -> Data? {
        var d = Data(count: n)
        let r = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, n, off) }
        return r == n ? d : nil
    }
}

/// 해상도 단계별 프록시 (긴 변 480 → 화면 크기의 절반 → 화면 크기). 낮은 단계로 파일 전체를 먼저 덮고 남는 자원으로 가까운 곳부터 올린다.
/// 화면에는 가진 것 중 가장 높은 단계를 쓴다 (원본이 오면 원본으로 바뀐다). 원본 디코딩 한 번이 여러 단계를 함께 채운다.
final class TieredProxy: @unchecked Sendable {
    /// 단계의 긴 변: 가장 낮은 단계는 480 (파일 전체를 싸게 덮는다), 그다음 화면 크기의 절반, 맨 위는 화면 크기 그대로 (원래 프록시와 같은 화질)
    static func edges(long: Int) -> [Int] { [min(480, long), long / 2, long] }
    let tiers: [IntraProxy]
    private let lock = NSLock()
    private var generation = 0
    var all: Set<Int> { Set(tiers.indices) }

    /// 메모리 용량 (모든 단계 합): 실제 메모리의 1/8 (32GB 에서 4GB). HIW_PROXY_MEM_MB 로 바꿀 수 있다
    static var memoryBudget: Int {
        if let mb = Int(ProcessInfo.processInfo.environment["HIW_PROXY_MEM_MB"] ?? "") { return mb << 20 }
        return Int(ProcessInfo.processInfo.physicalMemory / 8)
    }

    init?(width: Int, height: Int, source: URL?, budget: Int = TieredProxy.memoryBudget, prefer: IntraProxy.Codec? = nil) {
        let long = max(width, height)
        var sizes: [(Int, Int)] = []
        for edge in Self.edges(long: long) where edge >= (sizes.isEmpty ? 0 : 1) {
            let sc = Double(edge) / Double(long)
            let w = max(2, Int((Double(width) * sc / 2).rounded()) * 2), h = max(2, Int((Double(height) * sc / 2).rounded()) * 2)
            if let l = sizes.last, max(l.0, l.1) >= max(w, h) { continue }      // 작아지거나 같은 단계는 건너뛴다
            sizes.append((w, h))
        }
        // 용량 나눔: 낮은 단계에 덜 (장이 작다), 높은 단계에 더
        let shares = sizes.count == 1 ? [1.0] : sizes.count == 2 ? [0.4, 0.6] : [0.3, 0.3, 0.4]
        var made: [IntraProxy] = []
        for (i, (w, h)) in sizes.enumerated() {
            let spill = source.flatMap { ProxySpill(source: $0, tag: "t\(i)-\(w)x\(h)") }
            guard let p = IntraProxy(width: w, height: h, budget: Int(Double(budget) * shares[i]), prefer: prefer, spill: spill) else { return nil }
            made.append(p)
        }
        tiers = made
        self.shares = shares
    }
    private let shares: [Double]
    /// 단계 t 가 쓸 파일 몫 (바이트, 파일이 없으면 0)
    func diskShare(_ t: Int) -> Int { tiers[t].spills ? Int(Double(ProxySpill.diskCap) * shares[t]) : 0 }
    /// 압축이 밀렸다: 미리 채우는 디코딩은 기다린다 (버리지 않게)
    var backlogged: Bool { tiers.contains { $0.backlogFull } }

    var focus: Int {
        get { tiers[0].focus }
        set { for t in tiers { t.focus = newValue } }
    }
    var keyFrames: [Int] {
        get { tiers[0].keyFrames }
        set { for t in tiers { t.keyFrames = newValue } }
    }
    var onStored: ((Int) -> Void)? { didSet { for t in tiers { t.onStored = onStored } } }
    var onLost: ((Int) -> Void)? { didSet { for t in tiers { t.onLost = onLost } } }
    /// 가장 낮은 단계의 장 수 (파일 전체 덮기 진행)
    var count: Int { tiers[0].count }
    /// 탐색 바용 지도: 프레임 n 개를 buckets 칸으로 나눠, 칸마다 그 칸 프레임의 절반 이상을 덮는 가장 높은 단계 (없으면 -1)
    func coverage(frames n: Int, buckets: Int) -> [Int8] {
        guard n > 0, buckets > 0 else { return [] }
        var total = [Int](repeating: 0, count: buckets)
        for i in 0..<n { total[min(i * buckets / n, buckets - 1)] += 1 }
        var best = [Int8](repeating: -1, count: buckets)
        var atLeast = [Int](repeating: 0, count: buckets)      // 이 단계 이상이 덮는 프레임 수 (높은 단계부터 내려가며 누적)
        var seen = Set<Int>()
        for t in tiers.indices.reversed() {
            for i in tiers[t].heldIndices() where i < n && seen.insert(i).inserted {
                atLeast[min(i * buckets / n, buckets - 1)] += 1
            }
            for b in 0..<buckets where best[b] < 0 && total[b] > 0 && atLeast[b] * 2 >= total[b] { best[b] = Int8(t) }
        }
        return best
    }
    var codecLabel: String { tiers[0].codecLabel }
    var budget: Int { tiers.reduce(0) { $0 + $1.budget } }
    var usedBytes: Int { tiers.reduce(0) { $0 + $1.usedBytes } }
    var diskBytes: Int { tiers.reduce(0) { $0 + $1.diskBytes } }
    var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }

    func add(_ idx: Int, _ pb: CVPixelBuffer, generation gen: Int? = nil, tiers mask: Set<Int>? = nil) {
        if let gen, gen != currentGeneration { return }
        for (i, t) in tiers.enumerated() where mask?.contains(i) ?? true { t.add(idx, pb) }
    }
    /// mask 의 모든 단계에 들어 있거나 압축 중인가
    func contains(_ idx: Int, tiers mask: Set<Int>? = nil) -> Bool {
        tiers.indices.allSatisfy { i in !(mask?.contains(i) ?? true) || tiers[i].contains(idx) }
    }
    /// 어느 단계에든 있는가
    func has(_ idx: Int) -> Bool { tiers.contains { $0.has(idx) } }
    func covers(_ lo: Int, _ hi: Int) -> Bool { tiers.contains { $0.covers(lo, hi) } }
    /// 가장 높은 단계에서 한 장
    func image(_ idx: Int) -> CVPixelBuffer? {
        for t in tiers.reversed() where t.has(idx) { if let pb = t.image(idx) { return pb } }
        return nil
    }
    /// 화면 스레드용: 이미 풀어 둔 것 중 가장 높은 단계. 가진 단계가 아직 안 풀렸으면 먼저 풀게 하고 (다 풀리면 onStored 로 깨운다)
    /// 그동안은 더 낮은 단계에 풀린 것이 있으면 그것을, 없으면 nil (화면은 지금 프레임을 둔다). 여기서 풀지 않는다.
    /// 이미 풀어 둔 것만 본다 (풀게 하지 않는다): 대기 화면 고르기용
    func peekReady(_ idx: Int) -> CVPixelBuffer? {
        for t in tiers.reversed() { if let pb = t.ready(idx) { return pb } }
        return nil
    }
    func readyImage(_ idx: Int) -> CVPixelBuffer? {
        var asked = false
        for t in tiers.reversed() where t.has(idx) {
            if let pb = t.ready(idx) { return pb }
            if !asked { t.want(idx); asked = true }
        }
        return nil
    }
    /// 가진 것 중 가장 높은 단계에서 미리 풀어 둔다
    /// 한 장 풀기 시간 (가진 단계 중 가장 긴 값)
    var decodeSeconds: Double { tiers.map(\.decodeSeconds).max() ?? 0 }
    func prefetch(_ idxs: [Int]) {
        var per = [[Int]](repeating: [], count: tiers.count)
        for i in idxs { if let t = tiers.indices.last(where: { tiers[$0].has(i) }) { per[t].append(i) } }
        for (t, l) in per.enumerated() { tiers[t].prefetch(l) }
    }
    func remove(_ lo: Int, _ hi: Int) { lock.lock(); generation += 1; lock.unlock(); for t in tiers { t.remove(lo, hi) } }
    func removeAll() { lock.lock(); generation += 1; lock.unlock(); for t in tiers { t.removeAll() } }
    func shrink(_ f: Double) { for t in tiers { t.shrink(f) } }
}
