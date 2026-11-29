import AppKit
import AVFoundation
import SwiftUI

/// 그리드 호버 미리보기용 ffmpeg 재생: AVFoundation 이 못 여는/디코딩 못 하는 영상(webm, mkv, AV1 …)을
/// 480폭 NV12 로 실시간(-re) 디코딩해 그린다. 소리 없음, 끝나면 처음부터 반복.
final class SoftPreviewHost: NSView {
    let display = FrameDisplay()
    private let lock = NSLock()
    private var proc: Process?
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
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let ffmpeg = Converter.ffmpeg, let ffprobe = Converter.ffprobe,
                  let (rc, data, _) = try? Converter.run(ffprobe, ["-v", "error", "-select_streams", "v:0",
                      "-show_entries", "stream=width,height:stream_side_data=rotation", "-of", "json", url.path]),
                  rc == 0, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let st = (j["streams"] as? [[String: Any]])?.first,
                  var w = st["width"] as? Int, var h = st["height"] as? Int else { return }
            let rot = ((st["side_data_list"] as? [[String: Any]])?.compactMap { $0["rotation"] as? Double }.first) ?? 0
            if Int(abs(rot)) % 180 == 90 { swap(&w, &h) }       // ffmpeg 가 회전을 자동 적용
            let ow = min(480, w) & ~1
            let oh = Int((Double(h) * Double(ow) / Double(w)).rounded()) & ~1
            guard ow > 0, oh > 0 else { return }
            let frameBytes = ow * oh * 3 / 2
            while true {
                guard let self, !self.isStopped else { return }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-nostdin", "-v", "error", "-re", "-i", url.path, "-map", "0:v:0", "-an",
                               "-vf", "scale=\(ow):\(oh):flags=fast_bilinear", "-pix_fmt", "nv12", "-f", "rawvideo", "pipe:1"]
                let out = Pipe()
                p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
                self.lock.lock(); if self.stopped { self.lock.unlock(); return }; self.proc = p; self.lock.unlock()
                guard (try? p.run()) != nil else { return }
                var buf = Data(); var got = 0
                let fh = out.fileHandleForReading
                while !self.isStopped, let chunk = try? fh.read(upToCount: frameBytes), !chunk.isEmpty {
                    buf.append(chunk)
                    while buf.count >= frameBytes {
                        let f = Data(buf.prefix(frameBytes)); buf = Data(buf.dropFirst(frameBytes))
                        if let pb = SoftFrameSource.makeNV12(f, w: ow, h: oh) {
                            got += 1
                            DispatchQueue.main.async { [weak self] in self?.display.show(pb); self?.frames += 1 }
                        }
                    }
                }
                if p.isRunning { p.terminate() }
                if got == 0 { return }              // 디코딩 실패 → 반복하지 않는다
            }
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func stop() {
        lock.lock(); stopped = true; let p = proc; lock.unlock()
        if p?.isRunning == true { p?.terminate() }
    }
}

struct SoftHoverPlayer: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> SoftPreviewHost { let h = SoftPreviewHost(frame: .zero); h.start(url); return h }
    func updateNSView(_ v: SoftPreviewHost, context: Context) {}
    static func dismantleNSView(_ v: SoftPreviewHost, coordinator: ()) { v.stop() }
}
