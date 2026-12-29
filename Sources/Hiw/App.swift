import SwiftUI

/// Finder 의 '다음으로 열기'·더블클릭으로 들어온 파일. 앱이 막 켜지는 중이면 화면이 준비될 때까지 보관한다.
@MainActor final class OpenRequests: ObservableObject {
    static let shared = OpenRequests()
    @Published var pending: [URL] = []
}

/// 창 하나(Window scene)를 다시 띄운다
@MainActor enum WindowOpener { static var open: (() -> Void)? }

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ app: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { OpenRequests.shared.pending = urls }
        PTrace.log("app open urls=\(urls.count) windows=\(NSApp.windows.count)")
        NSApp.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated {
            let visible = NSApp.windows.contains { $0.isVisible && $0.contentView != nil && $0.frame.height > 200 }
            if !visible { PTrace.log("app open: 창 없음 → 다시 띄움 opener=\(WindowOpener.open != nil)"); WindowOpener.open?() }
        }
        // 창은 하나(Window scene)라 SwiftUI 가 파일 열기 때 새 창을 만들지 않는다. 예전에는 WindowGroup 이 새 창을 만들고
        // 그 창이 요청을 처리했는데, 창을 하나로 줄이려 나중 창을 닫다가 막 연 파일까지 닫혔다 (탐색 모드에서 열기가 씹힘)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let wins = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.height > 200 }
            PTrace.log("app open +0.3 visible=\(wins.count)")
            wins.first?.makeKeyAndOrderFront(nil)
        }
    }
}

@main struct HiwApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() {
        NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true)
        DevIcon.applyIfNeeded()
        PTrace.log("app init")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { PTrace.log("app windows=\(NSApp.windows.map { "\(type(of: $0)) \($0.frame) vis=\($0.isVisible)" })") }
    }
    var body: some Scene { Window("Hiw", id: "main") {
            ContentView()
        }
            .windowStyle(.hiddenTitleBar)
            .commands { HiwCommands() }
            .defaultSize(width: 1020, height: 574)
        Settings { SettingsView() }
    }
}

/// 시작할 때마다 창 크기를 고정 (574p, 16:9 = 1020×574). 이전에 저장된 크기는 무시한다.
struct StartSize: NSViewRepresentable {
    static let size = NSSize(width: 1020, height: 574)
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {      // SwiftUI 의 기본 크기 적용 뒤에
            guard let w = v.window else { return }
            w.setFrame(NSRect(origin: w.frame.origin, size: Self.size), display: true)      // 제목줄이 없으므로 창 = 내용
            w.center()
        }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// 터치패드 핀치(확대/축소)로 창 크기를 조절한다 (IINA 방식). 창 중심을 유지하고, 화면 안·최소 크기 안으로 제한한다.
enum WindowZoom {
    /// 창에 적용하고, 실제로 적용된 배율을 돌려준다 (제한에 걸리면 요청보다 작다/크다).
    @discardableResult
    static func apply(_ w: NSWindow, magnification m: CGFloat, screen: NSRect? = nil, minimum: NSSize = NSSize(width: 800, height: 400)) -> CGFloat {
        let f = w.frame
        let area = screen ?? w.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? f
        var k = 1 + m
        k = min(k, area.width / f.width, area.height / f.height)       // 화면보다 커지지 않게
        k = max(k, minimum.width / f.width, minimum.height / f.height)  // 최소 크기 아래로 줄지 않게
        guard abs(k - 1) > 0.0005 else { return 1 }
        var n = NSRect(x: 0, y: 0, width: (f.width * k).rounded(), height: (f.height * k).rounded())
        n.origin = NSPoint(x: f.midX - n.width / 2, y: f.midY - n.height / 2)
        n.origin.x = min(max(n.origin.x, area.minX), area.maxX - n.width)
        n.origin.y = min(max(n.origin.y, area.minY), area.maxY - n.height)
        w.setFrame(n, display: true)
        return k
    }
}

/// 영상 영역 위에서의 핀치를 전달하고 소비한다. handler(배율 변화량, 제스처 단계, 창 좌표의 위치, 창)
struct MagnifyModifier: ViewModifier {
    let enabled: Bool
    let handler: (CGFloat, NSEvent.Phase, NSPoint, NSWindow) -> Void
    @State private var monitor: Any?
    @State private var on = HandlerBox<Bool>(true)
    @State private var box = HandlerBox<(CGFloat, NSEvent.Phase, NSPoint, NSWindow) -> Void>({ _, _, _, _ in })
    @State private var pan = PinchPan()
    @State private var touchMonitor: Any?
    func body(content: Content) -> some View {
        on.f = enabled; box.f = handler
        return content
            .onAppear {
                for w in NSApp.windows { w.contentView?.allowedTouchTypes.insert(.indirect) }      // 첫 핀치부터 손가락 위치를 받도록
                // 손가락 위치는 핀치 이벤트가 아니라 함께 오는 제스처(터치) 이벤트에 실린다
                touchMonitor = NSEvent.addLocalMonitorForEvents(matching: .gesture) { e in
                    MainActor.assumeIsolated { if on.f { pan.touches(e) } }
                    return e
                }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { e in
                    guard on.f, let w = e.window else { return e }
                    box.f(e.magnification, e.phase, e.locationInWindow, w)
                    MainActor.assumeIsolated { TrackpadContact.observeMagnify(e); pan.pinch(e) }
                    return nil
                }
            }
            .onDisappear {
                if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
                if let m = touchMonitor { NSEvent.removeMonitor(m); touchMonitor = nil }
            }
    }
}
/// 핀치를 이어 가며 손가락을 옮기는 동작 → 확대된 화면을 옮긴다 (지도·사진 앱처럼).
/// macOS 는 손을 뗄 때까지 제스처 전체를 핀치로 보고 스크롤 이벤트를 보내지 않으며, 핀치 이벤트에는 손가락 위치도 없다
/// → 함께 오는 제스처(터치) 이벤트에서 두 손가락 중심의 이동을 읽어 보낸다 (.hiwPinchPan, 트랙패드 크기 대비 비율).
@MainActor final class PinchPan {
    static let start: CGFloat = 8          // 중심이 이만큼(트랙패드 pt) 움직이면 이동으로 본다 (핀치 중 흔들림과 구분)
    private var last: CGPoint?
    private var moved: CGFloat = 0
    private var panning = false

