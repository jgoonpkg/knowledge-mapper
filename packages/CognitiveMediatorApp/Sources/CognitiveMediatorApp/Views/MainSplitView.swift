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
    
    private var colorSchemeOverride: ColorScheme? {
        switch state.appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    private var themeAccentColor: Color {
        switch state.accentTheme {
        case "teal": return .teal
        case "purple": return .purple
        case "orange": return .orange
        default: return .blue
        }
    }

    var body: some View {
        NavigationSplitView {
            List {
                Section("Navigation") {
                    ForEach(AppTab.allCases) { tab in
                        Button(action: { state.selectedTab = tab }) {
                            HStack {
                                Image(systemName: tab.icon)
                                Text(tab.rawValue)
                            }
                            .foregroundColor(state.selectedTab == tab ? .blue : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                
                Section("Loaded Documents") {
                    if state.loadedDocuments.isEmpty {
                        Text("None yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.loadedDocuments) { doc in
                            HStack(spacing: 6) {
                                Button(action: { state.selectDocument(docId: doc.id) }) {
                                    Label(doc.title, systemImage: "doc.text")
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundColor(state.selectedDocId == doc.id ? .blue : .primary)
                                }
                                .buttonStyle(.plain)
                                Spacer()
                                Button(action: { state.removeDocument(docId: doc.id) }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(doc.title)")
                            }
                        }
                        Button(action: { state.reindexAll() }) {
                            Label("Re-index All", systemImage: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                        .disabled(state.isIngesting)
                        .help("Read every document again from its file and rebuild the search index")
                    }
                }

                Section("AI Servers") {
                    ServerRow(name: "Chat", health: state.chatHealth)
                    ServerRow(name: "Embedding", health: state.embedHealth)
                    if state.chatHealth == .offline || state.embedHealth == .offline {
                        Button(action: { state.startServers() }) {
                            Label("Start Servers", systemImage: "play.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                    }
                }

                Section("Query History") {
                    if state.chatSessions.isEmpty {
                        Text("No saved queries")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.chatSessions) { session in
                            HStack(spacing: 6) {
                                Button(action: { state.selectChat(id: session.id) }) {
                                    Label(session.title, systemImage: "bubble.left")
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundColor(state.activeChatId == session.id ? .blue : .primary)
                                }
                                .buttonStyle(.plain)
                                Spacer()
                                Button(action: { state.deleteChat(id: session.id) }) {
                                    Image(systemName: "trash")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Delete query \(session.title)")
                                .help("Delete query permanently")
                            }
                        }
                        Button(action: { state.deleteAllChats() }) {
                            Label("Clear All History", systemImage: "trash.slash")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("Knowledge Metrics") {
                    LabeledContent("Documents", value: "\(state.documentsCount)")
                    LabeledContent("Entities", value: "\(state.nodesCount)")
                    LabeledContent("Relations", value: "\(state.edgesCount)")
                }
                
                Section("Hardware Acceleration") {
                    HStack {
                        Image(systemName: "cpu.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading) {
                            Text("Native Rust + SwiftUI")
                                .font(.subheadline.weight(.medium))
                            Text("OpenAI-Compatible AI Ready")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .navigationTitle("Cognitive Mediator")
            .listStyle(.sidebar)
        } detail: {
            VStack(spacing: 0) {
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
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.regularMaterial)
                .overlay(Divider(), alignment: .bottom)

                StatusBarView(state: state)
                
                HStack(spacing: 0) {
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
                    
                    if state.showInspector {
                        Divider()
                        InspectorPaneView(state: state)
                            .frame(width: 320)
                            .background(.regularMaterial)
                            .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    }
                }
            }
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
        .tint(themeAccentColor)
        .sheet(isPresented: $state.showSettings) {
            AISettingsSheet(state: state)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { state.openWorkspace() }) {
                    Label("Open", systemImage: "folder")
                }
                .keyboardShortcut("o", modifiers: .command)
                Button(action: { state.saveWorkspaceAs() }) {
                    Label("Save As", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s", modifiers: .command)
                Button(action: { showClearConfirmation = true }) {
                    Label("Clear", systemImage: "trash")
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
                Button(action: { state.showSettings = true }) {
                    Label("AI Settings", systemImage: "gearshape")
                }
                Picker("View", selection: $state.selectedTab) {
                    ForEach(AppTab.allCases) { tab in
                        Image(systemName: tab.icon)
                            .accessibilityLabel(tab.rawValue)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                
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

    var body: some View {
        if state.isIngesting || state.ingestionMessage != nil || state.importWarning != nil {
            HStack(alignment: .top, spacing: 10) {
                if state.isIngesting { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 2) {
                    if let message = state.ingestionMessage {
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
            .background(.regularMaterial)
            .overlay(Divider(), alignment: .bottom)
        }
    }
}

struct InspectorPaneView: View {
    @ObservedObject var state: AppState
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !state.latestSemanticExcerpts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Semantic Excerpts (\(state.latestSemanticExcerpts.count))")
                            .font(.headline)

                        ForEach(state.latestSemanticExcerpts) { excerpt in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(excerpt.docTitle)
                                        .font(.caption2.bold())
                                        .foregroundStyle(.blue)
                                        .lineLimit(1)
                                    Spacer()
                                    if let page = excerpt.page {
                                        Text("p. \(page)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(excerpt.text)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(6)
                            }
                            .padding(10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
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
                    
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Source Attributions (\(node.attributions.count))")
                            .font(.headline)
                        
                        ForEach(Array(node.attributions.enumerated()), id: \.offset) { _, span in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(span.docId)
                                        .font(.caption2.bold())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("Line \(span.line)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text("\"\(span.excerpt)\"")
                                    .font(.subheadline)
                                    .italic()
                            }
                            .padding(10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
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

struct QueryTraceDetailView: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !state.chatMessages.isEmpty {
                        HStack {
                            Label(
                                state.useAIExtract ? "Evidence Trace" : "Deterministic Graph Trace",
                                systemImage: state.useAIExtract ? "text.magnifyingglass" : "point.3.connected.trianglepath.dotted"
                            ).font(.headline).foregroundStyle(.secondary)
                            Spacer()
                            Button(action: { state.copyTraceAsMarkdown() }) {
                                Label("Copy Markdown", systemImage: "doc.on.doc")
                            }.buttonStyle(.bordered).controlSize(.small)
                            Button(action: { state.clearChat() }) {
                                Label("New Query", systemImage: "plus.bubble")
                            }.buttonStyle(.bordered).controlSize(.small)
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(state.chatMessages) { msg in
                                if msg.isUser {
                                    HStack {
                                        Spacer(minLength: 60)
                                        VStack(alignment: .trailing, spacing: 4) {
                                            if let scope = msg.scopeTitle {
                                                Text("Scoped: \(scope)").font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Text(msg.text)
                                                .font(.body)
                                                .padding(.horizontal, 14).padding(.vertical, 10)
                                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                                                .textSelection(.enabled)
                                        }
                                    }
                                } else {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Label(
                                                msg.note == "Deterministic Graph" ? "Deterministic Answer" : "Local AI Grounded Answer",
                                                systemImage: msg.note == "Deterministic Graph" ? "point.3.connected.trianglepath.dotted" : "cpu"
                                            ).font(.caption.weight(.semibold)).foregroundStyle(.teal)
                                            Spacer()
                                            if let note = msg.note { Text(note).font(.caption2).foregroundStyle(.secondary) }
                                        }
                                        Text(msg.text).font(.body).textSelection(.enabled)
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.teal.opacity(0.25), lineWidth: 1))
                                }
                            }
                        }.id("chatBottom")
                    }

                    if state.canTryAnywayQuestion != nil {
                        HStack(spacing: 10) {
                            Text("Gate blocked LLM call to prevent guessing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Try anyway") {
                                state.tryAnywayWithLocalAI()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }

                    if let rTrace = state.latestRetrievalTrace {
                        DisclosureGroup(
                            "Retrieval Trace · \(rTrace.excerptsKept) excerpts · gate \(rTrace.gatePassed ? "PASS" : "FAIL") (\(rTrace.topScore.map { String(format: "%.3f", $0) } ?? "n/a"))",
                            isExpanded: $state.showRetrievalTrace
                        ) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Embed: \(rTrace.embedStatus) (\(rTrace.embedMs) ms) · Chunks: \(rTrace.chunksEmbedded)/\(rTrace.chunksTotal)")
                                Text("Router: \(rTrace.routerStatus)\(rTrace.routerScope.map { " -> \($0)" } ?? "") (\(rTrace.routerMs) ms) · Gate: \(String(format: "%.2f", rTrace.gateThreshold))")
                                Text("Timings: retrieval \(rTrace.retrievalMs) ms · llm \(rTrace.llmMs) ms")
                                if !rTrace.topDocs.isEmpty {
                                    ForEach(rTrace.topDocs) { d in
                                        Text("  • \(d.docTitle): top \(String(format: "%.3f", d.topScore)), kept \(d.keptCount)")
                                    }
                                }
                            }
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }

                    if let trace = state.latestTrace {
                        if state.useAIExtract {
                            DisclosureGroup("Cognitive Trace (\(trace.matchedTriples.count) Triples · \(trace.tracePath.count) Spans)", isExpanded: $state.showTraceDetails) {
                                traceDetailsContent(trace: trace).padding(.top, 10)
                            }.font(.headline).padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        } else {
                            traceDetailsContent(trace: trace)
                        }
                    } else if let error = state.queryError, state.chatMessages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                            Text("Query Failed").font(.headline)
                            Text(error).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.top, 40)
                    } else if state.chatMessages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: state.useAIExtract ? "bubble.left.and.bubble.right" : "magnifyingglass").font(.largeTitle).foregroundStyle(.secondary)
                            Text(state.useAIExtract ? "Run a Query" : "No Active Query").font(.headline)
                            Text("Query your loaded documents above to inspect grounded page citations, matched triples, and graph evidence traces.")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }.padding(24)
            }
            .onChange(of: state.chatMessages.count) { _ in
                if reduceMotion {
                    proxy.scrollTo("chatBottom", anchor: .bottom)
                } else {
                    withAnimation { proxy.scrollTo("chatBottom", anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private func traceDetailsContent(trace: QueryTraceBridge) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Matched Knowledge Graph Triples").font(.headline)
                ForEach(Array(trace.matchedTriples.enumerated()), id: \.offset) { _, triple in
                    HStack {
                        Text(triple.source).bold()
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                        Text(triple.relation).font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.purple.opacity(0.15), in: Capsule()).foregroundStyle(.purple)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                        Text(triple.target).bold()
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Deterministic Evidence Trail (\(trace.tracePath.count) Spans)").font(.headline)
                ForEach(Array(trace.tracePath.enumerated()), id: \.offset) { idx, span in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label("Evidence #\(idx + 1)", systemImage: "quote.opening").font(.caption.bold()).foregroundStyle(.blue)
                            Spacer()
                            Text("\(span.docId) : Line \(span.line)").font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(span.excerpt).font(.body)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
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
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        }
        .padding(20)
    }
}


struct AISettingsSheet: View {
    @ObservedObject var state: AppState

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
                Text("Appearance & Theme")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Picker("Appearance", selection: $state.appearanceMode) {
                        Text("Auto").tag("auto")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 200)

                    Picker("Theme", selection: $state.accentTheme) {
                        Text("Blue").tag("blue")
                        Text("Teal").tag("teal")
                        Text("Purple").tag("purple")
                        Text("Orange").tag("orange")
                    }
                    .pickerStyle(.menu)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Quick Presets")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("MLX (:8080)") {
                        state.aiEndpointURL = "http://127.0.0.1:8080/v1/chat/completions"
                        state.embedEndpointURL = "http://127.0.0.1:8080/v1/embeddings"
                        state.aiModelID = ""
                        state.embedModelID = ""
                    }
                    Button("Ollama (:11434)") {
                        state.aiEndpointURL = "http://127.0.0.1:11434/v1/chat/completions"
                        state.embedEndpointURL = "http://127.0.0.1:11434/v1/embeddings"
                        state.aiModelID = ""
                        state.embedModelID = ""
                    }
                    Button("LM Studio (:1234)") {
                        state.aiEndpointURL = "http://127.0.0.1:1234/v1/chat/completions"
                        state.embedEndpointURL = "http://127.0.0.1:1234/v1/embeddings"
                        state.aiModelID = ""
                        state.embedModelID = ""
                    }
                    Button("llama.cpp (:8082)") {
                        state.aiEndpointURL = "http://127.0.0.1:8082/v1/chat/completions"
                        state.embedEndpointURL = "http://127.0.0.1:8082/v1/embeddings"
                        state.aiModelID = ""
                        state.embedModelID = ""
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("OpenAI-Compatible Chat Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8080/v1/chat/completions", text: $state.aiEndpointURL)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Chat Model ID (blank = auto-detect)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Auto-detect", text: $state.aiModelID)
                    .textFieldStyle(.roundedBorder)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Router Endpoint")
                    .font(.caption)
                TextField("Optional (e.g. http://127.0.0.1:8081/v1/chat/completions)", text: $state.routerEndpointURL)
                    .textFieldStyle(.roundedBorder)
                Text("Embedding Endpoint")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8080/v1/embeddings", text: $state.embedEndpointURL)
                    .textFieldStyle(.roundedBorder)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Save retrieval trace log (JSONL)", isOn: $state.saveRetrievalTraceLog)
                Toggle("Run local AI server only while app is open", isOn: $state.manageServerLifecycle)
                    .onChange(of: state.manageServerLifecycle) { enabled in
                        if enabled { state.startManagedServerIfNeeded() }
                    }
                TextField("Start command (e.g. /path/to/start-server)", text: $state.serverStartCommand)
                    .textFieldStyle(.roundedBorder)
                if state.manageServerLifecycle {
                    Text("Starts on launch if offline, and stops on quit only if launched by this app.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Stop command (e.g. /path/to/stop-server)", text: $state.serverStopCommand)
                        .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Embedding Model ID (blank = auto-detect)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Auto-detect", text: $state.embedModelID)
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
                Button("Test Router") { state.testRouterConnection() }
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
                Button("Open Logs Folder") { state.openLogsFolder() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(20)
        .frame(width: 500)
    }
}
