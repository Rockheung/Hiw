import SwiftUI

@main struct HiwApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true) }
    var body: some Scene { WindowGroup("Hiw") { ContentView() }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1020, height: 574) }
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
