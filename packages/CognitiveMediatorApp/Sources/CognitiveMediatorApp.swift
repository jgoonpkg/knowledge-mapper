import SwiftUI

@main
struct CognitiveMediatorApp: App {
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