    private var pinching = false

    /// 핀치 시작·끝 (핀치 중일 때만 손가락 움직임을 탐색으로 본다)
    func pinch(_ e: NSEvent) {
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) { pinching = true; last = nil; moved = 0; panning = false }
        if e.phase.contains(.changed) { pinching = true }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { pinching = false; last = nil; moved = 0; panning = false }
    }

    /// 제스처(터치) 이벤트: 두 손가락 중심의 이동
    func touches(_ e: NSEvent) {
        guard pinching else { return }
        let ts = e.touches(matching: .touching, in: nil)
        guard ts.count >= 2 else { last = nil; return }
        let n = CGFloat(ts.count)
        let c = CGPoint(x: ts.reduce(0) { $0 + $1.normalizedPosition.x } / n, y: ts.reduce(0) { $0 + $1.normalizedPosition.y } / n)
        defer { last = c }
        guard let l = last else { return }
        let d = CGVector(dx: c.x - l.x, dy: c.y - l.y)        // 트랙패드 크기 대비 (오른쪽·위가 +)
        if !panning {
            let size = ts.first!.deviceSize
            moved += hypot(d.dx * size.width, d.dy * size.height)
            if moved < Self.start { return }
            panning = true
        }
        NotificationCenter.default.post(name: .hiwPinchPan, object: nil, userInfo: ["dx": d.dx, "dy": d.dy])
    }
}
extension Notification.Name { static let hiwPinchPan = Notification.Name("hiw.pinchPan") }

extension View {
    func onMagnify(enabled: Bool = true, _ h: @escaping (CGFloat, NSEvent.Phase, NSPoint, NSWindow) -> Void) -> some View { modifier(MagnifyModifier(enabled: enabled, handler: h)) }
}

/// /Applications 밖에서 띄운 개발 빌드(또는 HIW_PERF 측정 모드)는 Dock 아이콘을 주황으로 물들이고 DEV/PERF 배지를 단다.
/// 설치본과 헷갈리지 않게.
enum DevIcon {
    static func applyIfNeeded() {
        let perf = ProcessInfo.processInfo.environment["HIW_PERF"] != nil
        let installed = Bundle.main.bundlePath.hasPrefix("/Applications/")
        guard perf || !installed else { return }
        let app = NSApplication.shared
        if let base = app.applicationIconImage {
            let size = NSSize(width: 512, height: 512)
            let tinted = NSImage(size: size, flipped: false) { r in
                base.draw(in: r)
                NSColor.systemOrange.withAlphaComponent(0.55).set()
                r.fill(using: .sourceAtop)       // 아이콘 모양 안쪽만 물들인다
                return true
            }
            app.applicationIconImage = tinted
        }
        app.dockTile.badgeLabel = perf ? "PERF" : "DEV"
    }
}
