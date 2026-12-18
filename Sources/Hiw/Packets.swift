import CFFmpeg
import CoreVideo
import Foundation

// MARK: - 패킷 공급자 경계
//
// 디코더(하드웨어·소프트웨어)는 '파일'이 아니라 이 경계의 패킷만 본다. 지금 공급자는 FFmpeg(libavformat) 하나지만,
// 로드맵 3단계에서 Zig 컨테이너 파서를 같은 경계에 꽂고, 실패하면 FFmpeg 로 되돌아간다 (강건함 우선).

/// 공급자와 무관한 코덱 이름
enum VideoCodec: Equatable, Sendable {
    case h264, hevc, vp9, vp8, av1, prores, mpeg4, other(String)
}

/// 영상 스트림 정보. 색 정보 값은 ITU-T H.273 코드 (FFmpeg 의 AVColorPrimaries 등과 같은 번호).
struct VideoStreamInfo: Sendable {
    var codec: VideoCodec
    var codecName: String            // 표시용 (h264, vp9 …)
    var width: Int, height: Int      // 회전 전 (코딩된) 크기
    var rotation: Int                // 시계 방향 0/90/180/270
    var extradata: Data              // avcC / hvcC / 코덱 설정 (없으면 빈 값)
    var profile: Int32 = -1, level: Int32 = -1
    var bitDepth: Int = 8
    var fullRange = false
    var primaries: Int32 = 2, transfer: Int32 = 2, matrix: Int32 = 2      // 2 = 미지정
    var bitRate: Int64 = 0
    var frameRate: Double = 0        // 평균 프레임레이트 (모르면 0)
    var reorderDelay: Int = 0        // 디코더가 순서를 바꿔 내보내는 장 수 (B 프레임, SPS 기준. 0 = 바꾸지 않음)
    var displayWidth: Int { rotation % 180 == 0 ? width : height }
    var displayHeight: Int { rotation % 180 == 0 ? height : width }
}

/// 압축된 영상 패킷 하나 (시각은 초. 모르면 nil)
struct VideoPacket: Sendable {
    let data: Data
    let pts: Double?
    let dts: Double?
    let key: Bool
}

protocol VideoPacketSource: AnyObject {
    var info: VideoStreamInfo { get }
    var startTime: Double { get }
    /// 총 길이. 인덱스가 없어 모르면 nil
    var duration: Double? { get }
    /// t 이하의 키프레임 근처로 옮긴다 (이후 read() 는 그 뒤 패킷부터)
    func seek(to t: Double)
    /// 다음 영상 패킷. 끝이거나 읽기 오류면 nil
    func read() -> VideoPacket?
    /// 읽기 시간 제한 (인덱스 없는 큰 파일을 끝까지 훑는 것을 막는다). 넘으면 read() 가 nil, timedOut 이 true
    func limitReads(seconds: Double)
    func unlimitReads()
    var timedOut: Bool { get }
    /// 탐색이 정확한가 (색인 없이 빠르게 연 입력이면 false → 탐색이 앞쪽에 내려앉아 앞에서부터 읽게 된다)
    var preciseSeek: Bool { get }
}

/// 공급자 열기. 지금은 FFmpeg 하나 (장차: Zig 파서 → 실패하면 FFmpeg).
func openVideoSource(_ url: URL, timeout: Double? = FFDeadline.seconds) throws -> VideoPacketSource {
    try FFPacketSource(url, timeout: timeout)
}

// MARK: - FFmpeg 공급자

final class FFPacketSource: VideoPacketSource {
    private let input: FFInput
    private let stream: Int
    private let tb: Double
    private var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
    let info: VideoStreamInfo

