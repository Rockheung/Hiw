import VideoToolbox
import XCTest
@testable import Hiw

/// 불릿 모드 역방향 스텝 측정 (수동 실행). HIW_BENCH_FILE=영상 경로, HIW_BENCH_MODE=old|prefetch|proxy
/// old: bullet·프록시 없음 (스케줄러 변경은 포함 — 변경 전 코드와 같지 않다) / prefetch: bullet 이웃 구간 미리 디코딩만 / proxy: 부분 인트라 프록시까지
final class ProxyBench: XCTestCase {
    func testBulletBackwardSteps() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let mode = env["HIW_BENCH_MODE"] ?? "proxy"
        setenv("HIW_PROXY", mode == "proxy" ? "1" : "0", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = env["HIW_BENCH_HW"] == "1"      // 기본은 CPU 전용, 1 이면 하드웨어 엔진도
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        s.bullet = mode != "old"
        let top = Int(env["HIW_BENCH_TOP"] ?? "") ?? 1210, bottom = Int(env["HIW_BENCH_BOTTOM"] ?? "") ?? 810
        let interval = Double(env["HIW_BENCH_INTERVAL"] ?? "") ?? 0.05

        Perf.enabled = true; _ = Perf.stats(reset: true)
        func show(_ i: Int, dir: Int) async -> Double {
            let t0 = Date()
            s.request(i, dir: dir)
            while true {
                let c0 = Perf.now()
                let hit = s.lookup(i) != nil
                if hit { Perf.record("bench.hit", Perf.now() - c0); break }      // 메인 스레드가 프레임을 꺼내는 비용 (프록시면 해제 포함)
                if Date().timeIntervalSince(t0) > 60 { XCTFail("프레임 \(i) 가 60초 안에 나오지 않음"); break }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            let w = Date().timeIntervalSince(t0)
            Perf.record("bench.latency", w)
            return w
        }
        if env["HIW_BENCH_PLAYFIRST"] == "1" {      // 먼저 재생하듯 정방향으로 지나간다 (bullet 아님): 지나간 프레임이 프록시에 남는가
            s.bullet = false
            var i = bottom
            while i < top { i += 1; s.request(i, dir: 1); while s.frame(i) == nil { try? await Task.sleep(nanoseconds: 2_000_000) } }
            try await Task.sleep(nanoseconds: 500_000_000)
            print(String(format: "BENCH %@ play-first: proxyFrames=%d", mode, s.proxyFrames))
            s.bullet = mode != "old"
        }
        if env["HIW_BENCH_BULLET"] == "0" { s.bullet = false }      // 빠른 스와이프 (bullet time 아님)
        _ = await show(top, dir: 0)
        // 손을 멈추고 있는 시간 (그동안 미리 채우기가 돈다)
        let idle = Double(env["HIW_BENCH_IDLE"] ?? "") ?? 0.3
        try await Task.sleep(nanoseconds: UInt64(idle * 1e9))
        func pass(_ name: String, from a: Int, to b: Int) async {
            var waits: [Double] = []
            let d = b > a ? 1 : -1
            var i = a
            while i != b {
                i += d
                let w = await show(i, dir: d)
                waits.append(w)
                if w > 0.05 { print(String(format: "LATE %@ idx=%d wait=%.3f", name, i, w)) }
                if w < interval { try? await Task.sleep(nanoseconds: UInt64((interval - w) * 1e9)) }
            }
            let late = waits.filter { $0 > 0.05 }
            print(String(format: "BENCH %@ %@ %@: steps=%d late(>50ms)=%d stall=%.2fs max=%.3fs proxyFrames=%d",
                         mode, (path as NSString).lastPathComponent, name, waits.count, late.count, late.reduce(0, +), waits.max() ?? 0, s.proxyFrames))
        }
        await pass("back1", from: top, to: bottom)
        await pass("fwd", from: bottom, to: top)
        await pass("back2", from: top, to: bottom)
        print(Perf.summary())
    }

    /// 빠른 스와이프(bullet 아님) 뒤, 가 보지 않은 구간으로 거꾸로 키프레임을 넘는다 (수동 실행).
    /// 화면처럼 목표가 없으면 목표 구간 키프레임을 대신 찾는다. 메인 스레드 lookup 비용은 bench.lookup.
    func testSwipeThenColdBackward() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        setenv("HIW_PROXY", "1", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = env["HIW_BENCH_HW"] == "1"
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        s.bullet = false
        let top = Int(env["HIW_BENCH_TOP"] ?? "") ?? 21000, bottom = Int(env["HIW_BENCH_BOTTOM"] ?? "") ?? 20400
        Perf.enabled = true; _ = Perf.stats(reset: true)
        let lookups = LockedCounter()
        // 화면 틱: 목표를 찾고, 없으면 키프레임 (softTick 처럼). 걸린 시간 기록
        func tick(_ i: Int, dir: Int) -> Bool {
            let t0 = Perf.now(); let r = s.lookup(i); Perf.record("bench.lookup", Perf.now() - t0); lookups.add()
            if r != nil { return true }
            if dir != 0, let key = s.keyframeIndex(of: wanted(i)) { let t1 = Perf.now(); _ = s.lookup(key); Perf.record("bench.lookup", Perf.now() - t1) }
            return false
        }
        func wanted(_ i: Int) -> Int { i }
        // 화면 스레드 흉내: 120Hz 로 지금 목표를 찾는다 (디코딩 스레드와 잠금을 다투는지)
        let target = LockedCounter(), stop = LockedCounter()
        let ui = Thread {
            while stop.n == 0 {
                let t0 = Perf.now(); _ = s.lookup(target.n); Perf.record("bench.uiLookup", Perf.now() - t0)
                Thread.sleep(forTimeInterval: 1.0 / 120)
            }
        }
        ui.qualityOfService = .userInteractive; ui.start()
        defer { stop.add() }
        // 1) 빠른 스와이프: 8ms 마다 6 프레임씩 정방향 (보이든 말든 다음 목표로)
        var i = bottom, skipped = 0
        while i < top {
            i = min(i + 6, top); target.set(i); s.request(i, dir: 1)
            if !tick(i, dir: 1) { skipped += 1 }
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        // 2) 가 보지 않은 앞쪽 구간: bottom 보다 두 구간 앞 키프레임 + 5 로 가서 한 장씩 거꾸로 (앞 구간 키프레임을 넘는다)
        let kf = s.keyframes
        let kb = s.keyframes.lastIndex(where: { s.frameIndex(round: $0) <= bottom }) ?? 0
        guard kb >= 2 else { throw XCTSkip("앞 구간 없음") }
        let start = s.frameIndex(round: kf[kb - 1]) + 5
        var waits: [Double] = []
        var j = start
        for step in 0..<20 {
            let d = step == 0 ? 0 : -1
            if step > 0 { j -= 1 }
            let t0 = Date()
            target.set(j); s.request(j, dir: d)
            while !tick(j, dir: d) {
                if Date().timeIntervalSince(t0) > 60 { XCTFail("프레임 \(j) 60초"); break }
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            let w = Date().timeIntervalSince(t0); waits.append(w)
            Perf.record("bench.latency", w)
            if step == 0 { try await Task.sleep(nanoseconds: UInt64((Double(env["HIW_BENCH_IDLE"] ?? "") ?? 0) * 1e9)) }      // 멈춰 있는 시간
            if w > 0.05 { print(String(format: "LATE cold idx=%d wait=%.3f exact=%d", j, w, s.lookup(j)?.exact == true ? 1 : 0)) }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        // 3) 다시 앞으로: 처음 구간의 뒤쪽 (멈춰 둔 나머지를 이어서 디코딩하는가)
        let back = start + (Int(env["HIW_BENCH_FWD"] ?? "") ?? 40)
        let tf = Date(); target.set(back); s.request(back, dir: 1)
        while !tick(back, dir: 1) { try await Task.sleep(nanoseconds: 4_000_000) }
        print(String(format: "BENCH forward-return idx=%d wait=%.3fs", back, Date().timeIntervalSince(tf)))
        print(String(format: "BENCH swipe: skipped=%d lookups=%d cold max=%.3fs sum=%.2fs", skipped, lookups.n, waits.max() ?? 0, waits.reduce(0, +)))
        print(Perf.summary())
    }

    // MARK: 파일 전체 프록시 측정 (수동 실행)
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        return rc == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : 0
    }
    static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
    static func tierLine(_ s: SoftFrameSource) -> String {
        s.proxyTiers.enumerated().map { String(format: "t%d=%d(mem %.0fMB disk %.0fMB)", $0.offset, $0.element.count, Double($0.element.memory) / 1048576, Double($0.element.disk) / 1048576) }.joined(separator: " ")
    }

    /// 열고 손대지 않음: 가장 낮은 단계로 파일 전체를 덮는 데 걸리는 시간, CPU·메모리·파일
    func testCoverage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        setenv("HIW_PROXY", "1", 1)
        let maxT = Double(env["HIW_BENCH_MAX"] ?? "") ?? 900
        let t0 = Date(), c0 = Self.cpuSeconds()
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = env["HIW_BENCH_HW"] != "0"
        var lastC = c0, lastT = Date()
        while Date().timeIntervalSince(t0) < maxT {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let c = Self.cpuSeconds(), now = Date()
            let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
            let n = s.frameCount, have = s.proxyTiers.first?.count ?? 0
            print(String(format: "COVER %.0fs t0=%d/%d (%.1f%%) cpu=%.0f%% of all cores, footprint=%.0fMB %@", now.timeIntervalSince(t0), have, n, Double(have) * 100 / Double(max(n, 1)),
                         (c - lastC) / now.timeIntervalSince(lastT) / cores * 100, Self.footprintMB(), Self.tierLine(s)))
            lastC = c; lastT = now
            if s.indexed, have * 100 >= n * 95 { print(String(format: "COVERED480 %.0fs", now.timeIntervalSince(t0))); break }
        }
        print(String(format: "COVER avg cpu=%.0f%%", (Self.cpuSeconds() - c0) / Date().timeIntervalSince(t0) / Double(ProcessInfo.processInfo.activeProcessorCount) * 100))
    }

    /// 열고 N 초 기다린 뒤 (HIW_BENCH_WAIT), 처음 가는 구간을 거꾸로 넘는다. HIW_BENCH_GOP: 넘을 키프레임 (기본 3: 파일 앞쪽), mid 면 가운데
    func testOpenWaitCold() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        setenv("HIW_PROXY", "1", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = env["HIW_BENCH_HW"] != "0"
        Perf.enabled = true; _ = Perf.stats(reset: true)
        let wait = Double(env["HIW_BENCH_WAIT"] ?? "") ?? 0
        try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
        while s.keyframes.count < 4 { try await Task.sleep(nanoseconds: 50_000_000) }
        let kf = s.keyframes
        let g = env["HIW_BENCH_GOP"] == "mid" ? kf.count / 2 : (Int(env["HIW_BENCH_GOP"] ?? "") ?? 3)
        let start = s.frameIndex(round: kf[g]) + 5
        let stop = LockedCounter(), target = LockedCounter(); target.set(start)
        let ui = Thread { while stop.n == 0 { let t = Perf.now(); _ = s.lookup(target.n); Perf.record("bench.uiLookup", Perf.now() - t); Thread.sleep(forTimeInterval: 1.0 / 120) } }
        ui.qualityOfService = .userInteractive; ui.start()
        defer { stop.add() }
        var j = start, worst = 0.0, worstIdx = 0
        for step in 0..<12 {
            let d = step == 0 ? 0 : -1
            if step > 0 { j -= 1 }
            target.set(j)
            let t0 = Date(); s.request(j, dir: d)
            while s.lookup(j) == nil { try await Task.sleep(nanoseconds: 2_000_000) }
            let w = Date().timeIntervalSince(t0)
            if step > 0, w > worst { worst = w; worstIdx = j }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        print(String(format: "OPENWAIT wait=%.0fs gop=%d cross worst=%.3fs at %d exact=%d %@", wait, g, worst, worstIdx, s.lookup(worstIdx)?.exact == true ? 1 : 0, Self.tierLine(s)))
        print(Perf.summary())
    }

    /// 열자마자 빠르게 훑는다 (정방향, 8ms 마다 6장, HIW_BENCH_SPAN 장). 목표가 바로 나온 비율·화면 스레드 lookup
    func testOpenAndSwipe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        setenv("HIW_PROXY", "1", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = env["HIW_BENCH_HW"] != "0"
        Perf.enabled = true; _ = Perf.stats(reset: true)
        let span = Int(env["HIW_BENCH_SPAN"] ?? "") ?? 6000
        let stop = LockedCounter(), target = LockedCounter()
        let ui = Thread { while stop.n == 0 { let t = Perf.now(); _ = s.lookup(target.n); Perf.record("bench.uiLookup", Perf.now() - t); Thread.sleep(forTimeInterval: 1.0 / 120) } }
        ui.qualityOfService = .userInteractive; ui.start()
        defer { stop.add() }
        var i = 0, hit = 0, steps = 0, back = 0, backHit = 0
        while i < span {
            i += 6; target.set(i); s.request(i, dir: 1); steps += 1
            try await Task.sleep(nanoseconds: 8_000_000)
            if s.lookup(i) != nil { hit += 1 }
        }
        // 이어서 거꾸로 (같은 속도)
        while i > 0 {
            i -= 6; target.set(i); s.request(i, dir: -1); back += 1
            try await Task.sleep(nanoseconds: 8_000_000)
            if s.lookup(i) != nil { backHit += 1 }
        }
        print(String(format: "SWIPE fwd hit %d/%d back hit %d/%d %@", hit, steps, backHit, back, Self.tierLine(s)))
        print(Perf.summary())
    }

    /// 프록시에서 풀어 보여 주던 프레임이 refine 뒤 원본으로 바뀌는가
    func testRefineReplacesProxyFrame() async throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        setenv("HIW_PROXY", "1", 1)
        let s = try await SoftFrameSource.make(url: URL(fileURLWithPath: path))
        s.allowHardware = false
        while !s.indexed { try await Task.sleep(nanoseconds: 50_000_000) }
        s.bullet = true
        let kf = s.keyframes
        let start = s.frameIndex(round: kf[2]) + 5
        // 구간 2 를 거꾸로 지나 구간 1 까지: 지나온 프레임이 프록시에 들어간다
        for i in stride(from: start, through: start - 20, by: -1) {
            s.request(i, dir: -1)
            while s.frame(i) == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        // 멀리 갔다가(원본 구간 캐시를 비우게) 돌아와서 프록시 프레임을 찾는다
        let far = s.frameIndex(round: kf[0]) + 3
        s.request(far, dir: -1)
        while s.frame(far) == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        var target = -1
        for i in stride(from: start, through: start - 20, by: -1) { if let r = s.lookup(i), !r.exact { target = i; break } }
        guard target >= 0 else { throw XCTSkip("원본 캐시에서 빠진 프록시 프레임이 없음 (캐시가 넉넉함)") }
        s.refine(target)
        let t0 = Date()
        while s.lookup(target)?.exact != true, Date().timeIntervalSince(t0) < 60 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(s.lookup(target)?.exact, true)
        print(String(format: "REFINE frame %d 원본까지 %.2fs", target, Date().timeIntervalSince(t0)))
    }

    /// 긴 변 480/960/1600 프록시 한 장 크기 (형식별)와 파일 전체로 환산한 용량
    func testTierSizes() throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let reader = try SoftwareVideoReader(url: URL(fileURLWithPath: path), maxWidth: SoftFrameSource.maxWidth)
        let dur = reader.source.duration ?? 0
        var frames: [CVPixelBuffer] = []
        for pos in [0.1, 0.3, 0.5, 0.7, 0.9] {      // 여러 곳에서 20장씩
            var n = 0
            reader.decode(from: reader.source.startTime + dur * pos) { _, f in
                if let pb = reader.scaler.convert(f) { frames.append(pb) }; n += 1; return n < 20
            }
        }
        let w0 = CVPixelBufferGetWidth(frames[0]), h0 = CVPixelBufferGetHeight(frames[0])
        var vt: VTPixelTransferSession?; VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &vt)
        let fps = 60.0, total = dur * fps
        print(String(format: "TIER src %dx%d dur=%.1fs frames≈%.0f", w0, h0, dur, total))
        for edge in [480, 960, 1600, max(w0, h0)] {
            let sc = Double(edge) / Double(max(w0, h0))
            let w = Int((Double(w0) * sc / 2).rounded()) * 2, h = Int((Double(h0) * sc / 2).rounded()) * 2
            let scaled: [CVPixelBuffer] = frames.map { src in
                var o: CVPixelBuffer?
                CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &o)
                VTPixelTransferSessionTransferImage(vt!, from: src, to: o!); return o!
            }
            for codec in IntraProxy.Codec.allCases {
                guard let p = IntraProxy(width: w, height: h, budget: 1 << 33, prefer: codec) else { print("TIER \(codec) 없음"); continue }
                let t0 = Date()
                for (i, pb) in scaled.enumerated() { p.add(i, pb); if i % 40 == 39 { p.flush() } }
                p.flush()
                let enc = Date().timeIntervalSince(t0) / Double(scaled.count)
                _ = p.image(0); let t1 = Date(); for i in 1..<p.count { _ = p.image(i) }
                let dec = Date().timeIntervalSince(t1) / Double(max(p.count - 1, 1))
                let per = Double(p.usedBytes) / Double(max(p.count, 1))
                print(String(format: "TIER %4d %@ %dx%d: %.1f KB/장, 압축 %.2fms 해제 %.2fms, 전체 %.2f GB (n=%d)", edge, codec.rawValue, w, h, per / 1024, enc * 1000, dec * 1000, per * total / 1e9, p.count))
            }
        }
    }

