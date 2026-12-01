import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalPerformanceShaders
import VideoToolbox

// MARK: - GPU 축소

/// NV12(8·10비트) CVPixelBuffer → 지정 크기 NV12 8비트. Metal(MPS Lanczos) 로 Y·CbCr 평면을 각각 줄인다.
/// CPU 는 명령만 만들고, 실제 계산은 GPU. 결과는 ffmpeg 의 lanczos 와 평균 0.05 차이(0~255).
final class GPUScaler: @unchecked Sendable {
    static let shared = GPUScaler()
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var kernel: MPSImageLanczosScale?
    private var pools: [String: CVPixelBufferPool] = [:]

    private init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        if let device {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            kernel = MPSImageLanczosScale(device: device)
        }
    }
    var available: Bool { queue != nil && cache != nil && kernel != nil }

    private func pool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        let key = "\(w)x\(h)"
        if let p = pools[key] { return p }
        var p: CVPixelBufferPool?
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                    kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                                    kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        if let p { pools[key] = p }
        return p
    }

    private func texture(_ pb: CVPixelBuffer, _ plane: Int, _ fmt: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, plane, &t) == kCVReturnSuccess,
              let t, let tex = CVMetalTextureGetTexture(t) else { return nil }
        return (tex, t)
    }

    /// 비동기: GPU 작업이 끝나면 done(결과 또는 nil) 을 부른다 (GPU 완료 스레드에서).
    func scale(_ src: CVPixelBuffer, width w: Int, height h: Int, done: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        let f = CVPixelBufferGetPixelFormatType(src)
        let ten = f == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || ten else { done(nil); return }
        lock.lock()
        var dst: CVPixelBuffer?
        if let p = pool(w, h) { CVPixelBufferPoolCreatePixelBuffer(nil, p, &dst) }
        guard let dst, let kernel, let queue,
              let sy = texture(src, 0, ten ? .r16Unorm : .r8Unorm), let sc = texture(src, 1, ten ? .rg16Unorm : .rg8Unorm),
              let dy = texture(dst, 0, .r8Unorm), let dc = texture(dst, 1, .rg8Unorm),
              let cb = queue.makeCommandBuffer() else { lock.unlock(); done(nil); return }
        kernel.encode(commandBuffer: cb, sourceTexture: sy.0, destinationTexture: dy.0)
        kernel.encode(commandBuffer: cb, sourceTexture: sc.0, destinationTexture: dc.0)
        lock.unlock()
        CVBufferPropagateAttachments(src, dst)         // 색 정보(행렬·원색·전달 함수) 유지
        let keep = [sy.1, sc.1, dy.1, dc.1]            // 텍스처가 GPU 작업 동안 살아 있도록
        cb.addCompletedHandler { b in
            _ = keep
            done(b.status == .completed ? dst : nil)
        }
        cb.commit()
    }

    /// 동기 (썸네일 등 한 장)
    func scaleSync(_ src: CVPixelBuffer, width w: Int, height h: Int) -> CVPixelBuffer? {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: CVPixelBuffer?
        scale(src, width: w, height: h) { out = $0; sem.signal() }
        sem.wait()
        return out
    }
}

// MARK: - VideoToolbox 비동기 디코더

/// 압축 패킷을 VideoToolbox 에 비동기로 넣어 칩의 하드웨어 디코더를 쉬지 않게 쓴다.
/// (FFmpeg 의 videotoolbox 연동은 한 프레임씩 넣고 기다려 성능의 약 1/5 만 나온다 — videotoolbox.c 728~734행)
final class VTVideoDecoder: @unchecked Sendable {
    struct Unsupported: Error { let why: String }
    private var session: VTDecompressionSession?
    private let format: CMVideoFormatDescription
    private let lock = NSLock()
    private(set) var failures = 0          // 프레임 디코딩 실패 수 (강건함: 많으면 호출자가 소프트웨어로 되돌린다)
    private(set) var successes = 0

