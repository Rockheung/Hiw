import Foundation

/// 열화 없는 변환: 영상 스트림은 항상 -c copy(비트 동일), 컨테이너만 mov 로 교체하고 PTS 재생성.
/// 오디오는 mov 호환 코덱이면 copy, 아니면 ALAC(무손실)로.
enum Converter {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
    static let ffprobe = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].first { FileManager.default.isExecutableFile(atPath: $0) }

    static let videoOK: Set<String> = ["h264", "hevc", "prores", "mpeg4", "mjpeg"]
    static let audioOK: Set<String> = ["aac", "ac3", "eac3", "mp3", "alac"]

    static func run(_ exe: String, _ args: [String]) throws -> (Int32, Data, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let o = Pipe(), e = Pipe(); p.standardOutput = o; p.standardError = e; p.standardInput = nil
        try p.run()
        let eh = Task.detached { e.fileHandleForReading.readDataToEndOfFile() }
        let od = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let es = String(data: (try? awaitSync(eh)) ?? Data(), encoding: .utf8) ?? ""
        return (p.terminationStatus, od, es)
    }
    private static func awaitSync(_ t: Task<Data, Never>) throws -> Data {
        let sem = DispatchSemaphore(value: 0); var r = Data()
        Task { r = await t.value; sem.signal() }; sem.wait(); return r
    }

    static func losslessRemux(_ src: URL) async throws -> URL {
        try await Task.detached { () -> URL in
            guard let ffmpeg, let ffprobe else { throw Failure(errorDescription: "ffmpeg 가 없습니다 (brew install ffmpeg)") }
            let (rc, data, _) = try run(ffprobe, ["-v", "error", "-show_entries", "stream=index,codec_type,codec_name", "-of", "json", src.path])
            guard rc == 0, let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let streams = j["streams"] as? [[String: Any]] else { throw Failure(errorDescription: "ffprobe 실패 — 미디어 파일이 아닐 수 있습니다") }
            guard let v = streams.first(where: { $0["codec_type"] as? String == "video" }),
                  let vc = v["codec_name"] as? String else { throw Failure(errorDescription: "영상 스트림이 없습니다") }
            guard videoOK.contains(vc) else {
                throw Failure(errorDescription: "영상 코덱 \(vc) 는 macOS 가 디코딩하지 못해, 비트를 보존한 복사로는 해결되지 않습니다")
            }
            var args = ["-nostdin", "-y", "-v", "error", "-fflags", "+genpts", "-i", src.path, "-map", "0:v:0", "-c:v", "copy"]
            if vc == "hevc" { args += ["-tag:v", "hvc1"] }
            if let a = streams.first(where: { $0["codec_type"] as? String == "audio" }), let ac = a["codec_name"] as? String {
                args += ["-map", "0:a:0", "-c:a", (audioOK.contains(ac) || ac.hasPrefix("pcm_")) ? "copy" : "alac"]
            }
            // 원본 옆에 쓰되 쓰기 불가면 캐시로
            var dir = src.deletingLastPathComponent()
            if !FileManager.default.isWritableFile(atPath: dir.path) {
                dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiw/converted")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let out = dir.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".fixed.mov")
            args += ["-movflags", "+faststart", out.path]
            let (rc2, _, err) = try run(ffmpeg, args)
            guard rc2 == 0 else { try? FileManager.default.removeItem(at: out); throw Failure(errorDescription: "변환 실패: \(err.suffix(300))") }
            return out
        }.value
    }

    /// 이 Mac 이 디코딩하지 못하는 코덱(AV1 등)용 '미리보기 프록시'. 손실 변환(HEVC 12Mbps, 최대 1080p).
    /// ffmpeg(libdav1d 등)로 디코딩 → hevc_videotoolbox 로 인코딩. 키프레임은 1초마다.
    static func previewProxy(_ src: URL) async throws -> URL {
        try await Task.detached { () -> URL in
            guard let ffmpeg else { throw Failure(errorDescription: "ffmpeg 가 없습니다 (brew install ffmpeg)") }
            var dir = src.deletingLastPathComponent()
            if !FileManager.default.isWritableFile(atPath: dir.path) {
                dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiw/converted")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let out = dir.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".proxy.mp4")
            let args = ["-nostdin", "-y", "-v", "error", "-i", src.path,
                        "-map", "0:v:0", "-map", "0:a:0?",
                        "-vf", "scale='min(1920,iw)':-2",
                        "-c:v", "hevc_videotoolbox", "-b:v", "12M", "-tag:v", "hvc1", "-g", "60",
                        "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", out.path]
            let (rc, _, err) = try run(ffmpeg, args)
            guard rc == 0 else { try? FileManager.default.removeItem(at: out); throw Failure(errorDescription: "프록시 생성 실패: \(err.suffix(300))") }
            return out
        }.value
    }
}
