import SwiftUI
import UniformTypeIdentifiers
import CognitiveMediatorCore
import CognitiveMediatorLogic

/// The graph fills the window. Questions are asked over it, and answers open beside it.
struct MainSplitView: View {
    @ObservedObject var state: AppState
    @State private var isDropTarget = false
    @FocusState private var isFinding: Bool

    private var scopeTitle: String? {
        state.loadedDocuments.first { $0.id == state.selectedDocId }?.title
    }

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(state: state)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 340)
        } detail: {
            GraphCanvasView(state: state)
                .navigationTitle(scopeTitle ?? "Cognitive Mediator")
                .toolbar { toolbar }
                // The graph runs up behind the toolbar's own glass.
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .onChange(of: state.findRequests) { isFinding = true }
        }
        .inspector(isPresented: $state.showInspector) {
            DetailsPane(state: state)
                .inspectorColumnWidth(min: 300, ideal: 380, max: 560)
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
        if !state.nodes.isEmpty {
            ToolbarItem(placement: .primaryAction) { findField }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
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

    /// Narrower than the system's search field, which would take a third of the window.
    private var findField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in Graph", text: $state.nodeFilter)
                .textFieldStyle(.plain)
                .focused($isFinding)
                .onExitCommand {
                    state.nodeFilter = ""
                    isFinding = false
                }
            if !state.nodeFilter.isEmpty {
                Button(action: { state.nodeFilter = "" }) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 170)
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
            .confirmationDialog("Clear all questions?", isPresented: isPending(.history)) {
                Button("Clear Questions", role: .destructive) { state.deleteAllChats() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every saved question and answer is deleted. This cannot be undone.")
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
