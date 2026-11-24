import SwiftUI

@main struct HiwApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.activate(ignoringOtherApps: true) }
    var body: some Scene { WindowGroup("Hiw") { ContentView() } }
}
