import AVFoundation
import XCTest
@testable import Hiw

/// 네이티브 시간표 보정 (참조 영상): AVFoundation 으로 읽어 표시 순서가 맞는가
final class RetimeMovieTests: XCTestCase {
    private func files() -> [URL] {
        var out = [URL(fileURLWithPath: TimestampRepairTests.dir).appendingPathComponent("clip.mp4")]
        if let f = ProcessInfo.processInfo.environment["HIW_RETIME_FILE"] { out.append(URL(fileURLWithPath: f)) }
        return out.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 뒤바뀐 세 장 수 (n, n+2 가 n+1 보다 서로 가까움), 시각이 늘기만 하는가. at 초부터 count 장
    static func order(_ asset: AVAsset, at: Double, count: Int) async throws -> (swapped: Int, frames: Int, monotonic: Bool) {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let vt = try XCTUnwrap(tracks.first)
        let r = try AVAssetReader(asset: asset)
        r.timeRange = CMTimeRange(start: CMTime(seconds: at, preferredTimescale: 600), duration: .positiveInfinity)
        let o = AVAssetReaderTrackOutput(track: vt, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        r.add(o); r.startReading()
        var prints: [[Float]] = [], last = -Double.infinity, mono = true
        while prints.count < count, let s = o.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(s) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(s).seconds
            if t <= last { mono = false }; last = t
            prints.append(TimestampRepairTests.luma(pb))
        }
        r.cancelReading()
        func d(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(a.count) }
        var swapped = 0
        for i in 2..<max(prints.count, 2) {
            let d1 = d(prints[i - 2], prints[i - 1]), d2 = d(prints[i - 1], prints[i]), d02 = d(prints[i - 2], prints[i])
            if d02 < max(d1, d2) * 0.8, max(d1, d2) > 0.5 { swapped += 1 }
        }
        return (swapped, prints.count, mono)
    }

    static func first(_ asset: AVAsset) async throws -> (t: Double, v: [Float]) {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let r = try AVAssetReader(asset: asset)
        let o = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        r.add(o); r.startReading(); defer { r.cancelReading() }
        while let s = o.copyNextSampleBuffer() {
            if let pb = CMSampleBufferGetImageBuffer(s) { return (CMSampleBufferGetPresentationTimeStamp(s).seconds, TimestampRepairTests.luma(pb)) }
        }
        throw XCTSkip("프레임 없음")
    }

    func testReferenceMovieOrder() async throws {
        let fs = files()
        guard !fs.isEmpty else { throw XCTSkip("시험 파일 없음") }
        for url in fs {
            let t0 = Date()
            let m = try await RetimeMovie.build(url: url)
            let built = Date().timeIntervalSince(t0)
            let src = AVURLAsset(url: url)
            let sd = try await src.load(.duration).seconds, md = try await m.load(.duration).seconds
            let audio = try await m.loadTracks(withMediaType: .audio).count
            let at = min(sd / 2, 10.0)
            let before = try await Self.order(src, at: at, count: 120)
            let after = try await Self.order(m, at: at, count: 120)
            print(String(format: "REFMOV %@ build=%.2fs dur src=%.3f movie=%.3f audio=%d swapped src=%d/%d movie=%d/%d mono=%d",
                         url.lastPathComponent, built, sd, md, audio, before.swapped, before.frames, after.swapped, after.frames, after.monotonic ? 1 : 0))
            XCTAssertEqual(after.swapped, 0)
            XCTAssertTrue(after.monotonic)
            XCTAssertEqual(md, sd, accuracy: 0.2)
            XCTAssertEqual(after.frames, 120)
            // 자리: 첫 프레임 (IDR, 디코딩·표시 모두 처음) 이 원본과 같은 시각에 — 소리와 어긋나지 않는다
            let a = try await Self.first(src), b = try await Self.first(m)
            print(String(format: "REFMOV first frame t src=%.4f movie=%.4f", a.t, b.t))
            XCTAssertEqual(a.t, b.t, accuracy: 0.001)
            // 원본이 편집 목록으로 앞을 건너뛰면 원본의 첫 프레임 자체가 디코딩 순서라 틀린 프레임일 수 있다: 차이는 보고만
            print(String(format: "REFMOV first frame luma diff %.2f", zip(a.v, b.v).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(a.v.count)))
        }
    }
}
