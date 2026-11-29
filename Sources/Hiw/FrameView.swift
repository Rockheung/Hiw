import SwiftUI
import AVFoundation

/// AVPlayerItemVideoOutput 이 준 프레임을 AVSampleBufferDisplayLayer 로 직접 그린다.
/// AVPlayerView 와 달리 '어떤 프레임을 그릴지'를 우리가 정한다.
final class FrameDisplay {
    let layer = AVSampleBufferDisplayLayer()
    init() { layer.videoGravity = .resize }

    func show(_ pb: CVPixelBuffer) {
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        layer.sampleBufferRenderer.flush()          // 이전 프레임 이미지는 유지, 큐만 비움
        layer.sampleBufferRenderer.enqueue(sb)
    }
}

final class FrameHostView: NSView {
    let display: FrameDisplay
    var natural = CGSize(width: 16, height: 9) { didSet { needsLayout = true } }
    var xf = CGAffineTransform.identity { didSet { needsLayout = true } }
    var fill = false { didSet { needsLayout = true } }

    init(display: FrameDisplay) {
        self.display = display
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(display.layer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        // preferredTransform 은 y-down 좌표. CALayer(y-up)용으로 뒤집어 적용한다.
        let rot = CGAffineTransform(a: xf.a, b: -xf.b, c: -xf.c, d: xf.d, tx: 0, ty: 0)
        let r = natural.applying(rot)
        let rw = abs(r.width), rh = abs(r.height)
        guard rw > 0, rh > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scale = (fill ? max : min)(bounds.width / rw, bounds.height / rh)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display.layer.bounds = CGRect(origin: .zero, size: natural)
        display.layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        display.layer.setAffineTransform(rot.scaledBy(x: scale, y: scale))
        CATransaction.commit()
    }
}

struct FrameLayerView: NSViewRepresentable {
    let display: FrameDisplay
    let natural: CGSize
    let xf: CGAffineTransform
    let fill: Bool
    let visible: Bool
    func makeNSView(context: Context) -> FrameHostView { FrameHostView(display: display) }
    func updateNSView(_ v: FrameHostView, context: Context) {
        v.natural = natural; v.xf = xf; v.fill = fill; v.alphaValue = visible ? 1 : 0
    }
}
