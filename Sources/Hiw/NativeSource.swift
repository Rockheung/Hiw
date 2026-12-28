import AVFoundation
import CoreMedia
import Foundation

// MARK: - 네이티브 패킷 공급자 (FFmpeg 없이: AVFoundation 샘플 표 + 파일에서 바이트 직접 읽기)
// AVFoundation 이 여는 H.264/HEVC 파일의 탐색용. 샘플 표(위치·크기·시각·동기)를 한 번 만들고,
// 리더마다 파일을 따로 열어 pread 로 패킷을 꺼낸다. 시각은 영화(편집 목록 반영) 시각이라 AVPlayer 의 시각과 같다.
// 시간표 보정 파일(B 프레임인데 pts == dts)은 POC 로 구한 표시 순서로 시각을 다시 매긴다 (RetimeMovie 와 같은 시각).

/// 샘플 표 (디코딩 순서). 만든 뒤 바뀌지 않는다: 리더끼리 나눠 쓴다
final class NativeSampleTable: @unchecked Sendable {
    struct Bail: Error { let why: String }
    let url: URL
    let info: VideoStreamInfo
    let offsets: [Int64], sizes: [Int32], pts: [Double], dts: [Double], sync: [Bool]
    let syncIndex: [Int]                // 동기 샘플의 디코딩 순서 번호
    let startTime: Double, duration: Double
    let frameDur: Double
    /// 화면에 보이는 (편집 목록 안의) 프레임 시각, 키프레임 시각
    let visible: [Double], keys: [Double]
    let retimed: Bool
    /// 시간표 보정을 구간마다 (미리 훑지 않음): 표시 순서는 리더가 구간(IDR~다음 IDR)을 읽을 때 POC 로 정한다.
    /// 표의 pts 는 디코딩 순서 자리의 시각 — 구간이 닫혀 있으면 구간이 차지하는 시각들의 집합과 키프레임(IDR) 시각은 이것과 같다
    private(set) var lazySPS: RetimeMovie.SPS?

    private init(url: URL, info: VideoStreamInfo, offsets: [Int64], sizes: [Int32], pts: [Double], dts: [Double], sync: [Bool],
                 start: Double, duration: Double, frameDur: Double, retimed: Bool) {
        self.url = url; self.info = info; self.offsets = offsets; self.sizes = sizes
        self.pts = pts; self.dts = dts; self.sync = sync; self.retimed = retimed
        syncIndex = sync.indices.filter { sync[$0] }
        startTime = start; self.duration = duration; self.frameDur = frameDur
        let end = start + duration - 1e-6
        visible = pts.filter { $0 >= start - 1e-6 && $0 < end }.sorted()
        var k = syncIndex.map { pts[$0] }.filter { $0 >= start - 1e-6 && $0 < end }.sorted()
        // 편집 목록이 첫 키프레임 뒤에서 시작하면 (앞 몇 장을 건너뜀) 첫 화면 프레임이 어느 구간에도 속하지 않는다:
        // 첫 화면 프레임을 첫 구간의 시작으로 (디코딩은 그 앞의 키프레임부터: seekIndex)
        if let v0 = visible.first, k.first.map({ $0 > v0 + 1e-6 }) ?? true { k.insert(v0, at: 0) }
        keys = k
    }

