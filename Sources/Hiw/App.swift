import SwiftUI

@main struct HiwApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true) }
    var body: some Scene { WindowGroup("Hiw") { ContentView() }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1400, height: 800) }
}
