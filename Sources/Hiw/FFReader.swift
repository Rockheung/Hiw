import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

struct FFError: LocalizedError {
    let errorDescription: String?
    init(_ what: String, _ code: Int32 = 0) {
        if code == 0 { errorDescription = what; return }
        var buf = [CChar](repeating: 0, count: 128)
        av_strerror(code, &buf, buf.count)
        errorDescription = "\(what): \(String(cString: buf))"
    }
}

/// 분석 시간 제한. 인덱스가 없는 영상(스트리밍 청크를 이어붙인 파일 등)은 스트림 정보를 알아내려고 파일 전체를 훑어
/// 멈춘 것처럼 오래 걸린다 → 분석량과 벽시계 시간을 묶고, 넘으면 분석을 건너뛴다.
final class FFDeadline {
    static let probeBytes = "8M", probeMicros = "8000000"
    static var seconds: Double {
        if let e = Double(ProcessInfo.processInfo.environment["HIW_PROBE_TIMEOUT"] ?? "") { return e }
        let v = UserDefaults.standard.double(forKey: "probe.timeout")
        return v > 0 ? v : 8
    }
    var limit = Date().addingTimeInterval(FFDeadline.seconds)      // 열기+스트림 분석 제한
    /// 지금부터 sec 초 (기본 8초) 안에 끝나야 한다
    func arm(_ sec: Double = FFDeadline.seconds) { limit = Date().addingTimeInterval(sec) }
    /// 제한 해제 — 분석이 끝난 뒤의 탐색·디코딩은 오래 걸려도 된다
    func disarm() { limit = .distantFuture }
    var expired: Bool { Date() > limit }
}

struct FFSkip: LocalizedError {
    let errorDescription: String? = "인덱스가 없거나 분석이 오래 걸리는 영상이라 분석을 건너뜁니다"
}

/// 열린 컨테이너 (demuxer). 스레드 하나에서만 사용한다.
class FFInput {
    var fmt: UnsafeMutablePointer<AVFormatContext>?
    let deadline = FFDeadline()

    init(_ url: URL) throws {
        var f = avformat_alloc_context()
        // 시간이 지나면 읽기를 중단시키는 콜백 (open / find_stream_info / read_frame 모두에 적용)
        f!.pointee.interrupt_callback = AVIOInterruptCB(callback: { ctx in
            Unmanaged<FFDeadline>.fromOpaque(ctx!).takeUnretainedValue().expired ? 1 : 0
        }, opaque: Unmanaged.passUnretained(deadline).toOpaque())
        var opts: OpaquePointer?
        av_dict_set(&opts, "probesize", FFDeadline.probeBytes, 0)
        av_dict_set(&opts, "analyzeduration", FFDeadline.probeMicros, 0)
        var rc = avformat_open_input(&f, url.path, nil, &opts)
        av_dict_free(&opts)
        guard rc >= 0, f != nil else { throw deadline.expired ? FFSkip() : FFError("파일을 열지 못했습니다", rc) }
        fmt = f
        rc = avformat_find_stream_info(f, nil)
        guard rc >= 0 else { avformat_close_input(&fmt); throw deadline.expired ? FFSkip() : FFError("스트림 정보를 읽지 못했습니다", rc) }
        deadline.disarm()          // 분석 이후(탐색·디코딩)에는 제한하지 않는다
    }
    deinit { avformat_close_input(&fmt) }
    /// 인덱스(총 길이)가 없는 컨테이너인가 — 패킷을 끝까지 훑지 않고는 길이·키프레임을 알 수 없다
    var hasNoIndex: Bool { fmt!.pointee.duration == hiw_NOPTS || fmt!.pointee.duration <= 0 }

