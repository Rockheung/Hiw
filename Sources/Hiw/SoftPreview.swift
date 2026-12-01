import AppKit
import AVFoundation
import SwiftUI

/// 그리드 호버 미리보기 (FFmpeg 라이브러리): AVFoundation 이 못 여는/디코딩 못 하는 영상(webm, mkv, AV1 …)을
/// 480폭 NV12 로 실시간 디코딩해 그린다. 소리 없음, 끝나면 처음부터 반복.
final class SoftPreviewHost: NSView {
    let display = FrameDisplay()
    private let lock = NSLock()
    private var stopped = false
    private(set) var frames = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(display.layer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display.layer.frame = bounds
        CATransaction.commit()
    }

    func start(_ url: URL) {
        let t = Thread { [weak self] in
            // 하드웨어(비동기 VideoToolbox) 우선, 안 되거나 실패하면 소프트웨어
            if let hw = try? HWVideoReader(url: url, maxWidth: 480), self?.playHardware(hw) == true { return }
            self?.playSoftware(url)
        }
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// 하드웨어: 디코딩 결과는 순서가 섞여 오므로 시각순으로 모아 두었다가 제때 보여 준다.
    private func playHardware(_ r: HWVideoReader) -> Bool {
        final class Queue: @unchecked Sendable {
            let lock = NSCondition()
            var frames: [(Double, CVPixelBuffer)] = []
            var ended = false
        }
        while !isStopped {
            let q = Queue()
            var shown = 0
            let player = Thread { [weak self] in
                var base: (Double, Date)?
                while true {
                    q.lock.lock()
                    while q.frames.count < 6 && !q.ended { q.lock.wait() }       // 순서를 맞출 여유를 둔다
                    if q.frames.isEmpty { q.lock.unlock(); break }
                    let i = q.frames.indices.min { q.frames[$0].0 < q.frames[$1].0 }!
                    let (t, pb) = q.frames.remove(at: i)
                    q.lock.broadcast(); q.lock.unlock()
                    guard let self, !self.isStopped else { break }
                    if base == nil { base = (t, Date()) }
                    let wait = (t - base!.0) - Date().timeIntervalSince(base!.1)
                    if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 1)) }
                    shown += 1
                    DispatchQueue.main.async { [weak self] in self?.display.show(pb); self?.frames += 1 }
                }
            }
            player.start()
            let ok = r.run(from: r.input.startTime, keepGoing: { [weak self] _, _ in
                q.lock.lock()
                while q.frames.count > 24, self?.isStopped == false { q.lock.wait(until: Date().addingTimeInterval(0.05)) }   // 앞서가지 않게
                q.lock.unlock()
                return self?.isStopped == false
            }) { t, pb in
                q.lock.lock(); q.frames.append((t, pb)); q.lock.broadcast(); q.lock.unlock()
            }
            q.lock.lock(); q.ended = true; q.lock.broadcast(); q.lock.unlock()
            while player.isExecuting || !player.isFinished { Thread.sleep(forTimeInterval: 0.02) }
            if !ok || (shown == 0 && !isStopped) { return false }        // 하드웨어 실패 → 소프트웨어로
        }
        return true
    }

    private func playSoftware(_ url: URL) {
        guard let reader = try? FFVideoReader(url: url, maxWidth: 480) else { return }
        while !isStopped {
            var base: Double?; var began = Date(); var got = 0; var late = 0
            reader.decoder.seek(to: reader.input.startTime)
            while let (pts, f) = reader.decoder.next() {
                if isStopped { return }
                if base == nil { base = pts; began = Date() }
                let wait = (pts - base!) - Date().timeIntervalSince(began)
                if wait < -0.1, late < 5 { late += 1; continue }       // 늦으면 축소를 건너뛰고 따라잡는다
                late = 0
                if let pb = reader.scaler.convert(f) {
                    if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 1)) }
                    got += 1
                    DispatchQueue.main.async { [weak self] in self?.display.show(pb); self?.frames += 1 }
                }
            }
            if got == 0 { return }              // 디코딩 실패 → 반복하지 않는다
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }
}

struct SoftHoverPlayer: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> SoftPreviewHost { let h = SoftPreviewHost(frame: .zero); h.start(url); return h }
    func updateNSView(_ v: SoftPreviewHost, context: Context) {}
    static func dismantleNSView(_ v: SoftPreviewHost, coordinator: ()) { v.stop() }
}
