import AVFoundation
import CFFmpeg

/// 그리드 칸에 작게 표시할 영상 정보: 해상도 등급(4K/1080p…)과 비트레이트.
enum MediaInfo {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [URL: Badge] = [:]
    struct Badge: Sendable { let type: String; let spec: String }   // type: 'webm · vp9', spec: '4K · 10.2 Mbps'

    private static func codecName(fourcc c: UInt32) -> String {
        let s = String(bytes: [UInt8((c >> 24) & 255), UInt8((c >> 16) & 255), UInt8((c >> 8) & 255), UInt8(c & 255)], encoding: .ascii) ?? "?"
        switch s { case "avc1", "avc3": return "h264"
        case "hvc1", "hev1": return "hevc"
        case "av01": return "av1"
        case "vp09": return "vp9"
        case "vp08": return "vp8"
        case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x": return "prores"
        case "mp4v": return "mpeg4"
        case "jpeg", "mjpa", "mjpb": return "mjpeg"
        default: return s.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    static func badge(for url: URL) async -> Badge? {
        lock.lock(); let hit = cache[url]; lock.unlock()
        if let hit { return hit }
        var w = 0.0, h = 0.0, bps = 0.0
        var codec = ""
        let asset = AVURLAsset(url: url)
        if let tr = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await tr.load(.naturalSize), let t = try? await tr.load(.preferredTransform) {
            let d = size.applying(t); w = abs(d.width); h = abs(d.height)
            bps = Double((try? await tr.load(.estimatedDataRate)) ?? 0)
            if let fd = (try? await tr.load(.formatDescriptions))?.first { codec = codecName(fourcc: CMFormatDescriptionGetMediaSubType(fd)) }
        } else if let input = try? FFInput(url), let v = input.best(AVMEDIA_TYPE_VIDEO) {
            // AVFoundation 이 못 여는 컨테이너
            let st = input.stream(v), par = st.pointee.codecpar!.pointee
            codec = String(cString: avcodec_get_name(par.codec_id))
            w = Double(par.width); h = Double(par.height)
            if FFVideoReader.rotation(st) % 180 != 0 { swap(&w, &h) }
            bps = Double(par.bit_rate > 0 ? par.bit_rate : input.fmt!.pointee.bit_rate)
        }
        if bps <= 0, let dur = try? await asset.load(.duration).seconds, dur.isFinite, dur > 0,
           let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int {
            bps = Double(size) * 8 / dur       // 트랙 정보가 없으면 파일 크기 / 길이 (오디오 포함 근사)
        }
        guard w > 0, h > 0 else { return nil }
        let short = min(w, h)
        let res = short >= 2000 ? "4K" : short >= 1400 ? "1440p" : short >= 1000 ? "1080p" : short >= 700 ? "720p" : "\(Int(short))p"
        var s = res
        if bps > 0 { s += bps >= 1e6 ? String(format: " · %.1f Mbps", bps / 1e6) : String(format: " · %.0f kbps", bps / 1e3) }
        let ext = url.pathExtension.lowercased()
        let type = [ext, codec].filter { !$0.isEmpty }.reduce("") { $0.isEmpty ? $1 : ($0 == $1 ? $0 : "\($0) · \($1)") }
        let b = Badge(type: type, spec: s)
        lock.lock(); cache[url] = b; lock.unlock()
        return b
    }
}