    var streamCount: Int { Int(fmt!.pointee.nb_streams) }
    func stream(_ i: Int) -> UnsafeMutablePointer<AVStream> { fmt!.pointee.streams[i]! }
    /// 대표 스트림 번호 (첨부 그림은 영상으로 치지 않는다). 없으면 nil.
    func best(_ type: AVMediaType) -> Int? {
        let i = av_find_best_stream(fmt, type, -1, -1, nil, 0)
        guard i >= 0, stream(Int(i)).pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { return nil }
        return Int(i)
    }
    func timeBase(_ i: Int) -> Double { av_q2d(stream(i).pointee.time_base) }
    var startTime: Double { fmt!.pointee.start_time == hiw_NOPTS ? 0 : Double(fmt!.pointee.start_time) / Double(AV_TIME_BASE) }
    var duration: Double { fmt!.pointee.duration == hiw_NOPTS ? 0 : Double(fmt!.pointee.duration) / Double(AV_TIME_BASE) }
    /// 이 스트림의 패킷만 읽도록 설정
    func only(_ index: Int) {
        for i in 0..<streamCount { stream(i).pointee.discard = i == index ? AVDISCARD_DEFAULT : AVDISCARD_ALL }
    }
    func seek(stream i: Int, to t: Double) {
        av_seek_frame(fmt, Int32(i), Int64((t / timeBase(i)).rounded()), AVSEEK_FLAG_BACKWARD)
    }
}

/// 스트림 하나의 디코더
final class FFDecoder {
    var ctx: UnsafeMutablePointer<AVCodecContext>?
    var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
    private var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
    private var draining = false
    let input: FFInput
    let index: Int
    private(set) var hardware = false       // VideoToolbox 디코딩을 요청했는가

    /// 하드웨어 디코딩 대상 (이 맥 칩이 지원하는 것). AV1 은 M1/M2 에 하드웨어가 없어 dav1d 로.
    static let hwCodecs: Set<UInt32> = [AV_CODEC_ID_H264.rawValue, AV_CODEC_ID_HEVC.rawValue, AV_CODEC_ID_VP9.rawValue, AV_CODEC_ID_PRORES.rawValue]
    /// 설정·환경변수로 끌 수 있다 (비교 시험용 HIW_HW=0)
    static var hardwareEnabled: Bool {
        if let e = ProcessInfo.processInfo.environment["HIW_HW"] { return e != "0" }
        return UserDefaults.standard.object(forKey: "decode.hardware") as? Bool ?? true
    }
    nonisolated(unsafe) private static let hwDevice: UnsafeMutablePointer<AVBufferRef>? = {
        var dev: UnsafeMutablePointer<AVBufferRef>?
        return av_hwdevice_ctx_create(&dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 ? dev : nil
    }()

    /// preferHardware: 실시간 재생처럼 '빠르기'보다 'CPU 를 덜 쓰는 것'이 중요한 곳에서만 켠다.
    /// (측정: 4K 에서 하드웨어는 CPU 를 약 1/10 만 쓰지만, 한 번에 한 프레임씩 처리해 처리량이 소프트웨어의 1/4~1/8)
    init(_ input: FFInput, stream index: Int, preferHardware: Bool = false) throws {
        self.input = input; self.index = index
        let par = input.stream(index).pointee.codecpar!
        // AV1 은 libdav1d 를 명시 (FFmpeg 내장 av1 디코더는 하드웨어 전용)
        var codec: UnsafePointer<AVCodec>? = par.pointee.codec_id == AV_CODEC_ID_AV1 ? avcodec_find_decoder_by_name("libdav1d") : nil
        if codec == nil { codec = avcodec_find_decoder(par.pointee.codec_id) }
        guard let codec else { throw FFError("디코더가 없는 코덱입니다") }
        ctx = avcodec_alloc_context3(codec)
        avcodec_parameters_to_context(ctx, par)
        ctx!.pointee.pkt_timebase = input.stream(index).pointee.time_base
        // 하드웨어(VideoToolbox, 칩의 미디어 엔진)로 디코딩할 수 있는 코덱은 그쪽으로. 실패하면 FFmpeg 가 소프트웨어로 되돌아간다.
        if preferHardware, par.pointee.codec_type == AVMEDIA_TYPE_VIDEO, Self.hardwareEnabled, Self.hwCodecs.contains(par.pointee.codec_id.rawValue),
           let dev = Self.hwDevice {
            hiw_use_hw(ctx, dev)
            hardware = true
        } else {
            ctx!.pointee.thread_count = 0
        }
        let rc = avcodec_open2(ctx, codec, nil)
        guard rc >= 0 else { throw FFError("디코더를 열지 못했습니다", rc) }
    }
    deinit { avcodec_free_context(&ctx); av_frame_free(&frame); av_packet_free(&packet) }

    func seek(to t: Double) {
        input.seek(stream: index, to: t)
        avcodec_flush_buffers(ctx)
        draining = false
    }

    /// 다음 프레임. 끝이면 nil. 반환한 프레임은 다음 호출 전까지만 유효하다.
    func next() -> (pts: Double, frame: UnsafeMutablePointer<AVFrame>)? {
        while true {
            let rc = avcodec_receive_frame(ctx, frame)
            if rc >= 0 {
                let ts = frame!.pointee.best_effort_timestamp
                return (ts == hiw_NOPTS ? -1 : Double(ts) * input.timeBase(index), frame!)
            }
            if rc != hiw_AVERROR_EAGAIN || draining { return nil }
            if av_read_frame(input.fmt, packet) < 0 {
                draining = true
                avcodec_send_packet(ctx, nil)
                continue
            }
            if packet!.pointee.stream_index == Int32(index) { avcodec_send_packet(ctx, packet) }   // 깨진 패킷은 건너뛴다
            av_packet_unref(packet)
        }
    }
}

/// 디코딩한 프레임 → 축소·회전된 NV12 CVPixelBuffer
final class FFScaler {
    private var sws: OpaquePointer?
    private var out: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
    private var key: (Int32, Int32, Int32) = (0, 0, 0)
    let width: Int, height: Int        // 회전 전 출력 크기
    let rotation: Int                  // 시계 방향 0/90/180/270
    private var rotator: VTPixelRotationSession?
    private var transfer: VTPixelTransferSession?     // 하드웨어 프레임 축소·형식 변환 (GPU)