    init(_ url: URL, timeout: Double? = FFDeadline.seconds) throws {
        input = try FFInput(url, timeout: timeout)
        guard let v = input.best(AVMEDIA_TYPE_VIDEO) else { throw FFError("영상 스트림이 없습니다") }
        input.only(v); stream = v
        tb = input.timeBase(v)
        let st = input.stream(v), p = st.pointee.codecpar!.pointee
        let codec: VideoCodec
        switch p.codec_id {
        case AV_CODEC_ID_H264: codec = .h264
        case AV_CODEC_ID_HEVC: codec = .hevc
        case AV_CODEC_ID_VP9: codec = .vp9
        case AV_CODEC_ID_VP8: codec = .vp8
        case AV_CODEC_ID_AV1: codec = .av1
        case AV_CODEC_ID_PRORES: codec = .prores
        case AV_CODEC_ID_MPEG4: codec = .mpeg4
        default: codec = .other(String(cString: avcodec_get_name(p.codec_id)))
        }
        info = VideoStreamInfo(
            codec: codec, codecName: String(cString: avcodec_get_name(p.codec_id)),
            width: Int(p.width), height: Int(p.height), rotation: Self.rotation(st),
            extradata: p.extradata.map { Data(bytes: $0, count: Int(p.extradata_size)) } ?? Data(),
            profile: p.profile, level: p.level,
            bitDepth: Int(av_pix_fmt_desc_get(AVPixelFormat(rawValue: p.format))?.pointee.comp.0.depth ?? 8),
            fullRange: p.color_range == AVCOL_RANGE_JPEG,
            primaries: Int32(p.color_primaries.rawValue), transfer: Int32(p.color_trc.rawValue), matrix: Int32(p.color_space.rawValue),
            bitRate: p.bit_rate > 0 ? p.bit_rate : input.fmt!.pointee.bit_rate,
            frameRate: Self.rate(st.pointee.avg_frame_rate) > 0 ? Self.rate(st.pointee.avg_frame_rate) : Self.rate(st.pointee.r_frame_rate),
            reorderDelay: Int(p.video_delay))
    }
    private static func rate(_ r: AVRational) -> Double { r.num > 0 && r.den > 0 ? Double(r.num) / Double(r.den) : 0
    }
    deinit { av_packet_free(&packet) }

    var startTime: Double { input.startTime }
    var duration: Double? { input.hasNoIndex ? nil : input.duration }

    func seek(to t: Double) { input.seek(stream: stream, to: t) }

    func read() -> VideoPacket? {
        while true {
            guard av_read_frame(input.fmt, packet) >= 0 else { return nil }
            defer { av_packet_unref(packet) }
            let p = packet!.pointee
            guard p.stream_index == Int32(stream), let d = p.data, p.size > 0 else { continue }
            return VideoPacket(data: Data(bytes: d, count: Int(p.size)),
                               pts: p.pts == hiw_NOPTS ? nil : Double(p.pts) * tb,
                               dts: p.dts == hiw_NOPTS ? nil : Double(p.dts) * tb,
                               key: p.flags & AV_PKT_FLAG_KEY != 0)
        }
    }

    func limitReads(seconds: Double) { input.deadline.arm(seconds) }
    func unlimitReads() { input.deadline.disarm() }
    var timedOut: Bool { input.deadline.expired }
    var preciseSeek: Bool { !input.fast }

    /// 디스플레이 행렬 → 시계 방향 회전각
    static func rotation(_ s: UnsafeMutablePointer<AVStream>) -> Int {
        let par = s.pointee.codecpar!.pointee
        guard let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
              let data = sd.pointee.data else { return 0 }
        let a = data.withMemoryRebound(to: Int32.self, capacity: 9) { av_display_rotation_get($0) }   // 반시계 각도
        guard a.isFinite else { return 0 }
        return ((Int((-a / 90).rounded()) % 4 + 4) % 4) * 90
    }
}

// MARK: - 소프트웨어 디코더 (공급자의 패킷만 받는다)

/// 스트림 정보로 FFmpeg 디코더를 열고, 우리 패킷을 넣는다. 시각은 마이크로초 단위로 주고받는다.
final class SoftwareVideoDecoder {
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
    private var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
    private static let tbDen: Int32 = 1_000_000

