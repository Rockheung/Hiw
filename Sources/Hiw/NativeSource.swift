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
        default: throw Bail(why: "코덱")
        }
        guard VTVideoDecoder.supports(codec) else { throw Bail(why: "하드웨어 미지원") }
        let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        guard let extra = atoms?[atomName] as? Data else { throw Bail(why: "\(atomName) 없음") }
        let dims = CMVideoFormatDescriptionGetDimensions(fd)
        let xf = try await vt.load(.preferredTransform)
        let deg = Int((atan2(Double(xf.b), Double(xf.a)) * 180 / .pi).rounded())
        let rotation = ((deg % 360) + 360) % 360
        var info = VideoStreamInfo(codec: codec, codecName: codec == .h264 ? "h264" : "hevc", width: Int(dims.width), height: Int(dims.height),
                                   rotation: [0, 90, 180, 270].contains(rotation) ? rotation : 0, extradata: extra)
        if codec == .hevc, extra.count > 22 { info.bitDepth = Int(extra[19] & 7) + 8 }
        if let full = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool { info.fullRange = full }
        info.frameRate = Double(try await vt.load(.nominalFrameRate))

        // 편집 목록: 첫 구간의 미디어 시각 S 를 영화 시각 T 에 놓는다 (RetimeMovie 와 같은 규칙)
        let segs = try await vt.load(.segments).filter { !$0.isEmpty }
        let s0 = segs.first?.timeMapping
        var offs: [Int64] = [], sizes: [Int32] = [], pts: [Double] = [], dts: [Double] = [], sync: [Bool] = []
        var durs: [CMTime] = []
        if retime {
            let o = try RetimeMovie.displayOrder(url: url, track: vt, format: fd)
            let dur = o.durations[0]
            guard dur.isNumeric, dur.value > 0, o.durations.allSatisfy({ $0 == dur }) else { throw Bail(why: "프레임 길이가 일정하지 않음") }
            offs = o.offsets; sizes = o.sizes.map(Int32.init); sync = o.sync; durs = o.durations
            for i in o.disp.indices {
                pts.append(CMTimeAdd(o.firstDTS, CMTimeMultiply(dur, multiplier: Int32(o.disp[i]))).seconds)
                dts.append(CMTimeAdd(o.firstDTS, CMTimeMultiply(dur, multiplier: Int32(i))).seconds)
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
    func seek(to t: Double) { next = table.seekIndex(t) }
    func read() -> VideoPacket? {
        guard next < table.offsets.count else { return nil }
        let i = next; next += 1
        let n = Int(table.sizes[i])
        var d = Data(count: n)
        let got = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, n, off_t(table.offsets[i])) }
        guard got == n else { return nil }
        return VideoPacket(data: d, pts: table.pts[i], dts: table.dts[i], key: table.sync[i])
    }
}
