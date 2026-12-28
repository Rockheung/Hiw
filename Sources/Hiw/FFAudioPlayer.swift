import AVFoundation
import CFFmpeg

/// 소프트 경로의 소리·재생 시계
protocol PlaybackAudio: AnyObject {
    var isPlaying: Bool { get }
    var time: Double { get }
    func play(from t: Double)
    func pause()
    func setVolume(_ v: Float, muted: Bool)
}

/// AVPlayer 로 원본 소리를 그대로 (영상 트랙은 꺼 둔다). 시각은 영화 시각 = 네이티브 샘플 표 시각
final class PlayerAudio: PlaybackAudio {
    let player: AVPlayer
    private(set) var isPlaying = false
    init(_ p: AVPlayer) { player = p }
    var time: Double { player.currentTime().seconds }
    func play(from t: Double) {
        isPlaying = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            PTrace.log("audio seek \(t) done=\(done) now=\(self?.player.currentTime().seconds ?? -1) status=\(self?.player.currentItem?.status.rawValue ?? -1)")
            DispatchQueue.main.async { if self?.isPlaying == true { self?.player.play() } }
        }
    }
    func pause() { isPlaying = false; player.pause() }
    func setVolume(_ v: Float, muted: Bool) {}      // player 에 바로 (applyVolume)
}

/// FFmpeg 로 오디오를 디코딩해 바로 재생하고, 소프트 경로의 재생 시계가 된다.
/// 시각은 파일의 pts 그대로라 영상 프레임 시각과 바로 비교할 수 있다. 오디오가 없으면 시계로만 동작한다.
final class FFAudioPlayer: PlaybackAudio, @unchecked Sendable {
    private let url: URL
    private let sync = AVSampleBufferRenderSynchronizer()
    private let renderer = AVSampleBufferAudioRenderer()
    private let queue = DispatchQueue(label: "hiw.audio")
    // 아래는 queue 에서만 사용
    private var input: FFInput?
    private var decoder: FFDecoder?
    private var pcm = FFPCM()
    private var startAt = 0.0
    private var generation = 0
    private(set) var isPlaying = false      // 메인 스레드에서 사용
    let hasAudio: Bool

    init(url: URL) {
        self.url = url
        if let i = try? FFInput(url), let a = i.best(AVMEDIA_TYPE_AUDIO), let d = try? FFDecoder(i, stream: a) {
            i.only(a); input = i; decoder = d; hasAudio = true
            sync.addRenderer(renderer)
        } else { hasAudio = false }
        sync.delaysRateChangeUntilHasSufficientMediaData = false
    }
    deinit { renderer.stopRequestingMediaData() }

    var time: Double { sync.currentTime().seconds }

    func setVolume(_ v: Float, muted: Bool) { renderer.volume = v; renderer.isMuted = muted }

    func play(from t: Double) {
        pause()
        isPlaying = true
        let at = CMTime(seconds: t, preferredTimescale: 90000)
        if hasAudio {
            queue.sync {
                generation += 1
                let g = generation
                renderer.flush()
                pcm = FFPCM()
                // 색인 없이 열었던 입력은 색인이 준비되면 다시 연다 (그 전에는 탐색이 앞쪽에 내려앉아 앞에서부터 읽는다)
                if let i = input, i.fast, !SlowOpen.contains(url), let n = try? FFInput(url), let a = n.best(AVMEDIA_TYPE_AUDIO),
                   let d = try? FFDecoder(n, stream: a) { n.only(a); input = n; decoder = d }
                decoder?.seek(to: max(t - 0.1, 0))      // 코덱 프리롤
                startAt = t
                renderer.requestMediaDataWhenReady(on: queue) { [weak self] in self?.feed(g) }
            }
        }
        // 첫 버퍼가 준비될 시간을 두고 시계를 시작
        sync.setRate(1, time: at, atHostTime: CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 80, timescale: 1000))
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        sync.rate = 0
        if hasAudio { queue.sync { generation += 1; renderer.stopRequestingMediaData(); renderer.flush() } }
    }

    private func feed(_ g: Int) {
        while g == generation, renderer.isReadyForMoreMediaData {
            guard let (pts, f) = decoder?.next() else { renderer.stopRequestingMediaData(); return }
            let n = Int(f.pointee.nb_samples), sr = Double(f.pointee.sample_rate)
            if pts >= 0, pts + Double(n) / sr <= startAt { continue }
            if let sb = pcm.convert(pts, f) { renderer.enqueue(sb) }
        }
    }
}

/// 디코딩한 오디오 프레임 → 48kHz 스테레오 float CMSampleBuffer (시각은 첫 pts 부터 샘플 수로 이어 붙인다)
final class FFPCM {
    private static let rate = 48000.0
    private var swr: OpaquePointer?
    private var swrKey: (Int32, Int32, Int32) = (0, 0, 0)
    private var nextSample: Int64 = -1
    private let format: CMAudioFormatDescription? = {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var f: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
        return f
    }()
    deinit { swr_free(&swr) }

    func convert(_ pts: Double, _ f: UnsafeMutablePointer<AVFrame>) -> CMSampleBuffer? {
        let key = (f.pointee.sample_rate, f.pointee.format, f.pointee.ch_layout.nb_channels)
        if swr == nil || key != swrKey {
            swr_free(&swr)
            var out = AVChannelLayout()
            av_channel_layout_default(&out, 2)
            var inLayout = f.pointee.ch_layout
            if inLayout.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&inLayout, key.2) }
            guard swr_alloc_set_opts2(&swr, &out, AV_SAMPLE_FMT_FLT, Int32(Self.rate), &inLayout,
                                      AVSampleFormat(rawValue: key.1), key.0, 0, nil) >= 0, swr_init(swr) >= 0 else { swr_free(&swr); return nil }
            swrKey = key
        }
        let capacity = Int(swr_get_out_samples(swr, f.pointee.nb_samples))
        guard capacity > 0 else { return nil }
        let data = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity * 8)
        defer { data.deallocate() }
        var outPlanes: UnsafeMutablePointer<UInt8>? = data
        let got = f.pointee.extended_data.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: Int(key.2)) { src in
            swr_convert(swr, &outPlanes, Int32(capacity), src, f.pointee.nb_samples)
        }
        guard got > 0, let format else { return nil }
        if nextSample < 0 { nextSample = Int64((max(pts, 0) * Self.rate).rounded()) }
        var block: CMBlockBuffer?
        let bytes = Int(got) * 8
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                  customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block, CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == noErr else { return nil }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
            sampleCount: CMItemCount(got), presentationTimeStamp: CMTime(value: nextSample, timescale: Int32(Self.rate)),
            packetDescriptions: nil, sampleBufferOut: &sb)
        nextSample += Int64(got)
        return sb
    }
}
