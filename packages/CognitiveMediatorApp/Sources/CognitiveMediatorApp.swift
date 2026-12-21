import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        appState?.flushGraphExport()
        appState?.stopManagedServerSync()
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
                .onAppear { appDelegate.appState = appState }
        }
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}