    /// maxWidth: 표시(회전 반영) 폭의 상한
    init(sourceWidth w: Int, sourceHeight h: Int, rotation: Int, maxWidth: Int) {
        self.rotation = rotation
        let swapped = rotation % 180 != 0
        let dw = swapped ? h : w, dh = swapped ? w : h
        let ow = max(2, min(maxWidth, dw) & ~1)
        let oh = max(2, Int((Double(dh) * Double(ow) / Double(dw)).rounded()) & ~1)
        width = swapped ? oh : ow; height = swapped ? ow : oh
        if rotation != 0 {
            VTPixelRotationSessionCreate(nil, &rotator)
            if let rotator {
                let r = rotation == 90 ? kVTRotation_CW90 : rotation == 180 ? kVTRotation_180 : kVTRotation_CCW90
                VTSessionSetProperty(rotator, key: kVTPixelRotationPropertyKey_Rotation, value: r)
            }
        }
    }
    deinit { sws_freeContext(sws); av_frame_free(&out) }
    var displayWidth: Int { rotation % 180 == 0 ? width : height }
    var displayHeight: Int { rotation % 180 == 0 ? height : width }

    func convert(_ f: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        if let raw = hiw_hw_buffer(f) { return convertHardware(Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()) }
        let k = (f.pointee.width, f.pointee.height, f.pointee.format)
        if sws == nil || k != key {
            sws_freeContext(sws)
            sws = sws_alloc_context()
            let p = UnsafeMutableRawPointer(sws!)
            av_opt_set_int(p, "srcw", Int64(k.0), 0); av_opt_set_int(p, "srch", Int64(k.1), 0)
            av_opt_set_int(p, "src_format", Int64(k.2), 0)
            av_opt_set_int(p, "dstw", Int64(width), 0); av_opt_set_int(p, "dsth", Int64(height), 0)
            av_opt_set_int(p, "dst_format", Int64(AV_PIX_FMT_NV12.rawValue), 0)
            av_opt_set_int(p, "sws_flags", Int64(SWS_FAST_BILINEAR), 0)
            av_opt_set_int(p, "threads", 0, 0)          // 축소가 병목이 되지 않게 멀티 스레드
            guard sws_init_context(sws, nil, nil) >= 0 else { sws_freeContext(sws); sws = nil; return nil }
            key = k
        }
        av_frame_unref(out)
        out!.pointee.width = Int32(width); out!.pointee.height = Int32(height); out!.pointee.format = AV_PIX_FMT_NV12.rawValue
        guard sws_scale_frame(sws, out, f) >= 0, let pb = Self.buffer(width, height) else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let planes = [out!.pointee.data.0, out!.pointee.data.1]
        let strides = [Int(out!.pointee.linesize.0), Int(out!.pointee.linesize.1)]
        for p in 0..<2 {
            guard let src = planes[p], let dst = CVPixelBufferGetBaseAddressOfPlane(pb, p) else { continue }
            let ds = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
            for y in 0..<(p == 0 ? height : height / 2) { memcpy(dst + y * ds, src + y * strides[p], width) }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let hd = f.pointee.colorspace != AVCOL_SPC_BT470BG && f.pointee.colorspace != AVCOL_SPC_SMPTE170M
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        guard let rotator, rotation != 0, let turned = Self.buffer(displayWidth, displayHeight) else { return pb }
        guard VTPixelRotationSessionRotateImage(rotator, pb, turned) == noErr else { return pb }
        CVBufferPropagateAttachments(pb, turned)
        return turned
    }

    /// VideoToolbox 가 디코딩한 이미지 → 축소·8비트 NV12·회전. CPU 복사 없이 GPU 에서 처리한다.
    private func convertHardware(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal) }
        }
        guard let transfer, let pb = Self.buffer(width, height) else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: pb) == noErr else { return nil }
        guard let rotator, rotation != 0, let turned = Self.buffer(displayWidth, displayHeight) else { return pb }
        guard VTPixelRotationSessionRotateImage(rotator, pb, turned) == noErr else { return pb }
        CVBufferPropagateAttachments(pb, turned)
        return turned
    }

    private static func buffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb)
        return pb
    }
}