    /// 이 맥의 하드웨어가 디코딩하는 코덱만. AV1 은 M1/M2 에 하드웨어가 없다.
    static func supports(_ id: AVCodecID) -> Bool {
        switch id {
        case AV_CODEC_ID_H264: return VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
        case AV_CODEC_ID_HEVC: return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        case AV_CODEC_ID_VP9: registerVP9(); return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
        default: return false
        }
    }
    private static let vp9Once: Void = { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9) }()
    private static func registerVP9() { _ = vp9Once }

    init(_ par: UnsafeMutablePointer<AVCodecParameters>) throws {
        let p = par.pointee
        guard Self.supports(p.codec_id) else { throw Unsupported(why: "하드웨어 미지원 코덱") }
        let codec: CMVideoCodecType, atomName: String, atom: Data
        let extra = p.extradata.map { Data(bytes: $0, count: Int(p.extradata_size)) } ?? Data()
        switch p.codec_id {
        case AV_CODEC_ID_H264:
            // avcC(길이 접두) 형식만. Annex-B(시작 코드) 설정은 아직 지원하지 않아 소프트웨어로.
            guard extra.count > 6, extra[0] == 1 else { throw Unsupported(why: "H.264 avcC 없음") }
            codec = kCMVideoCodecType_H264; atomName = "avcC"; atom = extra
        case AV_CODEC_ID_HEVC:
            guard extra.count > 22, extra[0] == 1 else { throw Unsupported(why: "HEVC hvcC 없음") }
            codec = kCMVideoCodecType_HEVC; atomName = "hvcC"; atom = extra
        case AV_CODEC_ID_VP9:
            codec = kCMVideoCodecType_VP9; atomName = "vpcC"; atom = Self.vpcC(p)
        default: throw Unsupported(why: "코덱")
        }
        var ext: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atomName: atom]]
        // 색 정보가 있으면 함께 (없으면 시스템 기본)
        if p.color_range == AVCOL_RANGE_JPEG { ext[kCMFormatDescriptionExtension_FullRangeVideo] = true }
        var fd: CMVideoFormatDescription?
        let rc = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: p.width, height: p.height,
                                                extensions: ext as CFDictionary, formatDescriptionOut: &fd)
        guard rc == noErr, let fd else { throw Unsupported(why: "형식 설명 생성 실패 \(rc)") }
        format = fd
        // 출력 형식을 명시한다 (안 하면 Apple Silicon 은 GPU 로 바로 못 읽는 압축 형식을 내보낼 수 있다)
        let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: p.format))?.pointee.comp.0.depth ?? 8
        let pixfmt = depth > 8 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let dest: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: pixfmt,
                                   kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                                   kCVPixelBufferMetalCompatibilityKey as String: true]
        var s: VTDecompressionSession?
        let src = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                               imageBufferAttributes: dest as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
        guard src == noErr, let s else { throw Unsupported(why: "세션 생성 실패 \(src)") }
        session = s
    }
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    /// VP9 설정 상자(vpcC, version 1). webm 에는 없으므로 스트림 정보로 만든다.
    private static func vpcC(_ p: AVCodecParameters) -> Data {
        let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: p.format))?.pointee.comp.0.depth ?? 8
        let chroma: UInt8 = 1                       // 4:2:0 (휘도와 같은 위치)
        let full: UInt8 = p.color_range == AVCOL_RANGE_JPEG ? 1 : 0
        var d = Data([1, 0, 0, 0])                  // version 1, flags 0
        d.append(UInt8(max(p.profile, 0)))
        d.append(UInt8(max(p.level, 0) & 0xff))
        d.append(UInt8(depth) << 4 | chroma << 1 | full)
        d.append(UInt8(p.color_primaries.rawValue & 0xff))
        d.append(UInt8(p.color_trc.rawValue & 0xff))
        d.append(UInt8(p.color_space.rawValue & 0xff))
        d.append(contentsOf: [0, 0])                // codecInitializationDataSize
        return d
    }

    /// 패킷 하나를 비동기로 넣는다. 끝나면 handler(표시 시각, 이미지 또는 nil) 가 VideoToolbox 스레드에서 불린다.
    /// 넣기 자체가 실패하면 false (세션이 망가짐 → 호출자가 소프트웨어로 되돌린다).
    @discardableResult
    func decode(_ data: UnsafePointer<UInt8>, size: Int, pts: Double, handler: @escaping @Sendable (Double, CVPixelBuffer?) -> Void) -> Bool {
        guard let session, size > 0 else { return false }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block, CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == noErr else { return false }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var sizes = [size]
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &sb) == noErr,
              let sb else { return false }
        let rc = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) {
            [weak self] status, _, image, t, _ in
            self?.count(status == noErr && image != nil)
            handler(t.seconds, status == noErr ? image : nil)
        }
        if rc != noErr { count(false) }
        return rc == noErr
    }

    private func count(_ ok: Bool) { lock.lock(); if ok { successes += 1 } else { failures += 1 }; lock.unlock() }

    /// 남은 프레임을 모두 내보내고 끝날 때까지 기다린다.
    func finish() {
        guard let session else { return }
        VTDecompressionSessionFinishDelayedFrames(session)
        VTDecompressionSessionWaitForAsynchronousFrames(session)
    }
}

