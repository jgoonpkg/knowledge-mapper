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
        // One window: there is one library, and a second window could only mirror the first.
        Window("Cognitive Mediator", id: "main") {
            MainSplitView(state: appState)
                .frame(minWidth: 960, minHeight: 560)
                .onAppear { appDelegate.appState = appState }
        }
        .defaultSize(width: 1240, height: 800)
        .commands { AppCommands(state: appState) }

        Settings {
            SettingsView(state: appState)
        }
    }
}

/// Everything the app can do, in the menu bar, so the window can stay quiet.
struct AppCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Search") { state.startNewQuery() }
                .keyboardShortcut("n")
            Divider()
            Button("Add Files…") { state.isChoosingFiles = true }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Add Text…") { state.isAddingText = true }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Divider()
            Button("Open Library…") { state.openWorkspace() }
                .keyboardShortcut("o")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save Library As…") { state.saveWorkspaceAs() }
                .keyboardShortcut("s")
            Divider()
            Button("Read Documents Again") { state.reindexAll() }
                .disabled(state.isIngesting || state.loadedDocuments.isEmpty)
            Button("Clear Library…") { state.pendingClear = .graph }
            Button("Clear Recent Searches…") { state.pendingClear = .history }
                .disabled(state.chatSessions.isEmpty)
        }
        CommandGroup(after: .pasteboard) {
            Button("Copy Answer as Markdown") { state.copyTraceAsMarkdown() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(state.chatMessages.isEmpty)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Search") { state.searchFocusRequests += 1 }
                .keyboardShortcut("f")
                .disabled(state.loadedDocuments.isEmpty || state.showsMemory)
        }
        SidebarCommands()
        InspectorCommands()
        CommandGroup(before: .sidebar) {
            Button("Zoom to Fit") { state.canvasCommands.send(.zoomToFit) }
                .keyboardShortcut("0")
            Button("Tidy Up") { state.canvasCommands.send(.tidyUp) }
            Toggle("Hide Unconnected Items", isOn: $state.hideUnconnectedNodes)
            Divider()
        }
    }
}
