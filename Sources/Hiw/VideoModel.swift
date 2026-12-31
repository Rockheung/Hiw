import SwiftUI
import AVKit

/// op 가 sec 초 안에 끝나면 그 결과, 아니면 nil (op 는 뒤에서 계속 돈다 — 취소를 따르지 않는 API 대비)
private final class Once: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
func withTimeout<T: Sendable>(_ sec: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
    let once = Once()
    return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
        Task.detached { let v = await op(); if once.first() { c.resume(returning: v) } }
        Task.detached { try? await Task.sleep(nanoseconds: UInt64(sec * 1e9)); if once.first() { c.resume(returning: nil) } }
    }
}

@MainActor final class VideoModel: ObservableObject {
    let url: URL
    private(set) var asset: AVAsset      // 시간표 보정 파일이면 참조 영상 (RetimeMovie)
    let player: AVPlayer
    let output: AVPlayerItemVideoOutput
    let display = FrameDisplay()
    let clock = PlaybackClock()
    private var timeObserver: Any?
    private var gestureObserver: NSObjectProtocol?
    private var resumeAfterDrag = false
    private var gestureResume = false
    /// 재생하려는 뜻: 재생을 누른 순간 켜고, 직접 멈추거나 끝에 닿아 멈출 때만 끈다.
    /// 실제 재생 상태(AVPlayer 가 옮기는 동안은 멈춤으로 보인다)로 판단하면 연달아 스와이프할 때 재생 중이었음을 잊는다
    private var playIntent = false
    private var gestureTimer: Timer?
    static let gestureQuiet = 0.25          // 마지막 입력 후 이 시간 동안 입력이 없으면 제스처가 끝난 것으로 본다 (관성 스크롤 포함)

