import AVFoundation
import CFFmpeg

/// 변환: 무손실 리먹스(영상 스트림 복사)와 손실 미리보기 프록시. 모두 라이브러리로 처리한다.
enum Converter {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let videoOK: Set<String> = ["h264", "hevc", "prores", "mpeg4", "mjpeg"]
    static let audioOK: Set<String> = ["aac", "ac3", "eac3", "mp3", "alac"]

    /// 원본 옆에 쓰되 쓰기 불가면 캐시로
    private static func output(for src: URL, suffix: String) throws -> URL {
        var dir = src.deletingLastPathComponent()
        if !FileManager.default.isWritableFile(atPath: dir.path) {
            dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiw/converted")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent(src.deletingPathExtension().lastPathComponent + suffix)
    }

    /// 열화 없는 변환: 영상 스트림은 비트 그대로, 컨테이너만 mov 로 바꾸고 빠진 PTS 를 생성.
    /// 오디오는 mov 호환 코덱이면 복사, 아니면 ALAC(무손실)로.
    static func losslessRemux(_ src: URL) async throws -> URL {
        try await Task.detached { () -> URL in
            let out = try output(for: src, suffix: ".fixed.mov")
            let partial = out.appendingPathExtension("partial")
            defer { try? FileManager.default.removeItem(at: partial) }
            try FFRemux.run(src, to: partial)
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.moveItem(at: partial, to: out)
            return out
        }.value
    }

    /// 이 Mac 이 디코딩하지 못하는 코덱용 '미리보기 프록시'. 손실 변환(HEVC 12Mbps, 폭 최대 1920, 키프레임 1초 간격).
    static func previewProxy(_ src: URL) async throws -> URL {
        try await Task.detached { () -> URL in
            let out = try output(for: src, suffix: ".proxy.mp4")
            let partial = out.appendingPathExtension("partial")
            defer { try? FileManager.default.removeItem(at: partial) }
            try writeProxy(src, to: partial)
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.moveItem(at: partial, to: out)
            return out
        }.value
    }

    private static func writeProxy(_ src: URL, to dst: URL) throws {
        let video = try FFVideoReader(url: src, maxWidth: 1920)
        let origin = video.input.startTime
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: video.scaler.displayWidth, AVVideoHeightKey: video.scaler.displayHeight,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0]])
        vin.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vin, sourcePixelBufferAttributes: nil)
        writer.add(vin)
        var audio: (FFInput, FFDecoder, AVAssetWriterInput)?
        if let i = try? FFInput(src), let a = i.best(AVMEDIA_TYPE_AUDIO), let d = try? FFDecoder(i, stream: a) {
            i.only(a)
            let ain = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            writer.add(ain); audio = (i, d, ain)
        }
        guard writer.startWriting() else { throw writer.error ?? Failure(errorDescription: "프록시를 만들 수 없습니다") }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        group.enter()
        var last = -1.0, vdone = false
        video.decoder.seek(to: origin)
        vin.requestMediaDataWhenReady(on: DispatchQueue(label: "hiw.proxy.v")) {
            while !vdone, vin.isReadyForMoreMediaData {
                guard let (pts, f) = video.decoder.next() else { vdone = true; break }
                let t = max(pts - origin, 0)
                guard t > last, let pb = video.scaler.convert(f) else { continue }
                last = t
                if !adaptor.append(pb, withPresentationTime: CMTime(seconds: t, preferredTimescale: 90000)) { vdone = true }
            }
            if vdone { vdone = false; vin.markAsFinished(); group.leave() }
        }
        if let (_, decoder, ain) = audio {
            group.enter()
            let pcm = FFPCM(); var adone = false
            ain.requestMediaDataWhenReady(on: DispatchQueue(label: "hiw.proxy.a")) {
                while !adone, ain.isReadyForMoreMediaData {
                    guard let (pts, f) = decoder.next() else { adone = true; break }
                    if let sb = pcm.convert(pts - origin, f), !ain.append(sb) { adone = true }
                }
                if adone { adone = false; ain.markAsFinished(); group.leave() }
            }
        }
        group.wait()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed, last >= 0 else { throw writer.error ?? Failure(errorDescription: "프록시 생성 실패") }
    }
}
