import AVFoundation
import CoreMedia

/// 시간표 보정의 네이티브 경로: B 프레임인데 ctts 가 없는 H.264 mp4 (TimestampRepair 가 감지) 를
/// 원본 파일을 가리키는 참조 영상(AVMutableMovie, 메모리 안)으로 다시 만들어 AVPlayer 로 연다 (하드웨어 디코딩·재생·탐색 그대로).
/// 각 프레임의 표시 순서는 슬라이스 머리의 POC (pic_order_cnt_lsb) 로 구한다: 샘플마다 앞 4KB 만 읽는다 (36k 샘플 약 0.2초).
/// POC 종류 0, 프레임 단위(frame_mbs_only=1) 만 다룬다. 아니면 nil → FFmpeg 보정 경로로.
enum RetimeMovie {
    struct Bail: Error { let why: String }

    /// 비트 읽기 (에뮬레이션 방지 바이트 0x000003 의 03 을 뺀다)
    private struct Bits {
        let d: [UInt8]; var p = 0
        init(_ b: ArraySlice<UInt8>) {
            var o: [UInt8] = []; o.reserveCapacity(b.count); var z = 0
            for x in b { if z >= 2 && x == 3 { z = 0; continue }; o.append(x); z = x == 0 ? z + 1 : 0 }
            d = o
        }
        mutating func bit() throws -> Int {
            guard p >> 3 < d.count else { throw Bail(why: "비트 끝") }
            let v = Int(d[p >> 3] >> (7 - UInt8(p & 7))) & 1; p += 1; return v
        }
        mutating func u(_ n: Int) throws -> Int { var v = 0; for _ in 0..<n { v = v << 1 | (try bit()) }; return v }
        mutating func ue() throws -> Int { var z = 0; while try bit() == 0 { z += 1; if z > 31 { throw Bail(why: "ue") } }; return (1 << z) - 1 + (try u(z)) }
        mutating func se() throws -> Int { let k = try ue(); return k & 1 == 1 ? (k + 1) / 2 : -(k / 2) }
    }
    struct SPS { var log2MaxFrameNum = 0, pocType = 0, log2MaxPocLsb = 0, frameMbsOnly = 1 }

    static func parseSPS(_ b: [UInt8]) throws -> SPS {
        var r = Bits(b.dropFirst()); var s = SPS()
        let prof = try r.u(8); _ = try r.u(16); _ = try r.ue()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(prof) {
            let cf = try r.ue(); if cf == 3 { _ = try r.u(1) }
            _ = try r.ue(); _ = try r.ue(); _ = try r.u(1)
            if try r.u(1) == 1 {
                for i in 0..<(cf == 3 ? 12 : 8) where try r.u(1) == 1 {
                    var last = 8, next = 8
                    for _ in 0..<(i < 6 ? 16 : 64) { if next != 0 { next = (last + (try r.se()) + 256) % 256 }; last = next == 0 ? last : next }
                }
            }
        }
        s.log2MaxFrameNum = try r.ue() + 4
        s.pocType = try r.ue()
        guard s.pocType == 0 else { throw Bail(why: "POC 종류 \(s.pocType)") }
        s.log2MaxPocLsb = try r.ue() + 4
        _ = try r.ue(); _ = try r.u(1); _ = try r.ue(); _ = try r.ue()
        s.frameMbsOnly = try r.u(1)
        guard s.frameMbsOnly == 1 else { throw Bail(why: "필드 부호화") }
        return s
    }