    /// 스와이프·핀치 같은 제스처 입력: 재생 중이었으면 멈추고, 입력이 잠시(디바운스) 끊기면 다시 재생한다.
    func gestureActivity() {
        if gestureTimer == nil { gestureResume = playIntent || autoplay; PTrace.log("gesture start resume=\(gestureResume)") }       // 제스처 시작 시점의 재생 뜻 (자동 재생 대기 포함)
        autoplay = false; playIntent = false
        if isPlaying { pausePlayback(); stopPlayTimer() }
        armGestureTimer()
    }
    /// 입력이 잠시 끊기면 제스처가 끝난 것으로 본다. 단, 손가락이 패드에 닿아 있거나 관성 스크롤 중이면 (움직이지 않아도) 계속 기다린다.
    private func armGestureTimer() {
        gestureTimer?.invalidate()
        gestureTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureQuiet, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if TrackpadContact.holding, !self.closed { self.armGestureTimer(); return }
                self.gestureTimer = nil
                self.latency.gestureEnded()
                self.endSwipeStrip()
                self.clock.scrubbing = false; self.clock.scrubFactor = 1; self.clock.scrubFloor = 1
                PTrace.log("gesture end resume=\(self.gestureResume)")
                if self.gestureResume, !self.closed, !self.playIntent { self.gestureResume = false; self.toggle() }
                self.gestureResume = false
            }
        }
    }
    @Published var keyframes: [CMTime] = []
    /// 탐색 바의 프록시 지도: 칸마다 가진 가장 높은 단계 (-1 없음). proxyTiers 는 단계 수 (0 이면 프록시 없음)
    @Published var proxyMap: [Int8] = []
    @Published var proxyTiers = 0
    private var proxyMapTimer: Timer?
    static let proxyMapBuckets = 400
    /// 1초마다 메인 스레드 밖에서 다시 센다 (프록시가 있는 경로만)
    /// 측정용 자동 스와이프: HIW_AUTOSWIPE="대기초:dx:횟수:간격ms;..." (dx 는 손가락 이동 pt, 양수 = 앞으로). 제스처 층을 거치지 않고 scrub 을 부른다
    private func startAutoSwipe() {
        guard let spec = ProcessInfo.processInfo.environment["HIW_AUTOSWIPE"] else { return }
        let steps = spec.split(separator: ";").compactMap { p -> (Double, CGFloat, Int, Double)? in
            let f = p.split(separator: ":").compactMap { Double($0) }
            return f.count == 4 ? (f[0], CGFloat(f[1]), Int(f[2]), f[3] / 1000) : nil
        }
        Task { @MainActor [weak self] in
            for (wait, dx, n, gap) in steps {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                PTrace.log("autoswipe dx=\(dx) n=\(n) gap=\(gap)")
                for _ in 0..<n {
                    guard let self, !self.closed else { return }
                    self.scrub(dx: dx, shift: false)
                    try? await Task.sleep(nanoseconds: UInt64(gap * 1e9))
                }
            }
        }
    }

    private func startProxyMap() {
        proxyMapTimer?.invalidate()
        proxyMapTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let soft = self.soft else { return }
                Task.detached(priority: .utility) {
                    let r = soft.proxyCoverage(buckets: VideoModel.proxyMapBuckets)
                    await MainActor.run { if r.map != self.proxyMap { self.proxyMap = r.map }; if r.tiers != self.proxyTiers { self.proxyTiers = r.tiers } }
                }
            }
        }
    }
    @Published var current = -1
    @Published var shown = -1          // 필름스트립 강조/스크롤 대상 (현재 시각 이하의 가장 가까운 키프레임)
    @Published var loading = true
    @Published var scanning = false    // 키프레임 색인을 뒤에서 모으는 중 (재생은 막지 않는다)
    private var scanTask: Task<Void, Never>?
    @Published var problem: String?
    @Published var aspect: CGFloat = 16.0 / 9.0
    @Published var converting = false
    @Published var slowOpen = false      // macOS 가 여는 데 너무 오래 걸려 FFmpeg 로 표시 중 (코덱은 문제없음)
    @Published var undecodable = false   // 이 Mac 이 디코딩하지 못하는 코덱 → 프록시 필요
    @Published var convertError: String?
    /// 볼륨 0…1 과 음소거 (영상마다가 아니라 앱 전체에서 기억한다)
    @Published var volume = UserDefaults.standard.object(forKey: "play.volume") as? Float ?? 1 {
        didSet { UserDefaults.standard.set(volume, forKey: "play.volume"); applyVolume() }
    }
    @Published var muted = UserDefaults.standard.bool(forKey: "play.muted") {
        didSet { UserDefaults.standard.set(muted, forKey: "play.muted"); applyVolume() }
    }
    private func applyVolume() {
        player.volume = volume; player.isMuted = muted
        audio?.setVolume(volume, muted: muted)
    }
    @Published var loop = UserDefaults.standard.object(forKey: "play.loop") as? Bool ?? true      // 반복 재생 (끝에 닿으면 처음부터)
    @Published var ownMode = false     // true: 직접 그린 프레임 표시, false: AVPlayer 레이어 (재생 중)
    @Published var volumeKeys = 0      // 키로 음량을 바꾼 횟수 — 음량 막대를 잠깐 띄운다
    @Published var activity = 0        // 탐색 조작 횟수 — 키프레임 줄을 잠깐 띄운다
    @Published var natural = CGSize(width: 16, height: 9)
    @Published var xf = CGAffineTransform.identity

    private var scrubTime = 0.0
    private var lastScrub = Date.distantPast
    private var scrubSpeed = 0.0            // 최근 스와이프 속도 (pt/초, 평활)
    private var lastScrubEvent = 0.0
    private var duration = 0.0
    private var frameDur = 1.0 / 30
    var debugFrameDur: Double { frameDur }       // 시험용
    /// 시험용: 소리(재생 시계)가 실제로 흐르는가, 그 위치 — AVPlayer 든 FFmpeg 소리든
    var debugSoundPlaying: Bool { audio.map { $0.isPlaying } ?? (player.rate > 0) }
    var debugPosition: Double { audio.map { $0.time } ?? player.currentTime().seconds }
    /// 시험용: 재생을 AVPlayer 가 하는가 (아니면 소프트 경로: 직접 그리고 시계는 clock)
    var debugAVPlayerPlays: Bool { soft == nil || native }
    /// 시험용: 프레임의 실제 시각 (프레임 길이가 고르지 않은 파일에서 번호 × 길이는 틀린다)
    func debugTime(of i: Int) -> Double { soft.map { $0.time(of: i) } ?? origin + Double(i) * frameDur }
    private var origin = 0.0
    private var tick: Int32 = 600
    private var lastFrame = -1
    private var seeking = false
    private var pending: CMTime?
    private(set) var displayedIdx = -1      // 지금 직접 그리고 있는 프레임
    private var displayedExact = true       // 그 프레임이 목표 프레임의 원본 디코딩인가 (아니면 대신 띄운 키프레임·근처 프레임·프록시)
    /// 지금 보이는 프레임이 대신 띄운 것: 화면 구석에 작은 로딩 표시 (잠깐 스치는 것은 표시하지 않는다)
    @Published var standIn = false
    @Published var standInProxied = false   // 그중 프록시에서 푼 프레임 (키프레임 등 다른 프레임을 대신 띄운 것과 구분)
    /// 상단 칩: nil = 원본, "" = 대신 띄운 프레임(로딩만), 그 밖 = 프록시 프레임의 형식
    var standInText: String? {
        guard standIn else { return nil }
        guard standInProxied, let soft else { return "" }
        return "proxy · \(soft.proxyCodec ?? "?") \(soft.outW)×\(soft.outH)"
    }
    private var standInTimer: Timer?
    private var refineTimer: Timer?
    private var wanted = -1            // 가장 최근에 요청한 프레임
    private var dir = 0                // 최근 스와이프/이동 방향
    private var soft: SoftFrameSource?        // AVFoundation 이 못 여는 영상용 ffmpeg 소프트웨어 디코더, 또는 네이티브 탐색용 (native)
    /// soft 가 네이티브 탐색용 (AVFoundation H.264/HEVC): 탐색·스텝·대기 프레임은 soft (VideoToolbox), 재생·소리는 AVPlayer
    private var native = false
    private var handoff = 0          // 네이티브 → AVPlayer 넘기기 표 (넘기는 사이 다른 조작이 오면 취소)
    /// 시험 비교용: HIW_NATIVE=0 이면 AVFoundation 파일도 AVPlayer 정확 탐색으로
    static var nativeScrub: Bool { ProcessInfo.processInfo.environment["HIW_NATIVE"] != "0" }
    private var playTimer: Timer?
    private var endObserver: NSObjectProtocol?
    private var foreign = false            // AVFoundation 이 컨테이너를 못 여는 파일 (webm/mkv…)
    private var audio: PlaybackAudio?      // 소프트 경로의 소리·시계 (AVFoundation 경로는 player)
    private var isPlaying: Bool { soft != nil && !native ? audio?.isPlaying == true : player.timeControlStatus != .paused }
    private var autoplay = UserDefaults.standard.object(forKey: "play.autoplay") as? Bool ?? true      // 열면 자동 재생 — 사용자가 먼저 조작하면 취소
    private var closed = false
    /// AVFoundation 이 여는 H.264/HEVC/VP9 도 재생까지 직접 그린다 (VideoToolbox 하드웨어 디코딩, 소리·시계는 AVPlayer).
    /// 탐색과 재생이 같은 프레임 경로라 재생을 누를 때 AVPlayer 가 키프레임부터 다시 풀 일이 없다
    /// (4K60 VP9 실측: 넘기기 0.9~3초 → 수십 ms. CPU 는 코어 12% → 약 100%: 하드웨어 우선, CPU 는 후순위). HIW_OWN_PLAYBACK=0 이면 예전처럼 AVPlayer 재생
    static var ownPlayback: Bool { ProcessInfo.processInfo.environment["HIW_OWN_PLAYBACK"] != "0" }
    /// 여는 작업: 닫으면 취소하고, 여는 도중 닫혔으면 뒤 단계(키프레임 훑기·네이티브 탐색·자동 재생)를 시작하지 않는다 (#33)
    private var openTask: Task<Void, Never>?

    /// 준비가 되면 재생 시작. ffmpeg 경로는 앞부분(약 1초)이 디코딩될 때까지 기다린다.
    private func autoPlay() async {
        if let soft, !native {
            let ahead = min(Int(1 / soft.frameDur), soft.frameCount - 1)
            for _ in 0..<300 where autoplay && !closed {          // 최대 30초
                if soft.frame(ahead, wait: false) != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard autoplay, !closed, !isPlaying else { return }
        autoplay = false
        toggle()
    }

    /// 화면을 떠날 때: 대기 중인 자동 재생을 취소하고 소리를 멈춘다.
    func close() { closed = true; playIntent = false; proxyMapTimer?.invalidate(); proxyMapTimer = nil; stillTimer?.invalidate(); openTask?.cancel(); scanTask?.cancel(); soft?.shutdown(); PTrace.log("model close \(url.lastPathComponent) loading=\(loading) scanning=\(scanning)"); gestureTimer?.invalidate(); gestureTimer = nil; gestureResume = false; pausePlayback(); stopPlayTimer() }
    private func pausePlayback() { handoff += 1; player.pause(); audio?.pause(); clock.playing = false }
    private var poller: Timer?
    private var pollDeadline = Date.distantPast

    private let t0 = Date()
    func trace(_ m: String) { if ProcessInfo.processInfo.environment["HIW_TRACE"] != nil { FileHandle.standardError.write(String(format: "TRACE %.3f %@\n", Date().timeIntervalSince(t0), m).data(using: .utf8)!) } }
    init(url: URL) {
        self.url = url
        asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        player = AVPlayer(playerItem: item)
        observeEnd(item)
        TrackpadContact.install()
        let lat = latency, disp = display
        display.onScreen = { tag, t in MainActor.assumeIsolated { if tag >= 0 { lat.onScreen(tag, at: t, refresh: disp.refreshInterval) } } }
        player.volume = volume; player.isMuted = muted
        gestureObserver = NotificationCenter.default.addObserver(forName: .hiwGesture, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.gestureActivity() }
        }
        // AVFoundation 재생 중의 위치 갱신 (소프트 경로는 playTick 에서)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.soft == nil || self.native else { return }
                if PTrace.on, self.player.timeControlStatus != .paused { PTrace.log("pos \(String(format: "%.3f", t.seconds)) frame=\(self.idx(at: t.seconds)) avplayer") }
                self.clock.playing = self.player.timeControlStatus != .paused
                if self.clock.playing, !self.ownMode { self.updateShown(seconds: t.seconds) }
                if self.native, self.clock.playing, let soft = self.soft { soft.follow(self.idx(at: t.seconds)) }      // 미리 채우기가 재생 위치를 따라간다
            }
        }
        openTask = Task {
            var useSoft = false
            var retimed = false          // 시간표 보정 파일 (B 프레임인데 pts == dts)
            var lazyRetime = false
            var ownNative = false        // HIW_OWN_PLAYBACK
            var skipped = false          // 인덱스가 없어 분석을 건너뜀
            // AVFoundation 은 조각난 mp4 를 열 때 조각 색인을 끝까지 훑는다 (네트워크 저장소에서는 수십 초~수 분).
            // 1.5초 안에 못 열면 기다리지 않고 FFmpeg 경로로 (FFmpeg 도 느리면 색인 없이 빠르게 연다).
            var asset = self.asset
            let tracks = await withTimeout(SoftFrameSource.quickOpen) { try? await asset.loadTracks(withMediaType: .video) }
            trace("tracks \(tracks == nil ? "timeout" : "ok")")
            if tracks == nil {
                asset.cancelLoading(); player.replaceCurrentItem(with: nil)
                useSoft = true; slowOpen = true
                SlowOpen.warm(url) {}      // FFmpeg 도 일반으로 열면 느릴 것 → 곧바로 색인 없이 연다
            } else if let tr = tracks??.first {
                if let size = try? await tr.load(.naturalSize), let t = try? await tr.load(.preferredTransform) {
                    natural = size; xf = t
                    let d = size.applying(t)
                    if abs(d.height) > 0 { aspect = max(0.3, min(abs(d.width / d.height), 4)) }
                }
                if let fd = try? await tr.load(.minFrameDuration), fd.isNumeric, fd.seconds > 0 { frameDur = fd.seconds }
                else if let r = try? await tr.load(.nominalFrameRate), r > 0 { frameDur = Double(1 / r) }
                if let ts = try? await tr.load(.naturalTimeScale), ts > 0 { tick = ts }
                if let dec = try? await tr.load(.isDecodable), dec == false {
                    var codec = "알 수 없는"
                    if let fd = (try? await tr.load(.formatDescriptions))?.first {
                        let c = CMFormatDescriptionGetMediaSubType(fd)
                        codec = String(bytes: [UInt8((c >> 24) & 255), UInt8((c >> 16) & 255), UInt8((c >> 8) & 255), UInt8(c & 255)], encoding: .ascii) ?? codec
                    }
                    undecodable = true; useSoft = true
                    problem = "이 Mac 은 이 영상의 코덱(\(codec))을 디코딩하지 못해 재생·프레임 표시가 불가능합니다"
                }
                // B 프레임인데 ctts 가 없는 H.264/HEVC (pts == dts): AVFoundation 은 디코딩 순서로 보여 줘 떨린다 → FFmpeg 경로로 열고 시각을 다시 매긴다
                if !useSoft, let fd = (try? await tr.load(.formatDescriptions))?.first,
                   [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC].contains(CMFormatDescriptionGetMediaSubType(fd)) {
                    let url = self.url
                    if await Task.detached(operation: { TimestampRepair.step(for: url) != nil }).value {
                        // 표시 순서는 구간마다 디코딩할 때 정한다 (하드웨어 디코딩, 미리 훑지 않음): 영상은 직접 그리고 소리는 AVPlayer 가 원본 그대로
                        retimed = true; useSoft = true; lazyRetime = true
                        trace("retime: 구간마다 표시 순서 (네이티브)")
                    }
                }
                // AVFoundation 이 여는 H.264/HEVC/VP9 도 직접 그려 재생한다 (ownPlayback)
                if !useSoft, Self.ownPlayback, let fd = (try? await tr.load(.formatDescriptions))?.first,
                   [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_VP9].contains(CMFormatDescriptionGetMediaSubType(fd)) {
                    useSoft = true; ownNative = true; trace("own playback (네이티브)")
                }
            } else {
                // AVFoundation 이 컨테이너 자체를 못 연다 (webm, mkv 등) → 전부 ffmpeg 로
                useSoft = true; foreign = true; undecodable = true
            }
            if !slowOpen, let d = try? await asset.load(.duration).seconds, d.isFinite { duration = d }
            clock.duration = duration
            if closed { trace("open: 여는 도중 닫힘 → 멈춤"); PTrace.log("model open abort closed"); return }
            // 직접 그리기를 못 만들면 (샘플 표·하드웨어 경로 불가) FFmpeg 가 아니라 AVPlayer 재생으로
            var ownSource: SoftFrameSource?
            if ownNative {
                do { ownSource = try await SoftFrameSource.makeNative(url: url, retime: false) }
                catch {
                    useSoft = false; ownNative = false
                    trace("own playback 못 만듦 (\((error as? NativeSampleTable.Bail)?.why ?? "\(error)")) → AVPlayer 재생")
                    PTrace.log("own playback fail → avplayer")
                }
            }
            if useSoft {
                // AVFoundation 으론 불가 → ffmpeg 소프트웨어 디코딩 (소리·시계는 AVPlayer 가 담당)
                // 소리는 영상과 동시에, 메인 스레드 밖에서 연다 (느린 저장소에서는 몇 초 걸린다)
                let url = self.url
                var sfs: SoftFrameSource? = ownSource
                if lazyRetime {
                    do { sfs = try await SoftFrameSource.makeNative(url: url, retime: true) }
                    catch { trace("retime native 실패 (\((error as? NativeSampleTable.Bail)?.why ?? "\(error)")) → FFmpeg 보정") }
                }
                let ownAudio = sfs != nil
                if ownAudio, let item = player.currentItem {
                    // 영상 트랙은 끈다 (디코딩 순서로 뒤섞여 보인다), 소리와 시계만
                    for tr in item.tracks where tr.assetTrack?.mediaType == .video { tr.isEnabled = false }
                }
                let audioOpen = Task.detached { () -> PlaybackAudio? in ownAudio ? nil : FFAudioPlayer(url: url) }
                do {
                    let made: SoftFrameSource
                    if let sfs { made = sfs } else { made = try await SoftFrameSource.make(url: url) }
                    let sfs = made
                    frameDur = sfs.frameDur
                    natural = CGSize(width: sfs.outW, height: sfs.outH); xf = .identity
                    aspect = max(0.3, min(CGFloat(sfs.outW) / CGFloat(sfs.outH), 4))
                    sfs.onFrames = { [weak self] in DispatchQueue.main.async { self?.softTick() } }
                    // 나머지 색인은 뒤에서: 늘어날 때마다 키프레임 줄·탐색 바 길이를 갱신
                    sfs.onIndex = { [weak self] in DispatchQueue.main.async { self?.softIndexed() } }
                    if closed { sfs.stopIndexing(); PTrace.log("model open abort closed (soft)"); return }
                    soft = sfs; startProxyMap(); startAutoSwipe()
                    softIndexed()
                    loading = false
                    problem = nil      // FFmpeg 로 보는 것은 안내하지 않는다 (느린 구간은 화면 구석의 로딩 표시가 알린다)
                    present(0, dir: 0)
                    audio = await audioOpen.value ?? PlayerAudio(player); applyVolume(); trace("audio ready")      // 소리와 재생 시계
                    await autoPlay()
                    return
                } catch {
                    skipped = error is FFSkip
                    problem = error is FFSkip ? "파일을 여는 데 너무 오래 걸려 건너뛰었습니다"
                                              : "소프트웨어 디코딩도 실패했습니다: \(error.localizedDescription)"
                }
            }
            loading = false
            if skipped || undecodable || slowOpen || closed { return }
            // 탐색용 네이티브 공급자는 뒤에서 (표 만들기 0.05~0.5초): 재생은 기다리지 않는다. 그 전까지는 AVPlayer 정확 탐색
            if Self.nativeScrub { Task { [weak self] in _ = await self?.startNative(retime: retimed) } }
            // 재생은 AVPlayer 가 하므로 키프레임을 기다리지 않는다. 색인은 뒤에서 모으며 조금씩 반영.
            scanning = true
            // 훑기는 플레이어와 따로 연 asset 으로: 같은 asset 을 쓰면 영상을 닫은 뒤 읽기가 끝나지 않고 멈춰 남았다 (#33)
            scanTask = Task { [weak self, url] in
                let r = try? await Keyframes.times(of: AVURLAsset(url: url)) { times in
                    await MainActor.run { self?.setKeyframes(times) }
                }
                guard let self, !Task.isCancelled else { return }
                self.scanning = false
                if let r { self.setKeyframes(r.times) }
                if r == nil { if self.keyframes.isEmpty { self.problem = "키프레임을 읽지 못했습니다 (재생은 가능)" } }
                else if self.keyframes.isEmpty { self.problem = "키프레임을 찾지 못했습니다" }
                else if r!.invalid > 0 { self.problem = "타임스탬프가 깨진 키프레임 \(r!.invalid)개 제외됨" }
            }
            await autoPlay()
        }
    }

    /// AVFoundation 이 여는 H.264/HEVC: 탐색용 네이티브 프레임 공급자를 붙인다 (샘플 표 + VideoToolbox). 재생은 AVPlayer 그대로.
    /// 실측 (4K H.264, GOP 250): AVPlayer 정확 탐색은 한 장 뒤로 매번 약 180ms (키프레임부터 다시), 네이티브는 구간 캐시라 0ms.
    /// 짧은 GOP(15)도 AVPlayer 14ms → 0~2ms 라 GOP 길이와 무관하게 쓴다. 만들지 못하면 AVPlayer 탐색으로.
    private func startNative(retime: Bool) async -> Bool {
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), let tr = tracks.first,
              let fd = (try? await tr.load(.formatDescriptions))?.first,
              [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_VP9].contains(CMFormatDescriptionGetMediaSubType(fd)) else { return false }
        let url = self.url, here = player.currentTime().seconds
        guard let box = await Task.detached(operation: { () -> UncheckedBox<SoftFrameSource>? in
            (try? await SoftFrameSource.makeNative(url: url, retime: retime, at: here.isFinite ? here : 0)).map(UncheckedBox.init)
        }).value, !closed else { trace("native: 못 만듦 → AVPlayer 탐색"); return false }
        let sfs = box.value
        scanTask?.cancel(); scanning = false      // 키프레임은 샘플 표에 다 있다
        sfs.onFrames = { [weak self] in DispatchQueue.main.async { self?.softTick() } }
        // 지금까지 AVPlayer 격자로 그린 프레임 번호는 버린다 (격자가 바뀐다)
        poller?.invalidate(); poller = nil; pending = nil
        let at = currentSeconds()
        soft = sfs; native = true; startProxyMap(); startAutoSwipe()
        frameDur = sfs.frameDur
        displayedIdx = -1; lastFrame = -1
        if wanted >= 0 { wanted = sfs.index(at: at) }
        softIndexed()
        sfs.follow(sfs.index(at: at))      // 미리 채우기는 지금 위치부터 (파일 처음이 아니라)
        trace("native scrub: frames=\(sfs.frameCount) keys=\(sfs.keyframes.count)")
        if !isPlaying, wanted >= 0 { present(wanted, dir: 0) }
        return true
    }

    private func setKeyframes(_ times: [CMTime]) {
        guard !native else { return }      // 네이티브 탐색: 키프레임은 샘플 표에서
        guard times.count >= keyframes.count, !closed else { return }
        if keyframes.isEmpty { origin = (times.first?.seconds ?? 0).truncatingRemainder(dividingBy: frameDur) }
        keyframes = times; trace("kf avf \(times.count)")
        if clock.playing, !ownMode { updateShown(seconds: player.currentTime().seconds) }
    }

    /// 소프트 경로의 색인이 늘어남: 키프레임·길이 갱신
    private func softIndexed() {
        guard let soft, !closed else { return }
        let kf = soft.keyframes
        if kf.count != keyframes.count { keyframes = kf.map { CMTime(seconds: $0, preferredTimescale: 90000) } }
        duration = soft.duration; clock.duration = soft.duration
        scanning = !soft.indexed; trace("kf soft \(keyframes.count) dur=\(Int(duration)) indexed=\(soft.indexed)")
    }

    private func observeEnd(_ item: AVPlayerItem) {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didPlayToEnd() }
        }
    }

    deinit {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let t = timeObserver { player.removeTimeObserver(t) }
        if let g = gestureObserver { NotificationCenter.default.removeObserver(g) }
    }

    /// 재생이 끝에 닿았을 때: 반복이 켜져 있으면 처음부터 다시 재생, 아니면 끝에서 정지.
    private func didPlayToEnd() {
        if soft != nil, !native { return }      // 직접 그리는 재생: 끝·반복은 playTick 이 (AVPlayer 는 소리·시계뿐)
        guard loop else { stopPlayTimer(); playIntent = false; return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loop else { return }
                self.player.play()
            }
        }
    }

    // MARK: 프레임 격자
    private func idx(at t: Double) -> Int {
        if let soft { return max(soft.index(at: t), 0) }
        return Int(floor((t - origin) / frameDur + 1e-6))
    }
    private func midTime(_ i: Int) -> CMTime {
        let mid = origin + (Double(i) + 0.5) * frameDur       // CMTime(seconds:) 는 내림 → 프레임 중앙을 정확한 틱으로
        return CMTime(value: Int64((mid * Double(tick)).rounded()), timescale: tick)
    }
    private var maxIdx: Int {
        if let soft { return max(0, soft.frameCount - 1) }
        return maxIdxGrid
    }
    private var maxIdxGrid: Int { max(0, Int(((duration - origin) / frameDur + 1e-6).rounded(.down)) - 1) }
    /// 지금 보이는(또는 가장 최근에 요청한) 시각
    private func currentSeconds() -> Double {
        if let soft, ownMode, wanted >= 0 { return soft.time(of: wanted) }
        if ownMode, wanted >= 0 { return origin + (Double(wanted) + 0.5) * frameDur }
        let t = player.currentTime().seconds
        return t.isFinite ? t : 0                                   // 열리기 전 (항목 미준비) 은 .invalid → NaN
    }

    // MARK: 표시: 요청 → 시크 → 출력 폴링 → 방향 필터 → 직접 그리기
    private func present(_ i0: Int, dir d: Int) {
        PTrace.log("present \(i0) dir=\(d)")
        let i = min(max(i0, 0), maxIdx)
        pausePlayback()
        if i != wanted {
            if Perf.enabled, wanted >= 0, displayedIdx != wanted { Perf.record("req.skipped", 0) }      // 보이기 전에 다음 목표로 바뀐 요청 (개수만)
            requestedAt = Perf.now()
        }
        if d != 0 { latency.requested(i) }
        wanted = i; dir = d
        // 탐색 바·시각은 늘 그리려는 목표 프레임 (화면에 무엇이 떠 있든: 기다리는 동안에도 손잡이가 손가락을 따라간다)
        updateShown(seconds: soft?.time(of: i) ?? midTime(i).seconds)
        if let soft {                    // 소프트 경로: 조작 중에는 재생(소리)을 멈추고 캐시된 프레임만 그린다
            stopPlayTimer()
            refineTimer?.invalidate(); refineTimer = nil      // 입력이 이어지는 동안에는 원본으로 바꾸지 않는다 (멈추면 markStandIn 이 다시 건다)
            soft.request(i, dir: d)
            softTick()
            markStandIn()
            return
        }
        pending = midTime(i)
        if !seeking { drain() }
        pollDeadline = Date().addingTimeInterval(1.5)
        if poller == nil {
            poller = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.poll() }
            }
        }
    }

    private func poll() {
        var disp = CMTime.zero
        if let pb = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: &disp), disp.isNumeric {
            let i = idx(at: disp.seconds)
            // 방향을 고려해 '지나온 프레임으로의 역행'이나 목표 너머의 프레임은 그리지 않고 이전 프레임을 유지한다.
            let ok: Bool
            if displayedIdx < 0 || dir == 0 { ok = (i == wanted) }
            else if dir > 0 { ok = i >= displayedIdx && i <= wanted }
            else { ok = i <= displayedIdx && i >= wanted }
            if ok {
                display.show(pb, tag: i)
                displayedIdx = i
                ownMode = true
            }
        }
        if Date() > pollDeadline || (displayedIdx == wanted && !seeking) { poller?.invalidate(); poller = nil }
    }

    private func updateShown(seconds t: Double) {
        if t.isFinite, t != clock.position { clock.position = max(t, 0) }
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= t + 0.001 { lo = m + 1 } else { hi = m } }
        if lo - 1 >= 0, lo - 1 != shown { shown = lo - 1 }
    }

    /// 시크는 한 번에 하나만. 진행 중에 들어온 목표는 마지막 것만 남겨 이어서 수행.
    private func drain() {
        guard let t = pending else { seeking = false; return }
        pending = nil; seeking = true
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.drain() }
        }
    }

    // MARK: 입력
    func seek(toKeyframe i: Int) {
        guard keyframes.indices.contains(i) else { return }
        autoplay = false
        activity += 1
        current = i; shown = i; lastFrame = -1
        if let soft { present(soft.frameIndex(round: keyframes[i].seconds), dir: 0); return }
        present(Int(((keyframes[i].seconds - origin) / frameDur).rounded()), dir: 0)
    }
    /// 현재 키프레임 인덱스: 기억한 값 우선, 없으면(프레임 스텝/스크럽 후) 시각으로 ≤ 1ms 허용해 계산.
    private func currentIndex() -> Int {
        if current >= 0 { return current }
        let now = currentSeconds() + 0.001
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= now { lo = m + 1 } else { hi = m } }
        return lo - 1   // -1 이면 첫 키프레임 이전
    }
    func jump(_ d: Int) {
        guard !keyframes.isEmpty else { return }
        let i = currentIndex()
        var target = i + d
        if current < 0, d < 0, i >= 0 { target = i }   // 키프레임 사이에 있을 때 '이전' = 바로 앞 키프레임
        seek(toKeyframe: min(max(target, 0), keyframes.count - 1))
    }
    /// 키 한 번에 옮기는 시간·음량: IINA 기본값 (seek 5, add volume 5 — 음량은 100 기준)
    static let skipSeconds = 5.0, volumeStep: Float = 0.05
    private var skipTime: Double?          // 연달아 누르는 동안의 목표 시각 (플레이어가 아직 옮기는 중이면 현재 시각은 옛값)
    /// 앞뒤로 건너뛰기. 재생 중이었으면 입력이 멎은 뒤 이어서 재생한다 (키를 누르고 있어도 매번 재생을 다시 시작하지 않게 스와이프와 같은 방식).
    func skip(_ d: Double) {
        guard duration > 0 else { return }
        if gestureTimer == nil { skipTime = nil }
        let end = max(duration - 0.001, 0)
        let t = min(max((skipTime ?? currentSeconds()) + d, 0), end)
        go(to: t, dir: d > 0 ? 1 : -1)
        skipTime = t
        if t >= end, !loop { gestureResume = false }      // 끝에 닿으면 재생이 끝난 것과 같다 (이어서 재생하면 처음부터 다시 돈다)
    }
    func goToStart() { guard duration > 0 else { return }; go(to: 0, dir: -1); skipTime = 0 }
    /// 마지막 프레임에서 멈춘다
    func goToEnd() { guard duration > 0 else { return }; go(to: max(duration - 0.001, 0), dir: 1); skipTime = duration; gestureResume = false }
    private func go(to t: Double, dir d: Int) {
        gestureActivity()
        activity += 1
        current = -1; lastFrame = -1
        present(idx(at: t), dir: d)
    }
    func changeVolume(_ d: Float) {
        volume = min(max(((volume + d) * 100).rounded() / 100, 0), 1)
        if muted, d > 0 { muted = false }
        volumeKeys += 1; activity += 1
    }
    func step(_ n: Int) {
        autoplay = false
        activity += 1
        let base = ownMode && wanted >= 0 ? wanted : idx(at: player.currentTime().seconds)
        current = -1; lastFrame = -1
        present(base + n, dir: n > 0 ? 1 : -1)
    }
    // MARK: 소프트웨어 디코딩 경로
    /// 정지/스크럽 중: 요청한 프레임이 캐시에 있으면 그린다. 없으면 이전 프레임 유지(디코딩이 끝나면 다시 호출됨).
    private var requestedAt = 0.0          // 지금 목표를 요청한 시각 (측정용)
    let latency = SwipeLatency()           // 스와이프 목표 프레임 지연 (늘)
    private var standInAt = 0.0            // 키프레임을 대신 띄운 시각 (측정용, 0 = 없음)
    private func softTick() {
        guard let soft, wanted >= 0, !isPlaying, !(wanted == displayedIdx && displayedExact) else { return }
        if PTrace.on { PTrace.log("tick want=\(wanted) shown=\(displayedIdx) proxyHas=\(soft.proxyHas(wanted))") }
        defer { markStandIn() }
        if let (pb, exact) = Perf.measure("main.lookup", { soft.lookup(wanted) }) {
            if wanted == displayedIdx, !exact { return }      // 같은 프록시 프레임: 원본을 기다린다
            Perf.measure("main.show") { display.show(pb, tag: wanted) }
            if wanted != displayedIdx { Perf.record(exact ? "latency.exact" : "latency.proxy", Perf.now() - requestedAt) }      // 요청 → 목표 프레임 표시
            if standInAt > 0 { Perf.record("standin.wait", Perf.now() - standInAt); standInAt = 0 }      // 키프레임 대기 → 목표 프레임
            displayedIdx = wanted; displayedExact = exact; ownMode = true
            standInProxied = !exact
            updateShown(seconds: soft.time(of: wanted))
        }
        // 목표 프레임이 아직이면: 앞으로 스와이프할 때는 목표 구간의 키프레임을 띄워 두고 기다린다.
        // 목표는 그대로 (디코딩은 계속 목표를 향한다). 키프레임은 구간 디코딩이 가장 먼저 내놓는 프레임이라 바로 나온다.
        // 다른 중간 프레임은 띄우지 않는다.
        // 거꾸로 갈 때는 띄우지 않는다: 목표 구간의 키프레임은 목표보다 앞이라 화면이 뒤로 튀었다가 목표에서 다시 앞으로 튄다.
        // 마지막으로 그린 목표 프레임을 그대로 둔다. 정방향이라도 키프레임이 지금 그린 프레임보다 앞이면(같은 구간 안) 띄우지 않는다:
        // 대신 띄우는 프레임은 스와이프 반대 방향으로 움직이지 않는다.
        // 목표 대신: 지금 그린 프레임과 목표 사이에서 이미 풀린 것 중 목표에 가장 가까운 것 (구간 디코딩이 진행하는 대로 앞으로 넘어간다).
        // 키프레임만 차례로 넘기는 슬라이드가 되지 않게. 스와이프 방향으로만 움직인다 (지금 그린 프레임은 범위 밖)
        else if dir != 0, displayedIdx >= 0, displayedIdx != wanted, (dir > 0) == (wanted > displayedIdx),
                let (pb, i, _) = soft.nearestAvailable(target: wanted, from: displayedIdx) {
            display.show(pb, tag: i)
            displayedIdx = i; displayedExact = false; ownMode = true; standInProxied = false
            if Perf.enabled, standInAt == 0 { standInAt = Perf.now(); Perf.record("standin.shown", 0) }
        }
        else if dir > 0, let key = soft.keyframeIndex(of: wanted), key > displayedIdx, let (pb, _) = soft.lookup(key) {
            display.show(pb, tag: key)
            displayedIdx = key; displayedExact = false; ownMode = true; standInProxied = false
            if Perf.enabled, standInAt == 0 { standInAt = Perf.now(); Perf.record("standin.shown", 0) }
            updateShown(seconds: soft.time(of: wanted))      // 탐색 바·시간은 목표(손가락 위치)에 둔다: 대기 프레임으로 튀지 않게
        }
    }

    /// 대신 띄운 프레임이면: 0.15초 넘게 이어질 때 로딩 표시, 입력이 멈추면(gestureQuiet) 목표 프레임을 원본에서 디코딩하게 한다
    /// (프록시 프레임은 그대로 두면 원본으로 바뀌지 않는다). 원본이 오면 softTick 이 바꿔 그리고 표시를 지운다.
    private func markStandIn() {
        let on = soft != nil && !isPlaying && displayedIdx >= 0 && (!displayedExact || displayedIdx != wanted)
        guard on else {
            standInTimer?.invalidate(); standInTimer = nil
            refineTimer?.invalidate(); refineTimer = nil
            if standIn { standIn = false }
            return
        }
        // 디코딩 알림(onFrames)마다 불려도 미루지 않는다: 마지막 입력(present) 기준
        if refineTimer == nil { refineTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureQuiet, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let soft = self.soft, !self.isPlaying, self.wanted >= 0 else { return }
                self.refineTimer = nil
                soft.refine(self.wanted)
            }
        } }
        guard !standIn, standInTimer == nil else { return }
        standInTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.standInTimer = nil
                if !self.isPlaying, !self.displayedExact || self.displayedIdx != self.wanted { self.standIn = true }
            }
        }
    }
    private func startPlayTimer() {
        guard playTimer == nil else { return }
        playTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.playTick() }
        }
    }
    private func stopPlayTimer() { playTimer?.invalidate(); playTimer = nil }
    /// 재생 중: AVPlayer(오디오) 시계에 맞는 프레임을 그린다. 디코딩이 늦으면 이전 프레임 유지.
    private func playTick() {
        guard let soft, let audio else { return }
        if !audio.isPlaying { stopPlayTimer(); return }
        let t = audio.time
        if t >= soft.duration, soft.indexed {      // 끝: 반복이면 처음부터 (색인 중에는 길이가 아직 늘어나는 중)
            if loop { audio.play(from: soft.time(of: 0)); displayedIdx = -1 } else { audio.pause(); stopPlayTimer(); clock.playing = false; playIntent = false }
            return
        }
        let i = min(max(idx(at: t), 0), maxIdx)
        wanted = i
        soft.request(i, dir: 1, playing: true)
        if i != displayedIdx {
            let late = soft.frame(i, wait: false) == nil
            playStats.due(i, late: late, skew: t - soft.time(of: i))
            if late, PTrace.on { PTrace.log("play late \(i) shown=\(displayedIdx) \(soft.debugState(i))") }
        }
        if i != displayedIdx, let pb = soft.frame(i, wait: false) {
            display.show(pb, tag: i); displayedIdx = i; displayedExact = true; ownMode = true      // 재생 중에는 원본으로 바꾸지 않는다
            updateShown(seconds: soft.time(of: i))
        }
        if standIn || refineTimer != nil { markStandIn() }
    }
    /// 직접 그려 재생할 때의 통계 (시험·측정): 그려야 했던 프레임, 준비 안 돼 못 그린 것, 건너뛴 번호, 소리 시계와의 차
    final class PlayStats {
        private(set) var due = 0, late = 0, skipped = 0, maxSkew = 0.0, sumSkew = 0.0
        private var last = -1
        func due(_ i: Int, late l: Bool, skew: Double) {
            due += 1; if l { late += 1 }
            if last >= 0, i > last + 1 { skipped += i - last - 1 }
            last = i; maxSkew = max(maxSkew, abs(skew)); sumSkew += abs(skew)
        }
        func reset() { due = 0; late = 0; skipped = 0; maxSkew = 0; sumSkew = 0; last = -1 }
    }
    let playStats = PlayStats()
    func thumb(at t: CMTime) async -> NSImage? {
        if let soft, !native { return await soft.thumbnail(at: t.seconds) }
        return await Keyframes.thumb(url: url, asset: asset, at: t)
    }

    func toggle() {
        autoplay = false
        gestureResume = false      // 직접 누른 재생·멈춤이 제스처 뒤 되살리기보다 먼저
        if let soft, let audio {
            // 실제 소리 상태가 아니라 재생하려는 뜻으로: 소리가 위치를 옮기는 동안은 멈춤으로 보여, 그 사이 누른 멈춤이 재생이 됐다 (#34)
            if !playIntent {
                // 소리는 조작하지 않는 이 시점에만: 보이는 프레임 위치부터 재생 (끝이면 처음부터)
                let i = wanted >= soft.frameCount - 1 ? 0 : max(wanted, 0)
                current = -1
                audio.play(from: soft.time(of: i))
                startPlayTimer()
                clock.playing = true; playIntent = true; trace("play soft frames=\(soft.frameCount)")
            } else {
                let t = audio.time
                audio.pause(); stopPlayTimer(); clock.playing = false; playIntent = false
                present(idx(at: t), dir: 0)
            }
            return
        }
        if !playIntent {
            playIntent = true
            poller?.invalidate(); poller = nil     // 남은 탐색 폴링이 재생 화면을 덮지 않게
            if native, let soft, ownMode, wanted >= 0 {
                // 네이티브로 그리던 프레임에서 재생: AVPlayer 를 그 프레임으로 옮긴 뒤 넘긴다 (옮기는 동안은 그리던 프레임을 그대로)
                let i = wanted >= soft.frameCount - 1 ? 0 : wanted
                let t = CMTime(seconds: soft.time(of: i) + frameDur * 0.25, preferredTimescale: 600_000)
                current = -1; clock.playing = true; trace("play avf from native \(i)")
                handoff += 1
                let ticket = handoff
                player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
                    Task { @MainActor in
                        self?.trace("play avf seek done=\(done) at=\(String(format: "%.3f", self?.player.currentTime().seconds ?? -1))")
                        guard let self, done, self.handoff == ticket, !self.closed else { return }
                        self.ownMode = false
                        self.player.play(); self.clock.playing = true
                    }
                }
                return
            }
            ownMode = false            // 재생 중에는 AVPlayer 레이어
            player.play(); clock.playing = true; trace("play avf")
        } else {
            handoff += 1           // 넘기는 중이면 옮기기가 끝나도 재생하지 않게 (#34)
            player.pause(); clock.playing = false; playIntent = false
            displayedIdx = -1
            present(idx(at: player.currentTime().seconds), dir: 0)
        }
    }

    // MARK: 탐색 바
    func keyframeIndex(atOrBefore t: Double) -> Int {
        var lo = 0, hi = keyframes.count
        while lo < hi { let m = (lo + hi) / 2; if keyframes[m].seconds <= t + 0.001 { lo = m + 1 } else { hi = m } }
        return lo - 1
    }
    /// 클릭(첫 호출) 또는 끌기로 t 초 위치를 보여 준다. 끌기 시작 전에 재생 중이었으면 놓을 때 이어서 재생.
    func drag(to t: Double, first: Bool) {
        // 실제 재생 상태가 아니라 재생하려는 뜻으로 (넘기는 중에는 멈춤으로 보인다). 뜻은 끄고 멈춘다: 놓을 때 toggle 이 '재생'이 되게 (#34)
        if first { resumeAfterDrag = playIntent || autoplay; playIntent = false; lastFrame = -1; PTrace.log("drag start resume=\(resumeAfterDrag)") }
        autoplay = false
        activity += 1
        pausePlayback(); stopPlayTimer()
        current = -1
        let i = min(max(idx(at: min(t, max(duration - 0.001, 0))), 0), maxIdx)
        clock.position = t
        if i == lastFrame { return }
        let d = first || lastFrame < 0 ? 0 : (i > lastFrame ? 1 : -1)
        lastFrame = i
        present(i, dir: d)
    }
    func endDrag() {
        activity += 1
        lastFrame = -1
        PTrace.log("drag end resume=\(resumeAfterDrag)")
        let resume = resumeAfterDrag; resumeAfterDrag = false
        if resume, !closed, !playIntent { toggle() }
    }

    /// 스와이프 스크럽(QuickTime 규약): 손가락을 오른쪽으로 밀면 앞으로, 왼쪽이면 뒤로. Shift = 1/6 속도.
    func scrub(dx: CGFloat, shift: Bool, time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard duration > 0 else { PTrace.log("scrub ignored: not open (duration=\(duration))"); return }   // 아직 열리는 중: 시간 격자가 없다
        gestureActivity()
        skipTime = nil
        if !swipeStrip { swipeStrip = true; swipeStripFaded = false }      // 스와이프 시작: 가운데 키프레임 줄 (아래쪽 판은 띄우지 않는다)
        pausePlayback()
        if Date().timeIntervalSince(lastScrub) > 0.4 { scrubTime = currentSeconds(); scrubSpeed = 0; lastScrubEvent = 0 }
        lastScrub = Date()
        // 입력 속도(pt/초): 이벤트 시각 간격으로 구하고 지수 평활. 느리게 움직일수록 이득을 낮춘다 (정밀 탐색).
        let dt = lastScrubEvent > 0 ? min(max(time - lastScrubEvent, 1.0 / 240), 0.1) : 1.0 / 60
        lastScrubEvent = time
        let inst = Double(abs(dx)) / dt
        scrubSpeed = scrubSpeed == 0 ? inst : scrubSpeed * 0.6 + inst * 0.4
        let floor = ScrubSettings.slowFactor(frameDur: frameDur)             // 이 영상에서 가장 느린 배율 (1pt = 1프레임)
        let factor = ScrubSettings.gain(speed: scrubSpeed, floor: floor) / (shift ? ScrubSettings.shiftDivisor : 1)
        clock.scrubbing = true; clock.scrubFactor = factor; clock.scrubFloor = floor            // 탐색 바 손잡이 크기로 강도를 보여 준다
        let step = Double(dx) * ScrubSettings.secondsPerPoint * factor
        // 재생 경계: 이미 처음/끝에 닿은 채로 같은 방향으로 더 밀면 (사진 넘기기와 같은 거리) 이전/다음 파일로
        let end = max(duration - 0.001, 0)
        let atEdge = (dx < 0 && scrubTime <= 0) || (dx > 0 && scrubTime >= end)
        if atEdge, duration > 0 {
            edgePush += Double(dx)
            if abs(edgePush) >= Self.edgeDistance, Date().timeIntervalSince(lastEdgeNav) > 0.5 {
                lastEdgeNav = Date(); edgePush = 0
                onEdge?(dx > 0 ? 1 : -1)
                return
            }
        } else { edgePush = 0 }
        scrubTime += step
        scrubTime = min(max(scrubTime, 0), end)
        current = -1
        let i = idx(at: scrubTime)
        if i == lastFrame { return }
        lastFrame = i
        swipeFrameChanged()
        present(i, dir: dx > 0 ? 1 : (dx < 0 ? -1 : dir))
    }

    /// 재생 경계에서 더 민 거리 (pt). 사진 스와이프의 한 장 거리와 같다
    static let edgeDistance = 30.0
    private var edgePush = 0.0
    private var lastEdgeNav = Date.distantPast
    /// 경계 너머로 밀었다: -1 이전 파일, +1 다음 파일
    var onEdge: ((Int) -> Void)?

    // MARK: 스와이프 중 가운데 키프레임 줄
    // 프레임이 계속 바뀌는 상태가 디바운스(gestureQuiet)보다 길어지면 그 시간에 걸쳐 흐려지고 (완전히 사라지지는 않음),
    // 손가락은 그대로인데 프레임 변화가 디바운스만큼 멈추면 같은 시간에 걸쳐 다시 보인다. 제스처가 끝나면 사라진다.
    @Published var swipeStrip = false
    @Published var swipeStripFaded = false
    private var changeRunStart: Double?
    private var stillTimer: Timer?
    private func swipeFrameChanged() {
        let now = ProcessInfo.processInfo.systemUptime
        if changeRunStart == nil { changeRunStart = now }
        if !swipeStripFaded, now - changeRunStart! >= Self.gestureQuiet {
            withAnimation(.linear(duration: Self.gestureQuiet)) { swipeStripFaded = true }
        }
        stillTimer?.invalidate()
        stillTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureQuiet, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.changeRunStart = nil
                if self.swipeStripFaded { withAnimation(.linear(duration: Self.gestureQuiet)) { self.swipeStripFaded = false } }
            }
        }
    }
    private func endSwipeStrip() {
        stillTimer?.invalidate(); stillTimer = nil; changeRunStart = nil
        guard swipeStrip else { return }
        withAnimation(.easeOut(duration: Self.gestureQuiet)) { swipeStrip = false }
        swipeStripFaded = false
    }
}

/// 보내도 되는 것을 아는 값 (만든 뒤 한 스레드에서만 쓴다)
struct UncheckedBox<T>: @unchecked Sendable { let value: T }
