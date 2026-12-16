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
}