// MARK: - 하드웨어 영상 읽기 (FFmpeg 은 파일 읽기만)

/// 파일 하나에 대한 하드웨어 디코딩 경로: FFmpeg 으로 패킷만 읽고, VideoToolbox 로 디코딩, Metal 로 축소·회전.
final class HWVideoReader: @unchecked Sendable {
    let input: FFInput
    let stream: Int
    let decoder: VTVideoDecoder
    let geometry: FFScaler                      // 출력 크기·회전 계산 (FFmpeg 축소기는 쓰지 않음)
    private var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()

    /// 설정에서 끌 수 있다. 시험 비교용 환경변수 HIW_HW=0.
    static var enabled: Bool {
        if let e = ProcessInfo.processInfo.environment["HIW_HW"] { return e != "0" }
        return UserDefaults.standard.object(forKey: "decode.hardware") as? Bool ?? true
    }

    init(url: URL, maxWidth: Int) throws {
        guard Self.enabled, GPUScaler.shared.available else { throw VTVideoDecoder.Unsupported(why: "꺼짐") }
        input = try FFInput(url)
        guard let v = input.best(AVMEDIA_TYPE_VIDEO) else { throw FFError("영상 스트림이 없습니다") }
        input.only(v); stream = v
        let par = input.stream(v).pointee.codecpar!
        decoder = try VTVideoDecoder(par)
        geometry = FFScaler(sourceWidth: Int(par.pointee.width), sourceHeight: Int(par.pointee.height),
                            rotation: FFVideoReader.rotation(input.stream(v)), maxWidth: maxWidth)
    }
    deinit { av_packet_free(&packet) }

    /// start(키프레임 시각)부터 패킷을 넣는다. keepGoing(패킷 시각, 키프레임 여부) 가 false 면 멈춘다.
    /// 디코딩된 프레임은 축소·회전 뒤 onFrame(표시 시각, 이미지) 으로 (순서는 보장하지 않음). 모든 작업이 끝나야 반환.
    /// 반환: 넣기가 실패 없이 끝났는가.
    @discardableResult
    func run(from start: Double, keepGoing: (Double, Bool) -> Bool, onFrame: @escaping @Sendable (Double, CVPixelBuffer) -> Void) -> Bool {
        input.seek(stream: stream, to: start)
        let tb = input.timeBase(stream)
        let group = DispatchGroup()
        let geo = geometry
        var ok = true
        while av_read_frame(input.fmt, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let p = packet!.pointee
            guard p.stream_index == Int32(stream) else { continue }
            let ts = p.pts != hiw_NOPTS ? p.pts : p.dts
            let t = ts == hiw_NOPTS ? -1 : Double(ts) * tb
            if !keepGoing(t, p.flags & AV_PKT_FLAG_KEY != 0) { break }
            guard let data = p.data else { continue }
            group.enter()
            let sent = decoder.decode(data, size: Int(p.size), pts: t) { pts, image in
                guard let image else { group.leave(); return }
                GPUScaler.shared.scale(image, width: geo.width, height: geo.height) { small in
                    if let small { onFrame(pts, geo.rotate(small)) }
                    group.leave()
                }
            }
            if !sent { group.leave(); ok = false; break }
        }
        decoder.finish()
        group.wait()
        return ok
    }
}
