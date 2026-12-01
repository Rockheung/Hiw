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
            guard let reader = try? FFVideoReader(url: url, maxWidth: 480, preferHardware: true) else { return }      // 실시간 미리보기: CPU 를 덜 쓰는 하드웨어
            while self?.isStopped == false {
                var base: Double?; var began = Date(); var got = 0; var late = 0
                reader.decoder.seek(to: reader.input.startTime)
                while let (pts, f) = reader.decoder.next() {
                    guard let self, !self.isStopped else { return }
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
        t.qualityOfService = .userInitiated
        t.start()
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