    /// threads: 디코딩 스레드 수 (0 = 코어 수만큼)
    /// hardware: FFmpeg 의 VideoToolbox 가속 (디코더의 순서 맞춤·참조 관리는 FFmpeg, 픽셀 디코딩은 하드웨어). 프레임은 CVPixelBuffer (data[3])
    init(_ info: VideoStreamInfo, threads: Int = 0, hardware: Bool = false) throws {
        let id: AVCodecID
        switch info.codec {
        case .h264: id = AV_CODEC_ID_H264
        case .hevc: id = AV_CODEC_ID_HEVC
        case .vp9: id = AV_CODEC_ID_VP9
        case .vp8: id = AV_CODEC_ID_VP8
        case .av1: id = AV_CODEC_ID_AV1
        case .prores: id = AV_CODEC_ID_PRORES
        case .mpeg4: id = AV_CODEC_ID_MPEG4
        case .other(let name): id = avcodec_descriptor_get_by_name(name)?.pointee.id ?? AV_CODEC_ID_NONE
        }
        // AV1 은 libdav1d 를 명시 (FFmpeg 내장 av1 디코더는 하드웨어 전용)
        var codec: UnsafePointer<AVCodec>? = id == AV_CODEC_ID_AV1 ? avcodec_find_decoder_by_name("libdav1d") : nil
        if codec == nil { codec = avcodec_find_decoder(id) }
        guard let codec else { throw FFError("디코더가 없는 코덱입니다 (\(info.codecName))") }
        ctx = avcodec_alloc_context3(codec)
        guard let c = ctx else { throw FFError("디코더를 만들지 못했습니다") }
        c.pointee.width = Int32(info.width); c.pointee.height = Int32(info.height)
        c.pointee.profile = info.profile; c.pointee.level = info.level
        c.pointee.color_range = info.fullRange ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
        c.pointee.color_primaries = AVColorPrimaries(rawValue: UInt32(info.primaries))
        c.pointee.color_trc = AVColorTransferCharacteristic(rawValue: UInt32(info.transfer))
        c.pointee.colorspace = AVColorSpace(rawValue: UInt32(info.matrix))
        if !info.extradata.isEmpty {
            let n = info.extradata.count
            let buf = av_mallocz(n + Int(AV_INPUT_BUFFER_PADDING_SIZE))!.assumingMemoryBound(to: UInt8.self)
            info.extradata.copyBytes(to: buf, count: n)
            c.pointee.extradata = buf; c.pointee.extradata_size = Int32(n)
        }
        c.pointee.thread_count = Int32(threads)
        c.pointee.pkt_timebase = AVRational(num: 1, den: Self.tbDen)
        if hardware {
            var dev: UnsafeMutablePointer<AVBufferRef>?
            if av_hwdevice_ctx_create(&dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 { c.pointee.hw_device_ctx = dev }
        }
        let rc = avcodec_open2(c, codec, nil)
        guard rc >= 0 else { throw FFError("디코더를 열지 못했습니다", rc) }
    }
    deinit { avcodec_free_context(&ctx); av_frame_free(&frame); av_packet_free(&packet) }

    func flush() { avcodec_flush_buffers(ctx) }

    /// 패킷 하나를 넣고 나오는 프레임을 차례로 emit 에 넘긴다 (nil = 끝: 남은 프레임을 모두 내보냄).
    /// emit 이 false 를 돌려주면 멈추고 false 반환. 깨진 패킷은 건너뛴다 (강건함).
    @discardableResult
    func decode(_ p: VideoPacket?, emit: (Double, UnsafeMutablePointer<AVFrame>) -> Bool) -> Bool {
        if let p {
            av_packet_unref(packet)
            guard av_new_packet(packet, Int32(p.data.count)) >= 0 else { return true }
            p.data.copyBytes(to: packet!.pointee.data, count: p.data.count)
            packet!.pointee.pts = p.pts.map { Int64(($0 * Double(Self.tbDen)).rounded()) } ?? hiw_NOPTS
            packet!.pointee.dts = p.dts.map { Int64(($0 * Double(Self.tbDen)).rounded()) } ?? hiw_NOPTS
            if p.key { packet!.pointee.flags |= AV_PKT_FLAG_KEY }
            var rc = avcodec_send_packet(ctx, packet)
            while rc == hiw_AVERROR_EAGAIN {            // 디코더가 가득 참: 먼저 꺼내고 다시
                if !drain(emit) { return false }
                rc = avcodec_send_packet(ctx, packet)
            }
        } else {
            avcodec_send_packet(ctx, nil)
        }
        return drain(emit)
    }

    private func drain(_ emit: (Double, UnsafeMutablePointer<AVFrame>) -> Bool) -> Bool {
        while avcodec_receive_frame(ctx, frame) >= 0 {
            let ts = frame!.pointee.best_effort_timestamp
            if !emit(ts == hiw_NOPTS ? -1 : Double(ts) / Double(Self.tbDen), frame!) { return false }
        }
        return true
    }
}

/// 시간표 보정: B 프레임(순서 바꿈)이 있는 H.264/HEVC 인데 mp4 에 ctts(표시 시각 오프셋)가 없어 모든 패킷의 pts == dts 인 파일.
/// 컨테이너 시각이 디코딩 순서라 AVFoundation(QuickTime)은 디코딩 순서대로 보여 준다 ('두 장 앞, 한 장 뒤'로 떨린다).
/// 이런 파일은 FFmpeg 경로로 열고, 디코더가 표시 순서로 내보내는 프레임에 시각을 다시 매긴다 (키프레임 시각부터 일정 간격).
/// 키프레임(IDR)은 구간에서 디코딩·표시 모두 첫 장이라 색인(패킷 시각)의 구간 경계는 그대로 맞다.
enum TimestampRepair {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Double] = [:]      // 경로 → 프레임 간격 (0 = 보정 필요 없음)

