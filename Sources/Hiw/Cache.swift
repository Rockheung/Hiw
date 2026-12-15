import UniformTypeIdentifiers
import AppKit
import AVFoundation
import CryptoKit
import QuickLookThumbnailing

/// 메모리(NSCache) + 디스크(~/Library/Caches/Hiw) 2단 썸네일 캐시.
final class ThumbCache: @unchecked Sendable {
    static let shared = ThumbCache()
    private let mem = NSCache<NSString, NSImage>()
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiw")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    init() { mem.totalCostLimit = 512 << 20 }

    func key(_ url: URL, _ tag: String) -> String {
        let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let h = SHA256.hash(data: Data("\(url.path)|\(m)|\(tag)".utf8))
        return h.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    func get(_ k: String) -> NSImage? {
        if let i = mem.object(forKey: k as NSString) { return i }
        let f = dir.appendingPathComponent(k + ".jpg")
        if let i = NSImage(contentsOf: f) { mem.setObject(i, forKey: k as NSString, cost: 1 << 18); return i }
        return nil
    }
    func put(_ k: String, cg: CGImage) -> NSImage {
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        mem.setObject(img, forKey: k as NSString, cost: cg.width * cg.height * 4)
        let f = dir.appendingPathComponent(k + ".jpg")
        if let d = CGImageDestinationCreateWithURL(f as CFURL, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(d, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            CGImageDestinationFinalize(d)
        }
        return img
    }

    /// 그리드용: QuickLook 이 이미지/영상/RAW 등 전부 처리.
    static func imageIOThumb(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary)
    }

    func gridThumb(_ url: URL, size: CGFloat = 256) async -> NSImage? {
        let k = key(url, "grid\(Int(size))")
        if let i = get(k) { return i }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size),
                                               scale: 2, representationTypes: .thumbnail)
        guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) else {
            // QuickLook 은 확장자와 실제 내용이 다른 파일(PNG 인데 .jpg 등)을 못 만든다 → 내용을 보는 ImageIO 로 대체
            if let cg = Self.imageIOThumb(url, maxPixel: Int(size * 2)) { return put(k, cg: cg) }
            // QuickLook 이 못 만드는 영상(webm/mkv 등)은 ffmpeg 로 대표 프레임을 뽑는다.
            guard let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .movie) || t.conforms(to: .video) || videoExts.contains(url.pathExtension.lowercased()),
                  let img = await SoftFrameSource.poster(url: url, size: size), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return put(k, cg: cg)
        }
        return put(k, cg: rep.cgImage)
    }
}

enum Keyframes {
    /// 압축 샘플의 sync 플래그만 읽어 키프레임 PTS 수집 — 디코딩 없음.
    /// 재생을 막지 않도록 뒤에서 돌리고, 모은 만큼을 progress 로 조금씩 알린다 (인덱스가 없는 큰 파일도 시간 제한 없이 끝까지).
    /// 작업(Task)이 취소되면 중단하고 CancellationError 를 던진다.
    static func times(of asset: AVAsset, progress: (@Sendable ([CMTime]) async -> Void)? = nil) async throws -> (times: [CMTime], invalid: Int) {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return ([], 0) }
        let segs = (try? await track.load(.segments)) ?? []
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var result: [CMTime] = []; var invalid = 0
        var lastReport = Date()
        while let sb = out.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
            let att = a?.first
            // 속성이 없는 샘플(스트림 마지막 등)이나 다른 프레임에 의존하는 샘플은 키프레임이 아니다.
            let notSync = att == nil
                || ((att?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
                || ((att?[kCMSampleAttachmentKey_DependsOnOthers] as? Bool) ?? false)
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if !notSync { if pts.isNumeric { result.append(pts) } else { invalid += 1 } }
            if let progress, Date().timeIntervalSince(lastReport) > 0.5 {
                lastReport = Date()
                await progress(finish(result, segs))
            }
        }
        if reader.status == .failed, result.isEmpty { throw reader.error ?? CocoaError(.fileReadUnknown) }
        return (finish(result, segs), invalid)
    }

    /// 미디어 시간 → 재생 타임라인(편집 목록 반영) 후 정렬·중복 제거.
    private static func finish(_ raw: [CMTime], _ segs: [AVAssetTrackSegment]) -> [CMTime] {
        var result = raw
        if !segs.isEmpty {
            result = result.compactMap { pts in
                for seg in segs where !seg.isEmpty {
                    let src = seg.timeMapping.source, dst = seg.timeMapping.target
                    guard src.duration.seconds > 0, pts >= src.start, pts < src.end else { continue }
                    let ratio = dst.duration.seconds / src.duration.seconds
                    let off = CMTimeSubtract(pts, src.start)
                    return CMTimeAdd(dst.start, CMTimeMultiplyByFloat64(off, multiplier: ratio))
                }
                return nil   // 편집으로 잘려나간 구간
            }
        }
        var uniq: [CMTime] = []
        for t in result.sorted() where uniq.last.map({ t.seconds - $0.seconds > 0.0005 }) ?? true { uniq.append(t) }
        return uniq
    }

    /// 키프레임 썸네일 스트림. 캐시 히트는 즉시, 미스는 병렬 디코딩.
    static func thumb(url: URL, asset: AVAsset, at t: CMTime, maxSize: CGFloat = 320) async -> NSImage? {
        let k = ThumbCache.shared.key(url, "kf\(t.value)/\(t.timescale)/\(Int(maxSize))")
        if let i = ThumbCache.shared.get(k) { return i }
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        g.maximumSize = CGSize(width: maxSize, height: maxSize)
        guard let r = try? await g.image(at: t) else { return nil }
        return ThumbCache.shared.put(k, cg: r.image)
    }
}

/// UTType 이 영상으로 인식하지 못할 수 있는 확장자 (IINA 등이 없는 환경 대비)
let videoExts: Set<String> = ["webm", "mkv", "avi", "flv", "wmv", "ogv", "m2ts", "mts", "vob"]