    /// 형식 설명의 SPS (H.264, NAL 길이 4바이트만)
    static func sps(_ fd: CMFormatDescription) throws -> SPS {
        guard CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_H264 else { throw Bail(why: "H.264 아님") }
        var sp: UnsafePointer<UInt8>?; var sl = 0; var cnt = 0; var nalLen: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &sp, parameterSetSizeOut: &sl,
                                                                 parameterSetCountOut: &cnt, nalUnitHeaderLengthOut: &nalLen) == noErr, let sp, nalLen == 4
        else { throw Bail(why: "SPS 없음") }
        return try parseSPS(Array(UnsafeBufferPointer(start: sp, count: sl)))
    }

    /// 샘플 앞부분에서 첫 슬라이스의 POC lsb 와 IDR 여부
    static func sliceHead(_ buf: ArraySlice<UInt8>, sps: SPS, sample: Int) throws -> (poc: Int, idr: Bool) {
        let b = Array(buf); var p = 0
        while p + 4 < b.count {
            let n = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3]); let h = p + 4
            let ty = Int(b[h] & 0x1f)
            if ty == 1 || ty == 5 {
                var r = Bits(b[(h + 1)..<min(h + 1 + 64, b.count)])
                _ = try r.ue(); _ = try r.ue(); _ = try r.ue()
                _ = try r.u(sps.log2MaxFrameNum)
                if ty == 5 { _ = try r.ue() }
                return (try r.u(sps.log2MaxPocLsb), ty == 5)
            }
            guard n > 0 else { break }
            p = h + n
        }
        throw Bail(why: "슬라이스를 찾지 못함 (샘플 \(sample))")
    }

    /// 디코딩 순서의 샘플마다 표시 순서 번호 (IDR 마다 POC 로 정렬)
    static func displayOrder(url: URL, track vt: AVAssetTrack, format fd: CMFormatDescription) throws -> (disp: [Int], offsets: [Int64], sizes: [Int], sync: [Bool], durations: [CMTime], firstDTS: CMTime) {
        guard CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_H264 else { throw Bail(why: "H.264 아님") }
        var sp: UnsafePointer<UInt8>?; var sl = 0; var cnt = 0; var nalLen: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &sp, parameterSetSizeOut: &sl,
                                                                 parameterSetCountOut: &cnt, nalUnitHeaderLengthOut: &nalLen) == noErr, let sp, nalLen == 4
        else { throw Bail(why: "SPS 없음") }
        let sps = try parseSPS(Array(UnsafeBufferPointer(start: sp, count: sl)))
        guard let cur = vt.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw Bail(why: "샘플 커서 없음") }
        let fh = try FileHandle(forReadingFrom: url); defer { try? fh.close() }
        var pocs: [Int] = [], idrs: [Bool] = [], offs: [Int64] = [], sizes: [Int] = [], syncs: [Bool] = [], durs: [CMTime] = []
        let firstDTS = cur.decodeTimeStamp
        repeat {
            let so = cur.currentSampleStorageRange
            guard so.offset >= 0, so.length > 0 else { throw Bail(why: "샘플 위치 없음") }
            offs.append(so.offset); sizes.append(Int(so.length)); durs.append(cur.currentSampleDuration)
            syncs.append(cur.currentSampleSyncInfo.sampleIsFullSync.boolValue)
            try fh.seek(toOffset: UInt64(so.offset))
            let buf = [UInt8](try fh.read(upToCount: min(Int(so.length), 4096)) ?? Data())
            var p = 0, got = false
            while p + 4 < buf.count {
                let n = Int(buf[p]) << 24 | Int(buf[p + 1]) << 16 | Int(buf[p + 2]) << 8 | Int(buf[p + 3]); let h = p + 4
                let ty = Int(buf[h] & 0x1f)
                if ty == 1 || ty == 5 {
                    var r = Bits(buf[(h + 1)..<min(h + 1 + 64, buf.count)])
                    _ = try r.ue(); _ = try r.ue(); _ = try r.ue()
                    _ = try r.u(sps.log2MaxFrameNum)
                    if ty == 5 { _ = try r.ue() }
                    pocs.append(try r.u(sps.log2MaxPocLsb)); idrs.append(ty == 5); got = true; break
                }
                guard n > 0 else { break }
                p = h + n
            }
            guard got else { throw Bail(why: "슬라이스를 찾지 못함 (샘플 \(pocs.count))") }
        } while cur.stepInDecodeOrder(byCount: 1) == 1
        guard idrs.first == true else { throw Bail(why: "IDR 로 시작하지 않음") }
        // POC 상위 비트 + IDR 구간마다 표시 순서
        let m = 1 << sps.log2MaxPocLsb
        var pm = 0, prev = 0, full: [Int] = []
        for (i, l) in pocs.enumerated() {
            if idrs[i] { pm = 0; prev = 0 }
            if l < prev && prev - l >= m / 2 { pm += m } else if l > prev && l - prev > m / 2 { pm -= m }
            full.append(pm + l); prev = l
        }
        var disp = [Int](repeating: 0, count: full.count), s = 0
        func flush(_ e: Int) { for (k, i) in (s..<e).sorted(by: { full[$0] < full[$1] }).enumerated() { disp[i] = s + k }; s = e }
        for i in 1..<full.count where idrs[i] { flush(i) }
        flush(full.count)
        return (disp, offs, sizes, syncs, durs, firstDTS)
    }

    /// 참조 영상을 만든다 (메모리 안). 영상은 원본 바이트를 가리키고, 소리는 원본 트랙을 그대로 (복사 없음)
    static func build(url: URL) async throws -> AVMutableMovie {
        let t0 = Date()
        let src = AVMovie(url: url)
        guard let vt = try await src.loadTracks(withMediaType: .video).first,
              let fd = try await vt.load(.formatDescriptions).first else { throw Bail(why: "영상 트랙 없음") }
        let o = try displayOrder(url: url, track: vt, format: fd)
        let n = o.disp.count
        let dur = o.durations[0]
        guard dur.isNumeric, dur.value > 0, o.durations.allSatisfy({ $0 == dur }) else { throw Bail(why: "프레임 길이가 일정하지 않음") }
        let k = (0..<n).map { $0 - o.disp[$0] }.max() ?? 0      // 표시가 디코딩보다 앞서지 않게 미는 장 수
        let ts = try await vt.load(.naturalTimeScale)
        let m = AVMutableMovie(); m.timescale = ts
        guard let mv = m.addMutableTrack(withMediaType: .video, copySettingsFrom: vt) else { throw Bail(why: "트랙을 만들지 못함") }
        for i in 0..<n {
            var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: CMTimeMultiply(dur, multiplier: Int32(o.disp[i] + k)),
                                            decodeTimeStamp: CMTimeMultiply(dur, multiplier: Int32(i)))
            var size = o.sizes[i]; var sb: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fd,
                                       sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                       sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { throw Bail(why: "샘플을 만들지 못함") }
            CMSetAttachment(sb, key: kCMSampleBufferAttachmentKey_SampleReferenceURL, value: url as CFURL, attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
            CMSetAttachment(sb, key: kCMSampleBufferAttachmentKey_SampleReferenceByteOffset, value: NSNumber(value: o.offsets[i]), attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
            if !o.sync[i], let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
                let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            try mv.append(sb, decodeTime: nil, presentationTime: nil)
        }
        // 원본의 편집 목록: 원본은 미디어 시각 S(디코딩 순서 시각) 부터 영화 시각 T 에 보여 줬다. 같은 자리에 표시 순서 영상을 놓는다
        let segs = try await vt.load(.segments).filter { !$0.isEmpty }
        let s0 = segs.first?.timeMapping
        let skip = s0.map { CMTimeSubtract($0.source.start, o.firstDTS) } ?? .zero      // 원본이 앞에서 건너뛴 만큼
        let at = s0?.target.start ?? .zero
        let total = CMTimeMultiply(dur, multiplier: Int32(n))
        let length = s0.map { CMTimeMinimum($0.source.duration, CMTimeSubtract(total, skip)) } ?? total
        let media = CMTimeRange(start: CMTimeAdd(CMTimeMultiply(dur, multiplier: Int32(k)), skip), duration: length)
        try mv.insertMediaTimeRange(media, into: CMTimeRange(start: at, duration: length))
        if let a = try await src.loadTracks(withMediaType: .audio).first, let ma = m.addMutableTrack(withMediaType: .audio, copySettingsFrom: a) {
            try ma.insertTimeRange(try await a.load(.timeRange), of: a, at: try await a.load(.timeRange).start, copySampleData: false)
        }
        if ProcessInfo.processInfo.environment["HIW_TRACE"] != nil { print(String(format: "retime movie: %d 샘플, 밀기 %d, 건너뜀 %.3fs, %.2fs", n, k, skip.seconds, Date().timeIntervalSince(t0))) }
        return m
    }
}
