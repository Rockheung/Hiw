import XCTest
import VideoToolbox
@testable import Hiw

/// ProRes 422 LT 압축 세션 수별 처리량 (수동: HIW_BENCH_PRORES=1). 1600x2844 NV12
final class ProResThroughputTests: XCTestCase {
    func testSessions() throws {
        guard ProcessInfo.processInfo.environment["HIW_BENCH_PRORES"] != nil else { throw XCTSkip("HIW_BENCH_PRORES 없음") }
        let w = 1600, h = 2844, frames = 240
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, []); memset(CVPixelBufferGetBaseAddressOfPlane(pb!, 0), 0x80, CVPixelBufferGetBytesPerRowOfPlane(pb!, 0) * h)
        for y in 0..<h { CVPixelBufferGetBaseAddressOfPlane(pb!, 0)!.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(pb!, 0)).storeBytes(of: UInt8(y & 255), as: UInt8.self) }
        CVPixelBufferUnlockBaseAddress(pb!, [])
        let src = pb!
        for n in 1...4 {
            let sessions: [VTCompressionSession] = (0..<n).compactMap { _ in
                var s: VTCompressionSession?
                VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_AppleProRes422LT,
                                           encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                           outputCallback: nil, refcon: nil, compressionSessionOut: &s)
                if let s { VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse) }
                return s
            }
            let t0 = Perf.now()
            DispatchQueue.concurrentPerform(iterations: n) { i in
                for f in 0..<(frames / n) {
                    VTCompressionSessionEncodeFrame(sessions[i], imageBuffer: src, presentationTimeStamp: CMTime(value: Int64(f), timescale: 1),
                                                    duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, _ in }
                }
                VTCompressionSessionCompleteFrames(sessions[i], untilPresentationTimeStamp: .invalid)
            }
            print(String(format: "prores sessions %d: %.1f fps", n, Double(frames / n * n) / (Perf.now() - t0)))
            sessions.forEach { VTCompressionSessionInvalidate($0) }
        }
    }
}
