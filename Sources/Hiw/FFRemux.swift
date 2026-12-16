import CFFmpeg
import Foundation

/// 영상 패킷 복사 + (필요하면) 오디오 ALAC 변환으로 mov 를 쓴다.
enum FFRemux {
    static func run(_ src: URL, to dst: URL) throws {
        let input = try FFInput(src)
        input.fmt!.pointee.flags |= AVFMT_FLAG_GENPTS
        guard let v = input.best(AVMEDIA_TYPE_VIDEO) else { throw FFError("영상 스트림이 없습니다") }
        let vpar = input.stream(v).pointee.codecpar!
        let vc = String(cString: avcodec_get_name(vpar.pointee.codec_id))
        guard Converter.videoOK.contains(vc) else {
            throw FFError("영상 코덱 \(vc) 는 macOS 가 디코딩하지 못해, 비트를 보존한 복사로는 해결되지 않습니다")
        }
        let a = input.best(AVMEDIA_TYPE_AUDIO)
        for i in 0..<input.streamCount { input.stream(i).pointee.discard = (i == v || i == a) ? AVDISCARD_DEFAULT : AVDISCARD_ALL }

        var out: UnsafeMutablePointer<AVFormatContext>?
        var rc = avformat_alloc_output_context2(&out, nil, "mov", dst.path)
        guard rc >= 0, let out else { throw FFError("출력 형식을 만들지 못했습니다", rc) }
        defer { avio_closep(&out.pointee.pb); avformat_free_context(out) }

        guard let vout = avformat_new_stream(out, nil) else { throw FFError("출력 스트림 생성 실패") }
        avcodec_parameters_copy(vout.pointee.codecpar, vpar)
        // hevc 는 hvc1 태그여야 AVFoundation 이 읽는다
        vout.pointee.codecpar.pointee.codec_tag = vpar.pointee.codec_id == AV_CODEC_ID_HEVC ? fourcc("hvc1") : 0
        vout.pointee.time_base = input.stream(v).pointee.time_base

        var aout: UnsafeMutablePointer<AVStream>?
        var transcoder: ALACTranscoder?
        if let a {
            let apar = input.stream(a).pointee.codecpar!
            let ac = String(cString: avcodec_get_name(apar.pointee.codec_id))
            guard let s = avformat_new_stream(out, nil) else { throw FFError("출력 스트림 생성 실패") }
            aout = s
            if Converter.audioOK.contains(ac) || ac.hasPrefix("pcm_") {
                avcodec_parameters_copy(s.pointee.codecpar, apar)
                s.pointee.codecpar.pointee.codec_tag = 0
                s.pointee.time_base = input.stream(a).pointee.time_base
            } else {
                transcoder = try ALACTranscoder(input, stream: a, output: out, to: s)
            }
        }
        rc = avio_open(&out.pointee.pb, dst.path, AVIO_FLAG_WRITE)
        guard rc >= 0 else { throw FFError("출력 파일을 열지 못했습니다", rc) }
        var opts: OpaquePointer?
        av_dict_set(&opts, "movflags", "+faststart", 0)
        rc = avformat_write_header(out, &opts)
        av_dict_free(&opts)
        guard rc >= 0 else { throw FFError("변환 실패(헤더)", rc) }

        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var nextDts = hiw_NOPTS
        while av_read_frame(input.fmt, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let i = Int(packet!.pointee.stream_index)
            if i == a, let transcoder { try transcoder.feed(packet) ; continue }
            guard let target = i == v ? vout : (i == a ? aout : nil) else { continue }
            av_packet_rescale_ts(packet, input.stream(i).pointee.time_base, target.pointee.time_base)
            if i == v, packet!.pointee.duration > 0, packet!.pointee.pts != hiw_NOPTS {
                if packet!.pointee.dts == hiw_NOPTS {
                    packet!.pointee.dts = nextDts != hiw_NOPTS ? nextDts
                        : packet!.pointee.pts - Int64(vpar.pointee.video_delay) * packet!.pointee.duration
                }
                nextDts = packet!.pointee.dts + packet!.pointee.duration
            }
            packet!.pointee.stream_index = target.pointee.index
            packet!.pointee.pos = -1
            rc = av_interleaved_write_frame(out, packet)
            guard rc >= 0 else { throw FFError("변환 실패(쓰기)", rc) }
        }
        try transcoder?.finish()
        rc = av_write_trailer(out)
        guard rc >= 0 else { throw FFError("변환 실패(마무리)", rc) }
    }

    private static func fourcc(_ s: String) -> UInt32 { s.utf8.reversed().reduce(0) { $0 << 8 | UInt32($1) } }
}

/// 오디오 → ALAC (원본 채널·샘플레이트 유지, 16비트 이하는 16비트, 그 외는 24비트)
private final class ALACTranscoder {
    private let decoder: FFDecoder
    private var enc: UnsafeMutablePointer<AVCodecContext>?
    private var swr: OpaquePointer?
    private var fifo: OpaquePointer?
    private var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
    private var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
    private let out: UnsafeMutablePointer<AVFormatContext>
    private let stream: UnsafeMutablePointer<AVStream>
    private var pts: Int64 = -1