/// 영상 스트림 읽기: 열기 → 탐색 → 디코딩 → 축소를 한 객체로. 스레드 하나에서만 사용한다.
final class FFVideoReader {
    let input: FFInput
    let decoder: FFDecoder
    let scaler: FFScaler

    init(url: URL, maxWidth: Int, preferHardware: Bool = false) throws {
        input = try FFInput(url)
        guard let v = input.best(AVMEDIA_TYPE_VIDEO) else { throw FFError("영상 스트림이 없습니다") }
        input.only(v)
        decoder = try FFDecoder(input, stream: v, preferHardware: preferHardware)
        let par = input.stream(v).pointee.codecpar!.pointee
        scaler = FFScaler(sourceWidth: Int(par.width), sourceHeight: Int(par.height),
                          rotation: Self.rotation(input.stream(v)), maxWidth: maxWidth)
    }

    /// 디스플레이 행렬 → 시계 방향 회전각
    static func rotation(_ s: UnsafeMutablePointer<AVStream>) -> Int {
        let par = s.pointee.codecpar!.pointee
        guard let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
              let data = sd.pointee.data else { return 0 }
        let a = data.withMemoryRebound(to: Int32.self, capacity: 9) { av_display_rotation_get($0) }   // 반시계 각도
        guard a.isFinite else { return 0 }
        return ((Int((-a / 90).rounded()) % 4 + 4) % 4) * 90
    }

    /// start(pts) 이상인 첫 프레임부터 차례로 body 에 넘긴다. body 가 false 를 돌려주면 중단.
    func decode(from start: Double, _ body: (Double, UnsafeMutablePointer<AVFrame>) -> Bool) {
        var margin = 0.0
        while true {
            decoder.seek(to: start - margin)
            var first = true, retry = false
            while let (pts, f) = decoder.next() {
                // 탐색이 목표보다 뒤에 내려앉았으면 더 앞에서 다시
                if first, pts > start + 0.001, margin < 8 { retry = true; break }
                first = false
                if pts < start - 0.0005 { continue }
                if !body(pts, f) { return }
            }
            if !retry { return }
            margin = margin == 0 ? 1 : margin * 2
        }
    }

    /// t 이후 첫 프레임 하나
    func frame(at t: Double) -> CVPixelBuffer? {
        var r: CVPixelBuffer?
        decode(from: t) { _, f in r = scaler.convert(f); return false }
        return r
    }
}
