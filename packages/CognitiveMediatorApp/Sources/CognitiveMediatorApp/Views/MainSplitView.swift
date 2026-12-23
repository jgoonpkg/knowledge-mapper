import SwiftUI
import UniformTypeIdentifiers
import CognitiveMediatorCore
import CognitiveMediatorLogic

public enum AppTab: String, CaseIterable, Identifiable {
    case graph = "Graph Explorer"
    case query = "Cognitive Trace"
    case ingest = "Document Studio"
    
    public var id: String { rawValue }
    public var icon: String {
        switch self {
        case .graph: return "circle.hexagongrid.fill"
        case .query: return "sparkle.magnifyingglass"
        case .ingest: return "doc.text.fill"
        }
    }
}

struct MainSplitView: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showClearConfirmation = false
    @State private var showClearHistoryConfirmation = false
    
    private var colorSchemeOverride: ColorScheme? {
        switch state.appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    private var searchBar: some View {
            HStack(spacing: 12) {
                Image(systemName: "sparkle.magnifyingglass")
                    .foregroundStyle(.blue)
                    .font(.title3)
                
                TextField(state.useAIExtract ? "Search or query your library..." : "Query your knowledge graph...", text: $state.currentQuery)
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .rounded))
                    .onSubmit {
                        state.executeQuery()
                    }

                if let docId = state.selectedDocId,
                   let doc = state.loadedDocuments.first(where: { $0.id == docId }) {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.text.fill")
                            .font(.caption2)
                        Text(doc.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Button(action: { state.selectedDocId = nil }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear document scope for \(doc.title)")
                        .help("Clear document scope")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.blue.opacity(0.14), in: Capsule())
                    .foregroundStyle(.blue)
                }

                Toggle("AI", isOn: $state.useAIExtract)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("Use optional local AI + embedder for extraction and grounded answers")

                if state.isQuerying {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Query") {
                        state.executeQuery()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    var body: some View {
        NavigationSplitView {
            List {
                Section("Loaded Documents") {
                    if state.loadedDocuments.isEmpty {
                        Text("None yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.loadedDocuments) { doc in
                            HoverDeleteRow(
                                title: doc.title, icon: "doc.text", isSelected: state.selectedDocId == doc.id,
                                deleteIcon: "xmark.circle.fill", deleteLabel: "Remove \(doc.title)",
                                select: { state.selectDocument(docId: doc.id) },
                                delete: { state.removeDocument(docId: doc.id) }
                            )
                        }
                        Button(action: { state.reindexAll() }) {
                            Label("Re-index All", systemImage: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(state.isIngesting)
                        .help("Read every document again from its file and rebuild the search index")
                    }
                }

                Section("Query History") {
                    if state.chatSessions.isEmpty {
                        Text("No saved queries")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.chatSessions) { session in
                            // The view shows a thread's latest question, so name it by that.
                            let title = session.messages.last(where: \.isUser)?.text ?? session.title
                            HoverDeleteRow(
                                title: title, icon: "clock", isSelected: state.activeChatId == session.id,
                                deleteIcon: "trash", deleteLabel: "Delete query \(title)",
                                select: { state.selectChat(id: session.id) },
                                delete: { state.deleteChat(id: session.id) }
                            )
                            .contextMenu {
                                Button("Delete Query") { state.deleteChat(id: session.id) }
                                Button("Clear All History…") { showClearHistoryConfirmation = true }
                            }
                        }
                    }
                }

                Section {
                    AIStatusRows(chat: state.chatHealth, embedding: state.embedHealth)
                }
            }
            .navigationTitle("Cognitive Mediator")
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 360)
        } detail: {
            Group {
                switch state.selectedTab {
                case .graph:
                    GraphCanvasView(state: state)
                case .query:
                    QueryTraceDetailView(state: state)
                case .ingest:
                    DocumentStudioView(state: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A safe-area bar, so scrolled text fades out beneath it.
            .safeAreaBar(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    searchBar
                    StatusBarView(state: state)
                }
            }
        }
        .inspector(isPresented: $state.showInspector) {
            InspectorPaneView(state: state)
                .inspectorColumnWidth(min: 260, ideal: 320, max: 420)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url = url {
                        DispatchQueue.main.async {
                            state.ingestFile(url: url)
                        }
                    }
                }
            }
            return !providers.isEmpty
        }
        .task {
            while !Task.isCancelled {
                await state.refreshServerStatus()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        .preferredColorScheme(colorSchemeOverride)
        .sheet(isPresented: $state.showSettings) {
            AISettingsSheet(state: state)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $state.selectedTab) {
                    ForEach(AppTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { state.openWorkspace() }) {
                    Label("Open", systemImage: "folder")
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { 
                    if reduceMotion {
                        state.showInspector.toggle()
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            state.showInspector.toggle()
                        }
                    }
                }) {
                    Label("Toggle Inspector", systemImage: "sidebar.trailing")
                }
                Menu {
                    Button("New Query") { state.startNewQuery() }
                    Button("Save As…") { state.saveWorkspaceAs() }
                    Button("AI Settings…") { state.showSettings = true }
                    Divider()
                    Button("Clear All History…") { showClearHistoryConfirmation = true }
                        .disabled(state.chatSessions.isEmpty)
                    Button("Clear Graph…") { showClearConfirmation = true }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("Clear all query history?", isPresented: $showClearHistoryConfirmation) {
            Button("Clear All History", role: .destructive) { state.deleteAllChats() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every saved query and answer is deleted. This cannot be undone.")
        }
        .confirmationDialog("Clear the graph?", isPresented: $showClearConfirmation) {
            Button("Clear App Documents") { state.clearGraph() }
            Button("Clear Everything, Including MCP Documents", role: .destructive) {
                state.clearGraph(includeMCPDocs: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Documents added through MCP stay in graph.json unless you clear everything.")
        }
    }
}

/// A sidebar row whose delete button appears under the pointer.
struct HoverDeleteRow: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let deleteIcon: String
    let deleteLabel: String
    let select: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                Label(title, systemImage: icon)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundColor(isSelected ? .accentColor : .primary)
            }
            .buttonStyle(.plain)
            .accessibilityAction(named: Text(deleteLabel), delete)
            Spacer()
            Button(action: delete) {
                Image(systemName: deleteIcon)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .accessibilityLabel(deleteLabel)
            .help(deleteLabel)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { Button(deleteLabel, action: delete) }
    }
}

/// One line while both servers are well; the two rows on request or when something is wrong.
struct AIStatusRows: View {
    let chat: ServerHealth
    let embedding: ServerHealth
    @State private var expanded = false

    var body: some View {
        let summary = serverSummary(chat: chat, embedding: embedding)
        let color: Color
        switch summary.level {
        case .ready: color = .green
        case .checking: color = .gray
        case .warning: color = .orange
        case .error: color = .red
        }
        let open = expanded || summary.needsAttention
        return Group {
            Button(action: { expanded.toggle() }) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(summary.text)
                    Spacer()
                }
                .font(.caption)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(open ? "Server details shown" : "Shows server details")
            if open {
                ServerRow(name: "Chat", health: chat)
                ServerRow(name: "Embedding", health: embedding)
            }
        }
    }
}

struct ServerRow: View {
    let name: String
    let health: ServerHealth

    private var appearance: (text: String, color: Color) {
        switch health {
        case .unknown: return ("Checking...", .gray)
        case .ready: return ("Ready", .green)
        case .offline: return ("Offline", .red)
        case .noModel: return ("No model", .orange)
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(appearance.color).frame(width: 7, height: 7)
            Text(name)
            Spacer()
            Text(appearance.text).foregroundStyle(.secondary)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

/// Import and indexing progress, errors and warnings, visible on every tab.
struct StatusBarView: View {
    @ObservedObject var state: AppState

    private var message: String? {
        guard let message = state.ingestionMessage, state.isIngesting || statusLifetime(message) != 0 else { return nil }
        return message
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.isIngesting || message != nil || state.importWarning != nil {
                banner
            }
        }
        // Routine notices clear themselves; warnings and errors wait to be dismissed.
        .task(id: "\(state.isIngesting) \(state.ingestionMessage ?? "")") {
            guard !state.isIngesting, let current = state.ingestionMessage,
                  let lifetime = statusLifetime(current), lifetime > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000))
            if !Task.isCancelled && state.ingestionMessage == current { state.ingestionMessage = nil }
        }
    }

    private var banner: some View {
        HStack(alignment: .top, spacing: 10) {
            if state.isIngesting { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                if let warning = state.importWarning {
                    Text(warning).foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .textSelection(.enabled)
            Spacer()
            if state.isIngesting {
                Button("Stop") { state.cancelIngestion() }
                    .controlSize(.small)
                    .buttonStyle(.glass)
            } else {
                Button(action: {
                    state.ingestionMessage = nil
                    state.importWarning = nil
                }) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss status")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

struct InspectorPaneView: View {
    @ObservedObject var state: AppState
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // The query view lists these under its answer.
                if !state.latestSemanticExcerpts.isEmpty && state.selectedTab != .query {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Semantic Excerpts (\(state.latestSemanticExcerpts.count))")
                            .font(.headline)

                        ForEach(state.latestSemanticExcerpts) { excerpt in
                            ExcerptRow(source: excerpt.page.map { "\(excerpt.docTitle) · p. \($0)" } ?? excerpt.docTitle,
                                       text: excerpt.text, lineLimit: 6)
                        }
                    }
                    Divider()
                }

                if let node = state.selectedNode {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(node.label)
                            .font(.title2.weight(.bold))
                        
                        if let kind = node.kind {
                            Text(kind)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.blue.opacity(0.15), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }
                    
                    Divider()
                    
                    NodeDetails(state: state, node: node)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "circle.dotted")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Node Selected")
                            .font(.headline)
                        Text("Click any node on the graph canvas to inspect its source attributions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                }
            }
            .padding()
        }
    }
}

struct NodeDetails: View {
    @ObservedObject var state: AppState
    let node: NodeBridge

    var body: some View {
        let connections = state.connections(of: node.id)
        if !connections.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Connections (\(connections.count))")
                    .font(.headline)
                    .padding(.bottom, 4)
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(connections) { connection in
                        Button(action: { state.jump(to: connection.node) }) {
                            HStack(spacing: 6) {
                                Text(connection.node.label).lineLimit(1)
                                Spacer()
                                Text(connection.relations)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .font(.callout)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Divider()
        }

        VStack(alignment: .leading, spacing: 10) {
            Text("Source Attributions (\(node.attributions.count))")
                .font(.headline)
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(passages(node.attributions, in: state.loadedDocuments)) { passage in
                    ExcerptRow(source: passage.source, text: passage.text, lineLimit: nil)
                }
            }
        }
    }
}

struct DocumentStudioView: View {
    @ObservedObject var state: AppState
    
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                TextField("Document Title", text: $state.ingestedTitle)
                    .textFieldStyle(.roundedBorder)
                
                Toggle("AI Extract", isOn: $state.useAIExtract)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if !state.isIngesting {
                    Button(action: { state.ingestDefaultDocument() }) {
                        Label("Ingest & Build Graph", systemImage: "arrow.down.doc.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            
            TextEditor(text: $state.ingestedContent)
                .font(.system(.body, design: .monospaced))
                .padding(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        }
        .padding(20)
    }
}


struct AISettingsSheet: View {
    @ObservedObject var state: AppState
    @State private var showAdvanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Local AI Endpoint Settings", systemImage: "gearshape.2.fill")
                    .font(.headline)
                Spacer()
                Button("Done") { state.showSettings = false }
                    .buttonStyle(.borderedProminent)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Query Mode")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Query Mode", selection: $state.useAIExtract) {
                    Text("Deterministic + Local AI").tag(true)
                    Text("Deterministic Only").tag(false)
                }
                .pickerStyle(.segmented)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Appearance & Graph")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Appearance", selection: $state.appearanceMode) {
                    Text("Auto").tag("auto")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                Toggle("Hide unconnected nodes", isOn: $state.hideUnconnectedNodes)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("OpenAI-Compatible Chat Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8080/v1/chat/completions", text: $state.aiEndpointURL)
                    .textFieldStyle(.roundedBorder)
                Text("Embedding Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8080/v1/embeddings", text: $state.embedEndpointURL)
                    .textFieldStyle(.roundedBorder)
            }

            if state.hasRemoteEndpoint {
                Label("Remote endpoint configured — document excerpts will leave this Mac.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 12) {
                Button("Test Connection") {
                    state.testAIConnection()
                }
                .buttonStyle(.bordered)

                if !state.aiConnectionStatus.isEmpty {
                    Text(state.aiConnectionStatus)
                        .font(.caption)
                        .foregroundStyle(state.aiConnectionStatus.hasPrefix("Connected") ? .green : .secondary)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 8) {
                Button("Copy MCP Config") { state.copyMCPConfig() }
                Button("Sync Graph Now") {
                    state.aiConnectionStatus = "Syncing..."
                    state.exportGraphForMCP { ok in
                        if ok { state.aiConnectionStatus = "Synced ~/.knowledge_mapper/graph.json" }
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Router Endpoint")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("Optional (e.g. http://127.0.0.1:8081/v1/chat/completions)", text: $state.routerEndpointURL)
                        .textFieldStyle(.roundedBorder)
                    Text("Chat Model ID (blank = auto-detect)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("Auto-detect", text: $state.aiModelID)
                        .textFieldStyle(.roundedBorder)
                    Text("Embedding Model ID (blank = auto-detect)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("Auto-detect", text: $state.embedModelID)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Save retrieval trace log (JSONL)", isOn: $state.saveRetrievalTraceLog)
                    HStack(spacing: 8) {
                        Button("Test Router") { state.testRouterConnection() }
                        Button("Open Logs Folder") { state.openLogsFolder() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 8)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
