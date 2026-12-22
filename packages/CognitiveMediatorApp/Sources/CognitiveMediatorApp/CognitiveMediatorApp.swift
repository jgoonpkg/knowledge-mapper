import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        appState?.flushGraphExport()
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
                .onAppear { appDelegate.appState = appState }
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Query") { appState.startNewQuery() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save As…") { appState.saveWorkspaceAs() }
                    .keyboardShortcut("s", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button("AI Settings…") { appState.showSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
