import CognitiveMediatorCore
import CognitiveMediatorLogic
import SwiftUI
import UniformTypeIdentifiers

/// The graph fills the window. One bar searches it, and answers open beside it.
struct MainSplitView: View {
    @ObservedObject var state: AppState
    @State private var isDropTarget = false

    private var scopeTitle: String? {
        state.loadedDocuments.first { $0.id == state.selectedDocId }?.title
    }

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(state: state)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 340)
        } detail: {
            Group {
                if state.showsMemory {
                    MemoryView(state: state)
                        .navigationTitle("Claude's Memory")
                } else {
                    GraphCanvasView(state: state)
                        .navigationTitle(scopeTitle ?? "Cognitive Mediator")
                        // The graph runs up behind the toolbar's own glass.
                        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                }
            }
            .toolbar { toolbar }
        }
        .inspector(isPresented: $state.showInspector) {
            DetailsPane(state: state)
                .inspectorColumnWidth(min: 280, ideal: 350, max: 560)
        }
        .overlay { if isDropTarget { dropHint } }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: add)
        .fileImporter(isPresented: $state.isChoosingFiles, allowedContentTypes: [.pdf, .text], allowsMultipleSelection: true) { result in
            for url in (try? result.get()) ?? [] { state.ingestFile(url: url) }
        }
        .sheet(isPresented: $state.isAddingText) { AddTextSheet(state: state) }
        .modifier(ClearDialogs(state: state))
        .task {
            while !Task.isCancelled {
                await state.refreshServerStatus()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        .preferredColorScheme(preferredScheme(for: state.appearanceMode))
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Add Files…") { state.isChoosingFiles = true }
                Button("Add Text…") { state.isAddingText = true }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .menuIndicator(.hidden)
            .help("Add documents")
        }
        ToolbarItem(placement: .primaryAction) {
            Button(action: { state.showInspector.toggle() }) {
                Label("Details", systemImage: "sidebar.trailing")
            }
            .help(state.showInspector ? "Hide details" : "Show details")
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 20)
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
            .overlay {
                Label("Drop to Add", systemImage: "plus")
                    .font(.title3.weight(.medium))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: Capsule())
            }
            .padding(8)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    private func add(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { state.ingestFile(url: url) }
            }
        }
        return !providers.isEmpty
    }
}

func preferredScheme(for mode: String) -> ColorScheme? {
    switch mode {
    case "light": return .light
    case "dark": return .dark
    default: return nil
    }
}

private struct ClearDialogs: ViewModifier {
    @ObservedObject var state: AppState

    private func isPending(_ clear: PendingClear) -> Binding<Bool> {
        Binding(get: { state.pendingClear == clear }, set: { if !$0 { state.pendingClear = nil } })
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Clear recent searches?", isPresented: isPending(.history)) {
                Button("Clear Searches", role: .destructive) { state.deleteAllChats() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every saved search and answer is deleted. This cannot be undone.")
            }
            .confirmationDialog("Clear the library?", isPresented: isPending(.graph)) {
                Button("Clear App Documents", role: .destructive) { state.clearGraph() }
                Button("Clear Everything, Including MCP Documents", role: .destructive) {
                    state.clearGraph(includeMCPDocs: true)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Documents added through MCP stay in graph.json unless you clear everything.")
            }
    }
}