    /// 보정이 필요하면 프레임 간격(초), 아니면 nil. 파일마다 한 번만 살펴보고 기억한다.
    static func step(for url: URL, using source: VideoPacketSource? = nil) -> Double? {
        lock.lock(); let c = cache[url.path]; lock.unlock()
        if let c { return c > 0 ? c : nil }
        let src = source ?? (try? FFPacketSource(url))
        let r = src.flatMap { detect($0) }
        lock.lock(); cache[url.path] = r ?? 0; lock.unlock()
        return r
    }
    /// 이미 살펴본 결과 (살펴보지 않았으면 false)
    static func known(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return (cache[url.path] ?? 0) > 0 }

    /// 순서를 바꾸는 스트림인데 앞 60 패킷이 모두 pts == dts 이고 디코딩 순서로 늘어나기만 하면 보정 대상. 읽은 뒤 처음으로 되돌린다.
    static func detect(_ s: VideoPacketSource) -> Double? {
        let i = s.info
        guard i.codec == .h264 || i.codec == .hevc, i.reorderDelay > 0 else { return nil }
        s.seek(to: s.startTime)
        defer { s.seek(to: s.startTime) }
        var ts: [Double] = []
        while ts.count < 60, let p = s.read() {
            guard let pts = p.pts, let dts = p.dts, abs(pts - dts) < 1e-9 else { return nil }      // 표시 시각이 따로 있다: 정상
            if let last = ts.last, pts <= last { return nil }
            ts.append(pts)
        }
        guard ts.count >= 8 else { return nil }
        let gaps = zip(ts.dropFirst(), ts).map { $0 - $1 }.sorted()
        let step = gaps[gaps.count / 2]
        return step > 0 ? step : nil
    }
}

/// 소프트웨어 영상 읽기: 공급자 → 소프트웨어 디코더 → swscale 축소·회전. 스레드 하나에서만 사용한다.
final class SoftwareVideoReader {
    let source: VideoPacketSource
    let decoder: SoftwareVideoDecoder
    let scaler: FFScaler

