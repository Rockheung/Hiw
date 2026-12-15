import SwiftUI

/// Finder 의 '다음으로 열기'·더블클릭으로 들어온 파일. 앱이 막 켜지는 중이면 화면이 준비될 때까지 보관한다.
@MainActor final class OpenRequests: ObservableObject {
    static let shared = OpenRequests()
    @Published var pending: [URL] = []
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ app: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { OpenRequests.shared.pending = urls }
        NSApp.activate(ignoringOtherApps: true)
        // SwiftUI 가 파일 열기 때 창을 하나 더 만들면 닫는다 (창은 하나만 쓴다)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // 원래 있던(먼저 만든) 창이 요청을 처리하므로 그것을 남기고, 나중에 생긴 창을 닫는다
            let wins = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.height > 200 }
                .sorted { $0.windowNumber < $1.windowNumber }
            for w in wins.dropFirst() { w.close() }
            wins.first?.makeKeyAndOrderFront(nil)
        }
    }
}

@main struct HiwApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() { NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true) }
    var body: some Scene { WindowGroup("Hiw") {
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
    func body(content: Content) -> some View {
        on.f = enabled; box.f = handler
        return content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { e in
                    guard on.f, let w = e.window else { return e }
                    box.f(e.magnification, e.phase, e.locationInWindow, w)
                    return nil
                }
            }
            .onDisappear { if let m = monitor { NSEvent.removeMonitor(m); monitor = nil } }
    }
}
extension View {
    func onMagnify(enabled: Bool = true, _ h: @escaping (CGFloat, NSEvent.Phase, NSPoint, NSWindow) -> Void) -> some View { modifier(MagnifyModifier(enabled: enabled, handler: h)) }
}
