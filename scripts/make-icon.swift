// 앱 아이콘 생성: swift scripts/make-icon.swift packaging/AppIcon.iconset
// macOS 아이콘 격자(1024 안의 824 둥근 사각형)에 맞춰, 필름 프레임 위의 재생 삼각형과 키프레임 눈금을 그린다.
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    let k = s / 1024
    let body = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let path = CGPath(roundedRect: body, cornerWidth: 185 * k, cornerHeight: 185 * k, transform: nil)
    // 그림자
    c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    c.addPath(path); c.setFillColor(NSColor.black.cgColor); c.fillPath(); c.restoreGState()
    // 바탕: 짙은 남색 → 보라 그라디언트
    c.saveGState(); c.addPath(path); c.clip()
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(red: 0.10, green: 0.12, blue: 0.26, alpha: 1).cgColor,
        NSColor(red: 0.30, green: 0.16, blue: 0.48, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    // 필름 구멍 (위·아래 줄)
    c.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
    for row in [body.maxY - 110 * k, body.minY + 62 * k] {
        for i in 0..<6 {                                       // 모서리 곡선에 걸리지 않게 6개를 가운데로
            let x = body.minX + (135 + CGFloat(i) * 100) * k
            c.addPath(CGPath(roundedRect: CGRect(x: x, y: row, width: 54 * k, height: 48 * k), cornerWidth: 10 * k, cornerHeight: 10 * k, transform: nil))
        }
    }
    c.fillPath()
    // 탐색 바 + 키프레임 눈금 + 손잡이
    let barY = body.minY + 205 * k
    c.setFillColor(NSColor.white.withAlphaComponent(0.25).cgColor)
    c.addPath(CGPath(roundedRect: CGRect(x: body.minX + 120 * k, y: barY, width: 584 * k, height: 22 * k), cornerWidth: 11 * k, cornerHeight: 11 * k, transform: nil)); c.fillPath()
    c.setFillColor(NSColor(red: 0.35, green: 0.62, blue: 1, alpha: 1).cgColor)
    c.addPath(CGPath(roundedRect: CGRect(x: body.minX + 120 * k, y: barY, width: 330 * k, height: 22 * k), cornerWidth: 11 * k, cornerHeight: 11 * k, transform: nil)); c.fillPath()
    c.setFillColor(NSColor.white.withAlphaComponent(0.55).cgColor)
    for x in [220, 330, 520, 610] { c.fill(CGRect(x: body.minX + CGFloat(x) * k, y: barY - 14 * k, width: 6 * k, height: 50 * k)) }
    c.setFillColor(NSColor.white.cgColor)
    c.fillEllipse(in: CGRect(x: body.minX + 420 * k, y: barY - 19 * k, width: 60 * k, height: 60 * k))
    c.setFillColor(NSColor(red: 0.35, green: 0.62, blue: 1, alpha: 1).cgColor)
    c.fillEllipse(in: CGRect(x: body.minX + 432 * k, y: barY - 7 * k, width: 36 * k, height: 36 * k))
    // 재생 삼각형
    let cx = body.midX + 22 * k, cy = body.midY + 70 * k, r = 190 * k
    let tri = CGMutablePath()
    tri.move(to: CGPoint(x: cx + r, y: cy))
    tri.addLine(to: CGPoint(x: cx - r * 0.55, y: cy + r * 0.92))
    tri.addLine(to: CGPoint(x: cx - r * 0.55, y: cy - r * 0.92))
    tri.closeSubpath()
    c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -6 * k), blur: 18 * k, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    c.addPath(tri); c.setFillColor(NSColor.white.cgColor); c.fillPath(); c.restoreGState()
    c.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