    /// 이 Mac 의 하드웨어가 디코딩하는 H.264/HEVC 영상 트랙이면 표를 만든다. retime: 시간표 보정 파일
    static func build(url: URL, retime: Bool) async throws -> NativeSampleTable {
        let t0 = Date()
        let asset = AVURLAsset(url: url)
        guard let vt = try await asset.loadTracks(withMediaType: .video).first,
              let fd = try await vt.load(.formatDescriptions).first else { throw Bail(why: "영상 트랙 없음") }
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        let codec: VideoCodec, atomName: String
        switch sub {
        case kCMVideoCodecType_H264: codec = .h264; atomName = "avcC"
        case kCMVideoCodecType_HEVC: codec = .hevc; atomName = "hvcC"
        case kCMVideoCodecType_VP9: codec = .vp9; atomName = "vpcC"
        default: throw Bail(why: "코덱")
        }
        guard VTVideoDecoder.supports(codec) else { throw Bail(why: "하드웨어 미지원") }
        let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        guard let extra = atoms?[atomName] as? Data else { throw Bail(why: "\(atomName) 없음") }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        let xf = try await vt.load(.preferredTransform)
        let deg = Int((atan2(Double(xf.b), Double(xf.a)) * 180 / .pi).rounded())
        let rotation = ((deg % 360) + 360) % 360
        var info = VideoStreamInfo(codec: codec, codecName: codec == .h264 ? "h264" : codec == .hevc ? "hevc" : "vp9", width: Int(dims.width), height: Int(dims.height),
                                   rotation: [0, 90, 180, 270].contains(rotation) ? rotation : 0, extradata: extra)
        if codec == .hevc, extra.count > 22 { info.bitDepth = Int(extra[19] & 7) + 8 }
        // VP9: 디코더는 vpcC 를 스트림 정보로 다시 만든다 (HWDecode) → 상자(version 1)의 값을 옮긴다
        if codec == .vp9 {
            guard extra.count >= 12, extra[0] == 1 else { throw Bail(why: "vpcC 형식") }
            info.profile = Int32(extra[4]); info.level = Int32(extra[5])
            info.bitDepth = Int(extra[6] >> 4); info.fullRange = extra[6] & 1 == 1
            info.primaries = Int32(extra[7]); info.transfer = Int32(extra[8]); info.matrix = Int32(extra[9])
        }
        if let full = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool { info.fullRange = full }
        info.frameRate = Double(try await vt.load(.nominalFrameRate))

        // 편집 목록: 첫 구간의 미디어 시각 S 를 영화 시각 T 에 놓는다 (RetimeMovie 와 같은 규칙)
        let segs = try await vt.load(.segments).filter { !$0.isEmpty }
        let s0 = segs.first?.timeMapping
        var offs: [Int64] = [], sizes: [Int32] = [], pts: [Double] = [], dts: [Double] = [], sync: [Bool] = []
        var durs: [CMTime] = []
        var lazy: RetimeMovie.SPS?
        if retime {
            lazy = try RetimeMovie.sps(fd)
            guard let cur = vt.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw Bail(why: "샘플 커서 없음") }
            let first = cur.decodeTimeStamp
            var i = 0
            repeat {
                let so = cur.currentSampleStorageRange
                guard so.offset >= 0, so.length > 0 else { throw Bail(why: "샘플 위치 없음") }
                offs.append(so.offset); sizes.append(Int32(so.length)); durs.append(cur.currentSampleDuration)
                sync.append(cur.currentSampleSyncInfo.sampleIsFullSync.boolValue)
                i += 1
            } while cur.stepInDecodeOrder(byCount: 1) == 1
            let dur = durs[0]
            guard dur.isNumeric, dur.value > 0, durs.allSatisfy({ $0 == dur }) else { throw Bail(why: "프레임 길이가 일정하지 않음") }
            for k in 0..<i {
                let t = CMTimeAdd(first, CMTimeMultiply(dur, multiplier: Int32(k))).seconds
                pts.append(t); dts.append(t)
            }
        } else {
            guard let cur = vt.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw Bail(why: "샘플 커서 없음") }
            repeat {
                let so = cur.currentSampleStorageRange
                guard so.offset >= 0, so.length > 0, cur.currentChunkStorageURL == nil || cur.currentChunkStorageURL == url
                        || cur.currentChunkStorageURL?.standardizedFileURL == url.standardizedFileURL else { throw Bail(why: "샘플 위치 없음") }
                offs.append(so.offset); sizes.append(Int32(so.length))
                pts.append(cur.presentationTimeStamp.seconds); dts.append(cur.decodeTimeStamp.seconds)
                sync.append(cur.currentSampleSyncInfo.sampleIsFullSync.boolValue)
                durs.append(cur.currentSampleDuration)
            } while cur.stepInDecodeOrder(byCount: 1) == 1
        }
        guard !offs.isEmpty, sync.contains(true) else { throw Bail(why: "샘플 없음") }
        let shift = s0.map { $0.target.start.seconds - $0.source.start.seconds } ?? 0
        pts = pts.map { $0 + shift }; dts = dts.map { $0 + shift }
        let start = s0?.target.start.seconds ?? (pts.min() ?? 0)
        let total = try await vt.load(.timeRange)
        let length = s0.map { $0.target.duration.seconds } ?? total.duration.seconds
        let ds = durs.filter { $0.isNumeric && $0.value > 0 }.map(\.seconds).sorted()
        let fdur = ds.isEmpty ? 1.0 / 30 : ds[ds.count / 2]
        let t = NativeSampleTable(url: url, info: info, offsets: offs, sizes: sizes, pts: pts, dts: dts, sync: sync,
                                  start: start, duration: length, frameDur: fdur, retimed: retime)
        t.lazySPS = lazy
        if ProcessInfo.processInfo.environment["HIW_TRACE"] != nil {
            print(String(format: "native table: %d 샘플, 키 %d, %.2fs%@", offs.count, t.keys.count, Date().timeIntervalSince(t0), retime ? " (보정)" : ""))
        }
        return t
    }

    /// t 이하(오차 0.5ms)에서 가장 늦게 보이는 동기 샘플의 디코딩 순서 번호
    func seekIndex(_ t: Double) -> Int {
        var best = syncIndex.first ?? 0
        for i in syncIndex where pts[i] <= t + 0.0005 { if pts[i] >= pts[best] || pts[best] > t + 0.0005 { best = i } }
        return best
    }
}