    init(_ input: FFInput, stream index: Int, output: UnsafeMutablePointer<AVFormatContext>, to s: UnsafeMutablePointer<AVStream>) throws {
        decoder = try FFDecoder(input, stream: index)
        out = output; stream = s
        guard let codec = avcodec_find_encoder(AV_CODEC_ID_ALAC) else { throw FFError("ALAC 인코더가 없습니다") }
        enc = avcodec_alloc_context3(codec)
        let d = decoder.ctx!
        let bytes = av_get_bytes_per_sample(d.pointee.sample_fmt)
        enc!.pointee.sample_fmt = bytes <= 2 ? AV_SAMPLE_FMT_S16P : AV_SAMPLE_FMT_S32P
        enc!.pointee.sample_rate = d.pointee.sample_rate
        av_channel_layout_default(&enc!.pointee.ch_layout, d.pointee.ch_layout.nb_channels)
        enc!.pointee.time_base = AVRational(num: 1, den: d.pointee.sample_rate)
        if out.pointee.oformat.pointee.flags & AVFMT_GLOBALHEADER != 0 { enc!.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER }
        let rc = avcodec_open2(enc, codec, nil)
        guard rc >= 0 else { throw FFError("ALAC 인코더를 열지 못했습니다 (채널 구성 미지원일 수 있음)", rc) }
        avcodec_parameters_from_context(s.pointee.codecpar, enc)
        s.pointee.time_base = enc!.pointee.time_base
        fifo = av_audio_fifo_alloc(enc!.pointee.sample_fmt, enc!.pointee.ch_layout.nb_channels, 8192)
    }
    deinit { avcodec_free_context(&enc); swr_free(&swr); av_audio_fifo_free(fifo); av_frame_free(&frame); av_packet_free(&packet) }

    func feed(_ p: UnsafeMutablePointer<AVPacket>?) throws {
        avcodec_send_packet(decoder.ctx, p)
        while avcodec_receive_frame(decoder.ctx, decoder.frame) >= 0 {
            let f = decoder.frame!
            if pts < 0 {
                let ts = f.pointee.best_effort_timestamp
                let t = ts == hiw_NOPTS ? 0 : Double(ts) * decoder.input.timeBase(decoder.index)
                pts = max(0, Int64((t * Double(enc!.pointee.sample_rate)).rounded()))
            }
            try push(f)
            try drain(final: false)
        }
    }

    private func push(_ f: UnsafeMutablePointer<AVFrame>) throws {
        if swr == nil {
            var inLayout = f.pointee.ch_layout
            if inLayout.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&inLayout, inLayout.nb_channels) }
            let rc = swr_alloc_set_opts2(&swr, &enc!.pointee.ch_layout, enc!.pointee.sample_fmt, enc!.pointee.sample_rate,
                                         &inLayout, AVSampleFormat(rawValue: f.pointee.format), f.pointee.sample_rate, 0, nil)
            guard rc >= 0, swr_init(swr) >= 0 else { throw FFError("오디오 변환 초기화 실패", rc) }
        }
        var tmp: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer { av_frame_free(&tmp) }
        tmp!.pointee.format = enc!.pointee.sample_fmt.rawValue
        tmp!.pointee.sample_rate = enc!.pointee.sample_rate
        av_channel_layout_copy(&tmp!.pointee.ch_layout, &enc!.pointee.ch_layout)
        let rc = swr_convert_frame(swr, tmp, f)
        guard rc >= 0 else { throw FFError("오디오 변환 실패", rc) }
        _ = tmp!.pointee.extended_data.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: 8) {
            av_audio_fifo_write(fifo, $0, tmp!.pointee.nb_samples)
        }
    }

    private func drain(final: Bool) throws {
        let size = enc!.pointee.frame_size > 0 ? enc!.pointee.frame_size : 4096
        while av_audio_fifo_size(fifo) >= (final ? 1 : size) {
            av_frame_unref(frame)
            frame!.pointee.nb_samples = min(size, av_audio_fifo_size(fifo))
            frame!.pointee.format = enc!.pointee.sample_fmt.rawValue
            frame!.pointee.sample_rate = enc!.pointee.sample_rate
            av_channel_layout_copy(&frame!.pointee.ch_layout, &enc!.pointee.ch_layout)
            let rc = av_frame_get_buffer(frame, 0)
            guard rc >= 0 else { throw FFError("오디오 버퍼 할당 실패", rc) }
            _ = frame!.pointee.extended_data.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: 8) {
                av_audio_fifo_read(fifo, $0, frame!.pointee.nb_samples)
            }
            frame!.pointee.pts = pts
            pts += Int64(frame!.pointee.nb_samples)
            try encode(frame)
        }
    }

    private func encode(_ f: UnsafeMutablePointer<AVFrame>?) throws {
        var rc = avcodec_send_frame(enc, f)
        guard rc >= 0 else { throw FFError("ALAC 인코딩 실패", rc) }
        while avcodec_receive_packet(enc, packet) >= 0 {
            av_packet_rescale_ts(packet, enc!.pointee.time_base, stream.pointee.time_base)
            packet!.pointee.stream_index = stream.pointee.index
            rc = av_interleaved_write_frame(out, packet)
            guard rc >= 0 else { throw FFError("변환 실패(오디오 쓰기)", rc) }
        }
    }

    func finish() throws {
        try feed(nil)
        try drain(final: true)
        try encode(nil)
    }
}
