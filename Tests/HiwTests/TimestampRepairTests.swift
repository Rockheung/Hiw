import CFFmpeg
import CoreVideo
import XCTest
@testable import Hiw

/// 시간표 보정 (B 프레임인데 ctts 없는 mp4) 감지와 표시 순서
final class TimestampRepairTests: XCTestCase {
    /// 분석에 쓴 잘린 파일 (없으면 만든 파일, synth): clip.mp4 = ctts 없음, ctts.mp4 = ctts 있음
    static let dir = ProcessInfo.processInfo.environment["HIW_RETIME_DIR"] ?? "/private/tmp/claude-501/s/679429314252/scratchpad/fc2"

    /// 분석에 쓴 실제 파일이 있으면 그것, 없으면 만든 파일 (#37: 개인 파일 없이도 돈다)
    private func file(_ name: String) throws -> URL {
        let u = URL(fileURLWithPath: Self.dir).appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: u.path) { return u }
        let m = try Self.synth()
        return name == "ctts.mp4" ? m.good : m.bad
    }
    /// 만든 시간표 보정 파일: libx264 B 프레임 mp4 (good) 와, 같은 파일에서 ctts 상자 이름만 free 로 바꿔
    /// 표시 시각을 지운 것 (bad: B 프레임인데 pts == dts — 문제의 파일과 같은 꼴)
    static func synth() throws -> (good: URL, bad: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hiw-retime-synth")
        let good = dir.appendingPathComponent("ctts.mp4"), bad = dir.appendingPathComponent("clip.mp4")
        if FileManager.default.fileExists(atPath: bad.path) { return (good, bad) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let ff = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw XCTSkip("ffmpeg 없음 (시험 파일을 만들 수 없음)") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ff)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=30000/1001:d=12", "-c:v", "libx264", "-bf", "3", "-g", "60", "-pix_fmt", "yuv420p", "-y", good.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw XCTSkip("libx264 로 만들지 못함") }
        var d = try Data(contentsOf: good)
        guard let r = d.range(of: Data("ctts".utf8)) else { throw XCTSkip("ctts 없음 (B 프레임이 안 생김)") }
        d.replaceSubrange(r, with: Data("free".utf8))
        try d.write(to: bad)
        return (good, bad)
    }

    func testDetectsMissingCtts() throws {
        let bad = try file("clip.mp4"), good = try file("ctts.mp4")
        let step = try XCTUnwrap(TimestampRepair.detect(try FFPacketSource(bad)))
        XCTAssertEqual(step, 1001.0 / 30000, accuracy: 1e-4)
        XCTAssertNil(TimestampRepair.detect(try FFPacketSource(good)))      // 같은 영상, ctts 있음
    }

    /// 정상 파일: B 프레임 있는 mp4 (ctts 있음), B 프레임 없는 mp4 — 둘 다 보정하지 않는다
    func testNormalFilesNotDetected() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hiw-retime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ff = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let ff else { throw XCTSkip("ffmpeg 없음") }
        for (name, args) in [("b.mp4", ["-bf", "3"]), ("nob.mp4", ["-bf", "0"])] {
            let out = tmp.appendingPathComponent(name)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ff)
            p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x240:r=30:d=4", "-c:v", "libx264"] + args + ["-y", out.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw XCTSkip("libx264 로 만들지 못함") }
            XCTAssertNil(TimestampRepair.detect(try FFPacketSource(out)), name)
        }
    }

    /// 보정한 디코딩: 시각이 표시 순서로 일정하게 늘고, 내용도 순서대로 (n, n+2 가 n+1 보다 서로 가까운 '뒤바뀐' 세 장이 없다)
    func testRetimedOrder() throws { try retimedOrder(hardware: false) }
    /// FFmpeg 의 VideoToolbox 가속으로도 같은 순서 (디코더가 POC 로 순서를 맞춘다)
    func testRetimedOrderHardware() throws { try retimedOrder(hardware: true) }

    private func retimedOrder(hardware: Bool) throws {
        let bad = try file("clip.mp4")
        let r = try SoftwareVideoReader(url: bad, maxWidth: 320, hardware: hardware)
        let step = try XCTUnwrap(r.retime)
        var times: [Double] = [], prints: [[Float]] = []
        r.decode(from: r.source.startTime + 2) { t, f in
            times.append(t)
            if hardware { XCTAssertEqual(f.pointee.format, AV_PIX_FMT_VIDEOTOOLBOX.rawValue, "하드웨어 프레임") }
            if let pb = r.image(f) { prints.append(Self.luma(pb)) }
            return times.count < 150
        }
        XCTAssertEqual(times.count, 150)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertEqual(b - a, step, accuracy: 1e-6) }
        func d(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(a.count) }
        var swapped = 0
        for i in 2..<prints.count {
            let d1 = d(prints[i - 2], prints[i - 1]), d2 = d(prints[i - 1], prints[i]), d02 = d(prints[i - 2], prints[i])
            if d02 < max(d1, d2) * 0.8, max(d1, d2) > 0.5 { swapped += 1 }
        }
        print("RETIME hardware=\(hardware) swapped triplets \(swapped)/\(prints.count - 2)")
        XCTAssertLessThanOrEqual(swapped, 2)
    }

    static func luma(_ pb: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        var v: [Float] = []
        for y in stride(from: 0, to: h, by: 8) { for x in stride(from: 0, to: w, by: 8) { v.append(Float(p[y * bpr + x])) } }
        return v
    }
}

extension TimestampRepairTests {
    /// 실제 파일 (HIW_RETIME_FILE): 감지 시간, 소프트 경로에서 키프레임 경계 프레임이 나오고 시각이 맞는가
    func testRealFile() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_RETIME_FILE"] else { throw XCTSkip("HIW_RETIME_FILE 없음") }
        let url = URL(fileURLWithPath: path)
        let t0 = Date()
        let step = TimestampRepair.step(for: url)
        print(String(format: "RETIME detect %.0fms step=%@", Date().timeIntervalSince(t0) * 1000, step.map { String($0) } ?? "nil"))
        let s = try await SoftFrameSource.make(url: url)
        XCTAssertTrue(s.retimed)
        while s.keyframes.count < 12 { try await Task.sleep(nanoseconds: 50_000_000) }
        let kf = s.keyframes
        for k in [3, 10] where kf.count > k + 1 {
            let lo = s.frameIndex(round: kf[k])
            for i in [lo, lo + 1, lo - 1, lo + 37] {
                s.request(i, dir: 0)
                let t1 = Date()
                while s.frame(i) == nil, Date().timeIntervalSince(t1) < 20 { try await Task.sleep(nanoseconds: 5_000_000) }
                XCTAssertNotNil(s.frame(i), "frame \(i)")
                print(String(format: "RETIME frame %d (키프레임 %d 기준 %+d) %.2fs", i, k, i - lo, Date().timeIntervalSince(t1)))
            }
        }
    }
}
