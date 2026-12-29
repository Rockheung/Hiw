import CoreVideo
import XCTest
@testable import Hiw

final class IntraProxyTests: XCTestCase {
    /// 709 표시를 단 NV12 그라데이션
    private func frame(_ w: Int, _ h: Int, seed: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
        let p = pb!
        CVPixelBufferLockBaseAddress(p, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
        for r in 0..<h { for c in 0..<w { y[r * ys + c] = UInt8(16 + (c * 200 / w + seed) % 219) } }
        let uv = CVPixelBufferGetBaseAddressOfPlane(p, 1)!.assumingMemoryBound(to: UInt8.self)
        let uvs = CVPixelBufferGetBytesPerRowOfPlane(p, 1)
        for r in 0..<(h / 2) { for c in 0..<(w / 2) { uv[r * uvs + 2 * c] = UInt8(64 + r * 128 / (h / 2)); uv[r * uvs + 2 * c + 1] = 180 } }
        CVPixelBufferUnlockBaseAddress(p, [])
        CVBufferSetAttachment(p, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return p
    }

    private func meanY(_ p: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p), st = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
        let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0
        for r in 0..<h { for c in 0..<w { sum += Double(y[r * st + c]) } }
        return sum / Double(w * h)
    }

    private func meanAbsDiff(_ a: CVPixelBuffer, _ b: CVPixelBuffer, plane: Int) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(a, plane) * (plane == 1 ? 2 : 1), h = CVPixelBufferGetHeightOfPlane(a, plane)
        let pa = CVPixelBufferGetBaseAddressOfPlane(a, plane)!.assumingMemoryBound(to: UInt8.self)
        let pb = CVPixelBufferGetBaseAddressOfPlane(b, plane)!.assumingMemoryBound(to: UInt8.self)
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, plane), sb = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        var sum = 0.0
        for r in 0..<h { for c in 0..<w { sum += abs(Double(pa[r * sa + c]) - Double(pb[r * sb + c])) } }
        return sum / Double(w * h)
    }

    func testRoundTripKeepsPixelsAndColorTags() throws {
        for codec in IntraProxy.Codec.allCases {
            // ProRes 는 하드웨어 인코더가 있을 때만 만든다 (없는 Mac·가상 머신에서는 앱도 JPEG 를 쓴다)
            if codec == .prores, IntraProxy(width: 320, height: 180, prefer: .prores)?.codec != .prores { print("roundtrip prores: 하드웨어 인코더 없음 → 건너뜀"); continue }
            try roundTrip(codec)
        }
    }

    private func roundTrip(_ codec: IntraProxy.Codec) throws {
        let proxy = try XCTUnwrap(IntraProxy(width: 320, height: 180, prefer: codec))
        XCTAssertEqual(proxy.codec, codec)
        let src = frame(320, 180, seed: 0)
        proxy.add(7, src)
        proxy.flush()
        XCTAssertTrue(proxy.contains(7))
        XCTAssertFalse(proxy.contains(8))
        let out = try XCTUnwrap(proxy.image(7))
        XCTAssertEqual(CVPixelBufferGetWidth(out), 320)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(out), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let dy = meanAbsDiff(src, out, plane: 0), duv = meanAbsDiff(src, out, plane: 1)
        // 밝기 이득 오차 없음: 평균 Y 가 원본과 같아야 한다 (ProRes 를 4:2:0 으로 바로 풀면 밝은 쪽이 +0.8 밝아졌다)
        XCTAssertEqual(meanY(out), meanY(src), accuracy: 0.15, "\(codec) 평균 밝기")
        print("roundtrip \(codec) mean abs diff Y=\(dy) UV=\(duv) bytes=\(proxy.usedBytes)")
        XCTAssertLessThan(dy, 3)
        XCTAssertLessThan(duv, 3)
        // 색 정보는 원본 것만 (VideoToolbox 가 추측해 붙인 색 공간이 남으면 밝기가 달라 보인다)
        let srcKeys = Set((CVBufferCopyAttachments(src, .shouldPropagate) as? [String: Any] ?? [:]).keys)
        let outKeys = Set((CVBufferCopyAttachments(out, .shouldPropagate) as? [String: Any] ?? [:]).keys)
        XCTAssertEqual(outKeys, srcKeys)
        let m = CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) as? String
        XCTAssertEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    }

    func testEvictsFarthestFromFocusFirst() throws {
        let proxy = try XCTUnwrap(IntraProxy(width: 320, height: 180, budget: 1 << 30))
        proxy.focus = 0
        proxy.add(0, frame(320, 180, seed: 0))
        proxy.flush()
        let one = proxy.usedBytes
        XCTAssertGreaterThan(one, 0)
        // 세 장이면 넘치는 용량, 넘치면 90% 까지 비운다: 0, 30, 10 → 30 버림 → 11 → 0 버림
        let p2 = try XCTUnwrap(IntraProxy(width: 320, height: 180, budget: one * 3 - 1))
        p2.focus = 10
        for i in [0, 30, 10, 11] { p2.add(i, frame(320, 180, seed: 0)); p2.flush() }      // 같은 그림: 압축 크기가 같다
        XCTAssertTrue(p2.contains(10))
        XCTAssertTrue(p2.contains(11))
        XCTAssertFalse(p2.contains(30))
        XCTAssertFalse(p2.contains(0))
        XCTAssertTrue(p2.covers(10, 11))
        XCTAssertFalse(p2.covers(0, 31))
    }

    /// 버린 뒤 도착한 압축 결과는 받지 않는다 (색인이 바뀌어 프레임 번호가 달라졌을 수 있다)
    func testResultsSubmittedBeforeRemoveAreDiscarded() throws {
        let proxy = try XCTUnwrap(IntraProxy(width: 320, height: 180))
        for i in 0..<8 { proxy.add(i, frame(320, 180, seed: i)) }
        proxy.removeAll()
        proxy.flush()
        XCTAssertEqual(proxy.count, 0)
        XCTAssertFalse(proxy.contains(3))
        proxy.add(3, frame(320, 180, seed: 3))      // 버린 뒤에는 다시 맡길 수 있다
        proxy.flush()
        XCTAssertTrue(proxy.has(3))
    }

    /// 끝난 프레임만 covers 에 들고, 들어올 때 onStored 로 알린다
    func testCoversCountsOnlyFinishedFrames() throws {
        let proxy = try XCTUnwrap(IntraProxy(width: 320, height: 180))
        var stored: [Int] = []
        let l = NSLock()
        proxy.onStored = { i in l.lock(); stored.append(i); l.unlock() }
        proxy.add(0, frame(320, 180, seed: 0))
        // 압축 중(맡겼지만 아직 없음)이면 contains 는 참, covers 는 거짓이어야 한다. 끝나는 시점은 정할 수 없어 한 번에 읽은 값끼리만 비교한다.
        XCTAssertTrue(proxy.contains(0))
        proxy.flush()
        XCTAssertTrue(proxy.covers(0, 1))
        l.lock(); XCTAssertEqual(stored, [0]); l.unlock()
    }

    func testDecodeCostIsDistanceFromOwnKeyframe() {
        let keys = [0, 100, 200]
        XCTAssertEqual(IntraProxy.decodeCost(99, keys: keys), 99)      // 다음 키프레임 바로 앞: 가장 비싸다
        XCTAssertEqual(IntraProxy.decodeCost(101, keys: keys), 1)      // 키프레임 바로 뒤: 싸다
        XCTAssertEqual(IntraProxy.decodeCost(100, keys: keys), 0)
    }

    /// 지금 위치에 가까운 구간부터 남기고, 같은 구간 안에서는 키프레임에서 먼(다시 디코딩하기 비싼) 프레임을 남긴다
    func testEvictionKeepsNearGopsThenCostlyFrames() throws {
        let one = try XCTUnwrap(IntraProxy(width: 320, height: 180, budget: 1 << 30))
        one.add(0, frame(320, 180, seed: 0)); one.flush()
        let size = one.usedBytes
        // 용량 6.8장: 7장째에 넘쳐 90%(6.1장)까지 → 1장씩 버린다
        let p = try XCTUnwrap(IntraProxy(width: 320, height: 180, budget: size * 6 + size * 8 / 10))
        p.keyFrames = [0, 100, 200, 300]
        p.focus = 150                                    // 구간 1
        // 구간 1 의 3장, 구간 2 의 2장, 구간 3 의 2장 → 7장째에 넘쳐 1장을 버린다: 가장 먼 구간 3 중 싼 것(301)
        for i in [101, 150, 199, 201, 298, 301, 399] { p.add(i, frame(320, 180, seed: 0)); p.flush() }
        XCTAssertFalse(p.has(301))
        XCTAssertTrue(p.has(399))
        for i in [101, 150, 199, 201, 298] { XCTAssertTrue(p.has(i), "\(i)") }
        // 한 장 더(구간 1): 구간 3 의 남은 1장이 버려진다
        p.add(120, frame(320, 180, seed: 0)); p.flush()
        XCTAssertFalse(p.has(399))
        XCTAssertTrue(p.has(120))
    }

    /// 단계 크기: 480 → 화면 절반 → 화면 크기 그대로 (맨 위가 원래 프록시 크기)
    func testTierSizesFollowDisplay() throws {
        let p = try XCTUnwrap(TieredProxy(width: 1600, height: 2844, source: nil, budget: 64 << 20))
        XCTAssertEqual(p.tiers.map { [$0.width, $0.height] }, [[270, 480], [800, 1422], [1600, 2844]])
        let small = try XCTUnwrap(TieredProxy(width: 640, height: 360, source: nil, budget: 64 << 20))
        XCTAssertEqual(small.tiers.map { [$0.width, $0.height] }, [[480, 270], [640, 360]])
    }
}