    /// hardware: 시간표 보정 파일이면 FFmpeg 의 VideoToolbox 가속으로 디코딩한다 (FFmpeg 이 표시 순서로 내보내므로 보정이 그대로 맞다).
    /// 보정 파일은 직접 VideoToolbox 경로(HWVideoReader)를 못 쓰므로 (컨테이너 시각대로 내보낸다) 대신 이것으로 하드웨어를 쓴다.
    init(url: URL, maxWidth: Int, openTimeout: Double? = FFDeadline.seconds, threads: Int = 0, hardware: Bool = false) throws {
        source = try openVideoSource(url, timeout: openTimeout)
        retime = TimestampRepair.step(for: url, using: source)
        let hw = hardware && retime != nil && HWVideoReader.enabled && GPUScaler.shared.available
        decoder = try SoftwareVideoDecoder(source.info, threads: threads, hardware: hw)
        scaler = FFScaler(sourceWidth: source.info.width, sourceHeight: source.info.height, rotation: source.info.rotation, maxWidth: maxWidth)
    }
    /// 디코딩한 프레임 → 출력 크기·회전의 NV12. 하드웨어 프레임(VideoToolbox)은 GPU 로 줄이고, 아니면 swscale
    func image(_ f: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let raw = f.pointee.data.3 {
            let pb = Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var out: CVPixelBuffer?
            GPUScaler.shared.scale(pb, width: scaler.width, height: scaler.height) { out = $0; done.signal() }
            done.wait()
            return out.map { scaler.rotate($0) }
        }
        return scaler.convert(f)
    }
    /// 시간표 보정 (TimestampRepair): 프레임 간격. 있으면 디코더가 내보내는 순서대로 키프레임 시각부터 이 간격으로 시각을 매긴다
    let retime: Double?
    /// 탐색 직후부터: 첫 패킷(키프레임) 시각 + 내보낸 장 수 × 간격
    private final class Clock { var base: Double?; var n = 0 }
    private func stamp(_ c: Clock, _ pts: Double) -> Double {
        guard let step = retime, let b = c.base else { return pts }
        defer { c.n += 1 }
        return b + Double(c.n) * step
    }

    /// start(pts) 이상인 첫 프레임부터 차례로 body 에 넘긴다. body 가 false 를 돌려주면 중단.
    /// 탐색이 목표보다 뒤에 내려앉으면 더 앞에서 다시 (최대 8초 앞까지).
    func decode(from start: Double, _ body: (Double, UnsafeMutablePointer<AVFrame>) -> Bool) {
        var margin = 0.0
        while true {
            source.seek(to: start - margin)
            decoder.flush()
            var first = true, retry = false, stop = false
            let clock = Clock()
            let emit: (Double, UnsafeMutablePointer<AVFrame>) -> Bool = { raw, f in
                let pts = self.stamp(clock, raw)
                if first, pts > start + 0.001, margin < 8 { retry = true; return false }
                first = false
                if pts < start - 0.0005 { return true }
                if !body(pts, f) { stop = true; return false }
                return true
            }
            while let p = source.read() {
                if clock.base == nil { clock.base = p.pts ?? p.dts }
                if !decoder.decode(p, emit: emit) { break }
            }
            if !retry && !stop { decoder.decode(nil, emit: emit) }      // 끝: 남은 프레임
            if !retry { return }
            margin = margin == 0 ? 1 : margin * 2
        }
    }

    /// 처음부터 끝까지 표시 순서대로 (미리보기 재생용)
    func play(_ body: (Double, UnsafeMutablePointer<AVFrame>) -> Bool) {
        source.seek(to: source.startTime)
        decoder.flush()
        var stop = false
        let clock = Clock()
        let emit: (Double, UnsafeMutablePointer<AVFrame>) -> Bool = { t, f in if !body(self.stamp(clock, t), f) { stop = true; return false }; return true }
        while !stop, let p = source.read() { if clock.base == nil { clock.base = p.pts ?? p.dts }; if !decoder.decode(p, emit: emit) { break } }
        if !stop { decoder.decode(nil, emit: emit) }
    }

    /// t 이후 첫 프레임 하나
    func frame(at t: Double) -> CVPixelBuffer? {
        var r: CVPixelBuffer?
        decode(from: t) { _, f in r = image(f); return false }
        return r
    }
}
