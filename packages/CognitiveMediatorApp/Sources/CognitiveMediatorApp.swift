import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

@main
struct CognitiveMediatorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            MainSplitView(state: appState)
                .frame(minWidth: 960, minHeight: 640)
                .background(.ultraThinMaterial)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}