/// 표 + 파일 하나. 리더(디코딩 스레드)마다 하나씩
final class NativePacketSource: VideoPacketSource {
    let table: NativeSampleTable
    private let fd: Int32
    private var next = 0
    init(_ table: NativeSampleTable) throws {
        self.table = table
        fd = open(table.url.path, O_RDONLY)
        guard fd >= 0 else { throw NativeSampleTable.Bail(why: "파일을 열지 못함") }
    }
    deinit { close(fd) }
    var info: VideoStreamInfo { table.info }
    var startTime: Double { table.startTime }
    var duration: Double? { table.duration }
    var preciseSeek: Bool { true }
    var timedOut: Bool { false }
    func limitReads(seconds: Double) {}
    func unlimitReads() {}
    func seek(to t: Double) { next = table.seekIndex(t); gop = [] }
    /// 시간표 보정: 지금 구간의 패킷 (표시 순서 시각을 매긴 것)
    private var gop: [VideoPacket] = []
    func read() -> VideoPacket? {
        if let sps = table.lazySPS {
            if gop.isEmpty, !readGOP(sps) { return nil }
            return gop.isEmpty ? nil : gop.removeFirst()
        }
        guard next < table.offsets.count, let d = bytes(next) else { return nil }
        let i = next; next += 1
        return VideoPacket(data: d, pts: table.pts[i], dts: table.dts[i], key: table.sync[i])
    }
    private func bytes(_ i: Int) -> Data? {
        let n = Int(table.sizes[i])
        var d = Data(count: n)
        let got = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, n, off_t(table.offsets[i])) }
        return got == n ? d : nil
    }
    /// 구간 하나(다음 동기 샘플 앞까지)를 읽고, 슬라이스 머리의 POC 순서로 구간이 차지하는 시각들을 나눠 준다.
    /// 디코딩에 어차피 읽는 바이트라 따로 읽지 않는다
    private func readGOP(_ sps: RetimeMovie.SPS) -> Bool {
        let n = table.offsets.count
        guard next < n else { return false }
        let s = next
        var e = s + 1
        while e < n, !table.sync[e] { e += 1 }
        // 구간의 샘플은 파일에서 한데 모여 있다 (사이에는 그 구간의 소리만): 한 번에 읽는다 (샘플마다 읽으면 느린 저장소에서 왕복이 쌓인다)
        let lo = (s..<e).map { table.offsets[$0] }.min()!, hi = (s..<e).map { table.offsets[$0] + Int64(table.sizes[$0]) }.max()!
        var span = Data(count: Int(hi - lo))
        let got = span.withUnsafeMutableBytes { pread(fd, $0.baseAddress, Int(hi - lo), off_t(lo)) }
        guard got == Int(hi - lo) else { return false }
        var data: [Data] = [], pocs: [Int] = [], ok = true
        for i in s..<e {
            let a = Int(table.offsets[i] - lo)
            let d = span.subdata(in: a..<(a + Int(table.sizes[i])))
            data.append(d)
            if ok, let h = try? RetimeMovie.sliceHead(ArraySlice(d.prefix(4096)), sps: sps, sample: i) {
                if i == s, !h.idr { ok = false }
                pocs.append(h.poc)
            } else { ok = false }
        }
        next = e
        // POC lsb 넘김을 풀어 구간 안 순서 (IDR 에서 0 부터)
        var order = Array(0..<(e - s))
        if ok {
            let m = 1 << sps.log2MaxPocLsb
            var pm = 0, prev = 0, full: [Int] = []
            for l in pocs {
                if l < prev && prev - l >= m / 2 { pm += m } else if l > prev && l - prev > m / 2 { pm -= m }
                full.append(pm + l); prev = l
            }
            order = order.sorted { full[$0] < full[$1] }
        } else {
            PTrace.log("retime gop \(s) 순서를 못 구함 (IDR 아님 또는 머리 해석 실패): 디코딩 순서 그대로")
        }
        var slot = [Int](repeating: 0, count: e - s)
        for (k, j) in order.enumerated() { slot[j] = k }
        gop = (0..<(e - s)).map { j in
            VideoPacket(data: data[j], pts: table.pts[s + slot[j]], dts: table.dts[s + j], key: table.sync[s + j])
        }
        return true
    }
}