    /// 실제 디코딩한 프레임으로 형식별 압축·해제 시간과 크기
    func testCodecCost() throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let reader = try SoftwareVideoReader(url: URL(fileURLWithPath: path), maxWidth: SoftFrameSource.maxWidth)
        var frames: [CVPixelBuffer] = []
        reader.decode(from: reader.source.startTime) { _, f in
            if let pb = reader.scaler.convert(f) { frames.append(pb) }
            return frames.count < 60
        }
        let w = CVPixelBufferGetWidth(frames[0]), h = CVPixelBufferGetHeight(frames[0])
        for codec in IntraProxy.Codec.allCases {
            guard let p = IntraProxy(width: w, height: h, budget: 1 << 31, prefer: codec) else { print("COST \(codec) 만들 수 없음"); continue }
            let t0 = Date()
            for (i, pb) in frames.enumerated() { p.add(i, pb) }
            p.flush()
            let enc = Date().timeIntervalSince(t0) / Double(frames.count)
            _ = p.image(0)      // 세션 준비
            let t1 = Date()
            for i in 1..<frames.count { _ = p.image(i) }
            let dec = Date().timeIntervalSince(t1) / Double(frames.count - 1)
            print(String(format: "COST %@ %dx%d: 압축 %.2fms/장, 해제 %.2fms/장, %d KB/장", codec.rawValue, w, h, enc * 1000, dec * 1000, p.usedBytes / max(p.count, 1) / 1024))
        }
    }

    /// 실제 프레임: 원본과 프록시의 평균 밝기(Y)·색(Cb, Cr)과 색 정보 비교
    func testProxyMatchesOriginal() throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let reader = try SoftwareVideoReader(url: URL(fileURLWithPath: path), maxWidth: SoftFrameSource.maxWidth)
        var src: CVPixelBuffer?
        reader.decode(from: reader.source.startTime + 1) { _, f in src = reader.scaler.convert(f); return false }
        let a = try XCTUnwrap(src)
        func mean(_ pb: CVPixelBuffer) -> (Double, Double, Double) {
            CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            var sums = [0.0, 0.0, 0.0], n = [0.0, 0.0]
            for plane in 0..<2 {
                let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
                let b = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
                let st = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                for r in 0..<h { for c in 0..<w {
                    if plane == 0 { sums[0] += Double(b[r * st + c]) } else { sums[1] += Double(b[r * st + 2 * c]); sums[2] += Double(b[r * st + 2 * c + 1]) }
                } }
                n[plane] = Double(w * h)
            }
            return (sums[0] / n[0], sums[1] / n[1], sums[2] / n[1])
        }
        print("MATCH src fmt=\(CVPixelBufferGetPixelFormatType(a)) \(mean(a)) \(CVBufferCopyAttachments(a, .shouldPropagate) as? [String: Any] ?? [:])")
        for codec in IntraProxy.Codec.allCases {
            let p = try XCTUnwrap(IntraProxy(width: CVPixelBufferGetWidth(a), height: CVPixelBufferGetHeight(a), prefer: codec))
            p.add(0, a); p.flush()
            var b = try XCTUnwrap(p.image(0))
            if CVPixelBufferGetPixelFormatType(b) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                var t: VTPixelTransferSession?; VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
                var o: CVPixelBuffer?; CVPixelBufferCreate(nil, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &o)
                VTPixelTransferSessionTransferImage(t!, from: b, to: o!); b = o!
            }
            CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
            var bucket = [Double](repeating: 0, count: 8), cnt = [Double](repeating: 0, count: 8)
            let ya = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self), yb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
            let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
            for r in 0..<CVPixelBufferGetHeight(a) { for c in 0..<CVPixelBufferGetWidth(a) {
                let v = Int(ya[r * sa + c]); let k = min(v / 32, 7)
                bucket[k] += Double(yb[r * sb + c]) - Double(v); cnt[k] += 1
            } }
            // 색차: 값 구간별 평균 차이, 평균 절대 오차
            var cb = [Double](repeating: 0, count: 8), cc = [Double](repeating: 0, count: 8)
            var cr = [Double](repeating: 0, count: 8), crc = [Double](repeating: 0, count: 8), mae = 0.0, mn = 0.0
            let ua = CVPixelBufferGetBaseAddressOfPlane(a, 1)!.assumingMemoryBound(to: UInt8.self), ub = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
            let ua1 = CVPixelBufferGetBytesPerRowOfPlane(a, 1), ub1 = CVPixelBufferGetBytesPerRowOfPlane(b, 1)
            for r in 0..<CVPixelBufferGetHeightOfPlane(a, 1) { for c in 0..<CVPixelBufferGetWidthOfPlane(a, 1) {
                let u0 = Int(ua[r * ua1 + 2 * c]), v0 = Int(ua[r * ua1 + 2 * c + 1])
                let du = Double(ub[r * ub1 + 2 * c]) - Double(u0), dv = Double(ub[r * ub1 + 2 * c + 1]) - Double(v0)
                cb[min(u0 / 32, 7)] += du; cc[min(u0 / 32, 7)] += 1
                cr[min(v0 / 32, 7)] += dv; crc[min(v0 / 32, 7)] += 1
                mae += abs(du) + abs(dv); mn += 2
            } }
            print("CBIAS \(codec) Cb " + (0..<8).map { cc[$0] > 100 ? String(format: "%d:%+.2f", $0 * 32, cb[$0] / cc[$0]) : "" }.joined(separator: " ")
                  + " | Cr " + (0..<8).map { crc[$0] > 100 ? String(format: "%d:%+.2f", $0 * 32, cr[$0] / crc[$0]) : "" }.joined(separator: " ")
                  + String(format: " | chroma MAE %.2f", mae / mn))
            CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly)
            print("BIAS \(codec) " + (0..<8).map { cnt[$0] > 100 ? String(format: "%d:%+.2f", $0 * 32, bucket[$0] / cnt[$0]) : "" }.joined(separator: " "))
            print("MATCH \(codec) fmt=\(CVPixelBufferGetPixelFormatType(b)) \(mean(b)) \(CVBufferCopyAttachments(b, .shouldPropagate) as? [String: Any] ?? [:])")
        }
    }

    /// 디코딩만 / 디코딩+축소 변환 속도 (프레임/초)
    func testDecodeSpeed() throws {
        guard let path = ProcessInfo.processInfo.environment["HIW_BENCH_FILE"] else { throw XCTSkip("HIW_BENCH_FILE 없음") }
        let reader = try SoftwareVideoReader(url: URL(fileURLWithPath: path), maxWidth: SoftFrameSource.maxWidth,
                                             hardware: ProcessInfo.processInfo.environment["HIW_BENCH_HWACCEL"] == "1")      // 시간표 보정 파일만 하드웨어
        let start = reader.source.startTime + 60
        var n = 0
        var t0 = Date()
        reader.decode(from: start) { _, _ in n += 1; return n < 120 }
        let dec = Double(n) / Date().timeIntervalSince(t0)
        n = 0; t0 = Date()
        var w = 0, h = 0
        reader.decode(from: start) { _, f in
            if let pb = reader.image(f) { w = CVPixelBufferGetWidth(pb); h = CVPixelBufferGetHeight(pb) }
            n += 1; return n < 120
        }
        let both = Double(n) / Date().timeIntervalSince(t0)
        print(String(format: "SPEED decode %.1f fps, decode+convert(%dx%d) %.1f fps", dec, w, h, both))
    }
}

final class LockedCounter: @unchecked Sendable {
    private let l = NSLock(); private var v = 0
    func add() { l.lock(); v += 1; l.unlock() }
    func set(_ x: Int) { l.lock(); v = x; l.unlock() }
    var n: Int { l.lock(); defer { l.unlock() }; return v }
}
