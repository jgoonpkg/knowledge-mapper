import AppKit
import CognitiveMediatorCore
import CognitiveMediatorLogic
import Combine
import Foundation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

public struct SemanticExcerpt: Codable, Identifiable, Sendable {
    public let id: String
    public let docTitle: String
    public let page: Int?
    /// Set when the passage runs over to a later page.
    var lastPage: Int? = nil
    public let text: String

    var source: String {
        guard let page else { return docTitle }
        return "\(docTitle) · p. \(page)" + (lastPage.map { "–\($0)" } ?? "")
    }
}

extension SemanticExcerpt {
    init(_ chunk: DocumentChunk) {
        let first = chunk.pages?.first?.page ?? chunk.page
        let last = chunk.pages?.last?.page
        self.init(id: chunk.id, docTitle: chunk.docTitle, page: first, lastPage: last == first ? nil : last, text: chunk.text)
    }
}

public struct ChatMessage: Codable, Identifiable, Sendable {
    public let id: UUID
    public let isUser: Bool
    public let text: String
    public let note: String?
    public let scopeTitle: String?
    /// What the answer rested on. Nil for questions, and for history saved before this was kept.
    var sources: QuerySources? = nil
}

public struct ChatSession: Codable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var updatedAt: Date
    public var messages: [ChatMessage]
}

public struct RetrievalDocScore: Codable, Identifiable, Sendable {
    public var id: String { docId }
    public let docId: String
    public let docTitle: String
    public let topScore: Double
    public let keptCount: Int
}

public struct RetrievalTrace: Codable, Sendable {
    public let timestamp: String
    public let question: String
    public let embedStatus: String
    public let embedMs: Int
    public let chunksEmbedded: Int
    public let chunksTotal: Int
    public let routerStatus: String
    public let routerScope: String?
    public let routerMs: Int
    public let gateThreshold: Double
    public let gatePassed: Bool
    public let topScore: Double?
    public let topDocs: [RetrievalDocScore]
    public let excerptsKept: Int
    public let retrievalMs: Int
    public let llmMs: Int
}

/// Something the menu bar asks of the graph, which lives in the view.
enum CanvasCommand {
    case zoomToFit, tidyUp
}

/// What the canvas keeps in view while the window and the graph change.
enum CanvasFraming: Equatable {
    case everything
    case nodes([String])
    /// The user has panned or zoomed, so the view is theirs.
    case free
}

/// A deletion waiting for the user's yes.
enum PendingClear {
    case graph, history
}

public final class AppState: ObservableObject {
    /// The running query and what it has found, kept even while another thread is on screen.
    private var inFlight: (chatId: UUID?, sources: QuerySources)? = nil

    public private(set) var engine: KnowledgeGraphEngine

    @Published public var nodes: [NodeBridge] = []
    @Published public var edges: [EdgeBridge] = []
    /// Rebuilt whenever nodes and edges are, so drawing never has to count connections.
    public private(set) var graphIndex = GraphIndex()
    @Published public var loadedDocuments: [StoredDocument] = []
    @Published public var selectedNode: NodeBridge? = nil
    @Published public var selectedEdge: EdgeBridge? = nil
    @Published public var showInspector: Bool = false

    @Published public var currentQuery: String = ""
    @Published public var latestTrace: QueryTraceBridge? = nil {
        didSet { updateAnswerNodes() }
    }
    /// What the open answer is about: the names the search recognised and those the answer mentions.
    private(set) var answerNodeIDs: [String] = []
    @Published public var isQuerying: Bool = false
    @Published public var queryError: String? = nil
    @Published public var aiSynthesizedAnswer: String? = nil
    @Published public var aiAnswerNote: String? = nil
    @Published public var latestRetrievalTrace: RetrievalTrace? = nil
    @Published public var showRetrievalTrace: Bool = false
    @Published public var saveRetrievalTraceLog: Bool = UserDefaults.standard.bool(forKey: "cm_save_retrieval_log") {
        didSet { UserDefaults.standard.set(saveRetrievalTraceLog, forKey: "cm_save_retrieval_log") }
    }
    @Published public var canTryAnywayQuestion: String? = nil
    @Published public var latestSemanticExcerpts: [SemanticExcerpt] = []
    @Published public var chatMessages: [ChatMessage] = [] {
        didSet { updateAnswerNodes() }
    }
    @Published public var chatSessions: [ChatSession] = []
    @Published public var activeChatId: UUID? = nil
    @Published public var showTraceDetails: Bool = false

    @Published public var ingestedTitle: String = ""
    @Published public var ingestedContent: String = ""
    @Published public var isIngesting: Bool = false
    /// True while the graph is being rebuilt from the loaded documents.
    @Published public private(set) var isBuildingGraph = false
    private var graphBuild: Task<Void, Never>?
    @Published public var useAIExtract: Bool = false
    @Published public var ingestionMessage: String? = nil
    /// Stays visible after indexing messages replace the status line.
    @Published public var importWarning: String? = nil
    @Published public var chatHealth: ServerHealth = .unknown
    @Published public var embedHealth: ServerHealth = .unknown
    private var isIndexing = false

    @Published public var canvasScale: CGFloat = 1.0
    @Published public var canvasOffset: CGSize = .zero
    @Published public var nodePositions: [String: CGPoint] = [:]
    @Published var isChoosingFiles = false
    @Published var isAddingText = false
    @Published var pendingClear: PendingClear?
    /// True while Claude's memory is on screen instead of the graph.
    @Published private(set) var showsMemory = false
    /// Counts up each time the search bar should take the keyboard.
    @Published var searchFocusRequests = 0
    let canvasCommands = PassthroughSubject<CanvasCommand, Never>()
    @Published public var appearanceMode: String = UserDefaults.standard.string(forKey: "cm_appearance") ?? "auto" {
        didSet { UserDefaults.standard.set(appearanceMode, forKey: "cm_appearance") }
    }
    @Published public var aiConnectionStatus: String = ""
    @Published public var hideUnconnectedNodes: Bool = UserDefaults.standard.object(forKey: "cm_hide_unconnected") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hideUnconnectedNodes, forKey: "cm_hide_unconnected") }
    }
    @Published public var aiEndpointURL: String =
        UserDefaults.standard.string(forKey: "cm_ai_endpoint")
        ?? ProcessInfo.processInfo.environment["CM_AI_URL"]
        ?? "http://127.0.0.1:8080/v1/chat/completions"
    {
        didSet { UserDefaults.standard.set(aiEndpointURL, forKey: "cm_ai_endpoint") }
    }
    @Published public var aiModelID: String =
        UserDefaults.standard.string(forKey: "cm_ai_model")
        ?? ProcessInfo.processInfo.environment["CM_AI_MODEL"]
        ?? ""
    {
        didSet { UserDefaults.standard.set(aiModelID, forKey: "cm_ai_model") }
    }
    @Published public var routerEndpointURL: String = UserDefaults.standard.string(forKey: "cm_router_endpoint") ?? ""
    {
        didSet { UserDefaults.standard.set(routerEndpointURL, forKey: "cm_router_endpoint") }
    }

    @Published public var embedEndpointURL: String =
        UserDefaults.standard.string(forKey: "cm_embed_endpoint")
        ?? ProcessInfo.processInfo.environment["CM_EMBED_URL"]
        ?? "http://127.0.0.1:8080/v1/embeddings"
    {
        didSet { UserDefaults.standard.set(embedEndpointURL, forKey: "cm_embed_endpoint") }
    }
    @Published public var embedModelID: String =
        UserDefaults.standard.string(forKey: "cm_embed_model")
        ?? ProcessInfo.processInfo.environment["CM_EMBED_MODEL"]
        ?? ""
    {
        didSet { UserDefaults.standard.set(embedModelID, forKey: "cm_embed_model") }
    }
    @Published public var selectedDocId: String? = nil {
        didSet { updateScopedNodes() }
    }
    /// The nodes the chosen document mentions. Nil when every document is in scope.
    private(set) var scopedNodeIDs: Set<String>?

    public var lastPanOffset: CGSize = .zero
    public var lastScale: CGFloat = 1.0
    public var dragStartPositions: [String: CGPoint] = [:]
    public var canvasSize: CGSize = CGSize(width: 800, height: 600)
    public var isDraggingNode: Bool = false
    public var scrollMonitor: Any? = nil
    public var panMonitor: Any? = nil
    public var panDragOrigin: CGPoint? = nil
    var framing = CanvasFraming.everything
    private let imports = SerialTaskQueue()
    /// Serial, so an older chunk cache never lands on top of a newer one.
    private let cacheQueue = DispatchQueue(label: "cm.chunk-cache", qos: .utility)
    private var embeddingIndexTask: Task<Void, Never>? = nil
    private var documentChunks: [DocumentChunk] = []
    /// Documents the app dropped that must still be removed from the shared graph.json.
    private var pendingStoreRemovals: Set<String> = []
    /// Serial, so graph.json writes land in the order they were requested.
    private let graphExportQueue = DispatchQueue(label: "cm.graph-export", qos: .utility)

    private let paths: WorkspacePaths
    private var autosaveURL: URL { paths.autosaveURL }
    private var chunksCacheURL: URL { paths.chunksCacheURL }
    private var chatsCacheURL: URL { paths.chatsCacheURL }

    /// `startServices` is off in tests, so they never start or probe real AI servers.
    public init(paths: WorkspacePaths = WorkspacePaths(), startServices: Bool = true) {
        self.paths = paths
        self.engine = KnowledgeGraphEngine()
        DispatchQueue.main.async {
            self.loadAutoSave()
            self.loadChats()
            guard startServices else { return }
            self.autoDetectLocalAIIfNeeded()
        }
    }

    @MainActor
    public func refreshGraph() {
        do {
            self.nodes = try engine.getNodes()
            self.edges = try engine.getEdges()
            self.graphIndex = GraphIndex(ids: nodes.map(\.id), edges: edges.map { (from: $0.from, to: $0.to) })
            updateScopedNodes()
            updateAnswerNodes()
        } catch {
            print("Failed to refresh graph: \(error)")
        }
    }

    private func updateAnswerNodes() {
        let matched = latestTrace?.matchedNodes ?? []
        guard let answer = chatMessages.last, !answer.isUser else {
            answerNodeIDs = matched
            return
        }
        let known = Set(matched)
        let named = graphIndex.ranked.isEmpty ? [] : namesMentioned(in: answer.text, among: nodes.map { (id: $0.id, name: $0.label) })
        answerNodeIDs = matched + named.filter { !known.contains($0) }.prefix(20)
    }

    private func updateScopedNodes() {
        scopedNodeIDs = selectedDocId.map { id in
            Set(nodes.filter { $0.attributions.contains { $0.docId == id } }.map(\.id))
        }
    }

    @MainActor
    public func cancelIngestion() {
        imports.cancelAll()
        isIngesting = false
        ingestionMessage = "Ingestion cancelled."
    }

    @MainActor
    public func ingestDefaultDocument() {
        let title = self.ingestedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = self.ingestedContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else {
            self.ingestionMessage = "Paste or drop some text first."
            return
        }
        let finalTitle = title.isEmpty ? "Untitled Note" : title
        let slug = finalTitle.lowercased().replacingOccurrences(of: " ", with: "-")
        let docId = "doc-\(slug)-\(Int(Date().timeIntervalSince1970))"

        let runAI = useAIExtract
        enqueueImport(runAI ? "Extracting entities via local AI..." : "Ingesting '\(finalTitle)'...") {
            var summary: String? = nil
            var suffix = ""
            if runAI {
                let (extracted, tokPerSec) = await self.extractTriplesWithMLX(text: String(content.prefix(6000)))
                if Task.isCancelled { return }
                if let extracted {
                    summary = extracted
                    suffix = tokPerSec.map { " (\($0))" } ?? ""
                } else {
                    suffix = " (local AI offline; used standard parser)"
                }
            }
            await self.ingestText(docId: docId, title: finalTitle, content: content, extracted: summary, noteSuffix: suffix)
        }
        ingestedTitle = ""
        ingestedContent = ""
    }

    @MainActor
    public var hasRemoteEndpoint: Bool {
        let localHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
        for raw in [aiEndpointURL, embedEndpointURL, routerEndpointURL] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let host = URL(string: trimmed)?.host?.lowercased() else { continue }
            if !localHosts.contains(host) { return true }
        }
        return false
    }

    public func testAIConnection() {
        let endpoint = aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        aiConnectionStatus = "Testing..."
        Task.detached(priority: .userInitiated) {
            let modelsURLStr = endpoint.replacingOccurrences(of: "/chat/completions", with: "/models")
            guard let url = URL(string: modelsURLStr) else {
                await MainActor.run { self.aiConnectionStatus = "Invalid URL" }
                return
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 5
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let list = json["data"] as? [[String: Any]]
                {
                    let names = list.compactMap { $0["id"] as? String }.prefix(3)
                    let msg = names.isEmpty ? "Connected (0 models listed)" : "Connected: " + names.joined(separator: ", ")
                    await MainActor.run { self.aiConnectionStatus = msg }
                    return
                }
                await MainActor.run { self.aiConnectionStatus = "Connected (non-standard /models response)" }
            } catch {
                await MainActor.run { self.aiConnectionStatus = "Offline / unreachable" }
            }
        }
    }

    public func testRouterConnection() {
        let endpoint = routerEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else {
            aiConnectionStatus = "Router: off (empty URL)"
            return
        }
        aiConnectionStatus = "Testing router..."
        Task.detached(priority: .userInitiated) {
            let modelsURLStr = endpoint.replacingOccurrences(of: "/chat/completions", with: "/models")
            guard let url = URL(string: modelsURLStr) else {
                await MainActor.run { self.aiConnectionStatus = "Router: invalid URL" }
                return
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 3
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let list = json["data"] as? [[String: Any]],
                    let first = list.first?["id"] as? String
                {
                    await MainActor.run { self.aiConnectionStatus = "Router OK: \(first)" }
                    return
                }
                await MainActor.run { self.aiConnectionStatus = "Router connected (no model ID)" }
            } catch {
                await MainActor.run { self.aiConnectionStatus = "Router offline / unreachable" }
            }
        }
    }

    private func resolveOpenAIModel(baseEndpoint: String) async -> String {
        let custom = await MainActor.run { self.aiModelID.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !custom.isEmpty {
            return custom
        }
        let modelsURLStr = baseEndpoint.replacingOccurrences(of: "/chat/completions", with: "/models")
        if let modelsURL = URL(string: modelsURLStr),
            let (data, _) = try? await URLSession.shared.data(from: modelsURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = json["data"] as? [[String: Any]],
            let first = list.first(where: { ($0["id"] as? String)?.contains("embed") == false }) ?? list.first,
            let id = first["id"] as? String
        {
            return id
        }
        return "default"
    }

    private func extractTriplesWithMLX(text: String) async -> (String?, String?) {
        let endpoint = await MainActor.run { self.aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = URL(string: endpoint) else { return (nil, nil) }
        let modelId = await resolveOpenAIModel(baseEndpoint: endpoint)
        let body: [String: Any] = [
            "model": modelId,
            "messages": [
                [
                    "role": "system",
                    "content":
                        "Extract key entities and relationships from the text as short, clear Subject-Verb-Object sentences, one per line (e.g., 'Alice created ProjectX.'). Output ONLY the sentences.",
                ],
                ["role": "user", "content": text],
            ],
            "max_tokens": 700,
            "temperature": 0.1,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return (nil, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120

        let started = Date()
        do {
            let (respData, _) = try await URLSession.shared.data(for: req)
            let elapsed = max(Date().timeIntervalSince(started), 0.01)
            if let json = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]],
                let msg = choices.first?["message"] as? [String: Any],
                let content = msg["content"] as? String,
                !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                var speedNote: String? = nil
                if let usage = json["usage"] as? [String: Any],
                    let toks = usage["completion_tokens"] as? Int, toks > 0
                {
                    let rate = Double(toks) / elapsed
                    speedNote = String(format: "%d tok @ %.1f tok/s", toks, rate)
                }
                return (content.trimmingCharacters(in: .whitespacesAndNewlines), speedNote)
            }
        } catch {
            return (nil, nil)
        }
        return (nil, nil)
    }

    @MainActor
    private func enqueueImport(_ message: String, _ operation: @escaping @MainActor () async -> Void) {
        if !isIngesting {
            ingestionMessage = message
            importWarning = nil
        }
        isIngesting = true
        imports.onIdle = { [weak self] in self?.isIngesting = false }
        imports.enqueue(operation)
    }

    @MainActor
    private func warnAboutImport(_ text: String) {
        importWarning = [importWarning, text].compactMap { $0 }.joined(separator: "\n")
    }

    @MainActor
    public func ingestFile(url: URL) {
        let runAI = self.useAIExtract
        enqueueImport("Reading \(url.lastPathComponent)...") {
            await self.importFile(url, runAI: runAI)
        }
    }

    /// Extracts a file's text off the main thread. Returns nil if the import was cancelled.
    private nonisolated func readFile(_ url: URL) async throws -> (text: String, pageNote: String)? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        guard url.pathExtension.lowercased() == "pdf", let pdf = PDFDocument(url: url) else {
            return (try String(contentsOf: url, encoding: .utf8), "")
        }
        let totalPages = pdf.pageCount
        var pages: [String] = []
        for idx in 0..<totalPages {
            if Task.isCancelled { return nil }
            if idx % 100 == 0 && totalPages > 100 {
                await MainActor.run {
                    self.ingestionMessage = "Reading \(url.lastPathComponent) (page \(idx + 1)/\(totalPages))..."
                }
            }
            if let rawPage = pdf.page(at: idx)?.string {
                let cleanPage = stripTOCLines(rawPage) ?? rawPage.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanPage.isEmpty {
                    pages.append("[Page \(idx + 1)]\n\(cleanPage)")
                }
            }
        }
        return (pages.joined(separator: "\n\n"), " (\(totalPages) pages)")
    }

    @MainActor
    private func importFile(_ url: URL, runAI: Bool, reindexing: Bool = false) async {
        do {
            self.ingestionMessage = "Reading \(url.lastPathComponent)..."
            guard let (rawText, pageCountNote) = try await readFile(url), !Task.isCancelled else { return }

            let title = url.deletingPathExtension().lastPathComponent
            let docId = "file-\(url.lastPathComponent)"
            guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.warnAboutImport("No text found in \(url.lastPathComponent), so it was not added. Scanned PDFs need OCR first.")
                self.ingestionMessage = nil
                return
            }
            var summary: String? = nil
            var suffix = pageCountNote

            if runAI {
                self.ingestionMessage = "Extracting entities from '\(title)' via local AI..."
                let (extracted, tokPerSec) = await self.extractTriplesWithMLX(text: String(rawText.prefix(6000)))
                if Task.isCancelled { return }
                if let extracted = extracted {
                    summary = extracted
                    if let rate = tokPerSec { suffix += " (\(rate))" }
                } else {
                    suffix += " (local AI offline; used standard parser)"
                }
            }

            await self.ingestText(
                docId: docId, title: title, content: rawText, extracted: summary, sourcePath: url.path, noteSuffix: suffix,
                reindexing: reindexing)
        } catch {
            self.ingestionMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    @MainActor
    private func ingestText(
        docId: String, title: String, content: String, extracted: String? = nil, sourcePath: String? = nil, noteSuffix: String = "",
        reindexing: Bool = false
    ) async {
        let eng = self.engine
        let document = StoredDocument(id: docId, title: title, content: content, sourcePath: sourcePath, extracted: extracted)
        let graphText = document.graphText
        do {
            // Chunk first: the graph changes last, so little else can see a half-finished import.
            let (stats, newChunks) = try await Task.detached(priority: .userInitiated) {
                let chunks = buildChunks(docId: docId, docTitle: title, content: content)
                let stats = try eng.ingestDocument(docId: docId, title: title, content: graphText, config: nil)
                return (stats, chunks)
            }.value
            if Task.isCancelled {
                self.discardImport(docId: docId, from: eng)
                return
            }
            // Removing a document rebuilds the engine; add this one to the current engine then.
            if eng !== self.engine {
                _ = try self.engine.ingestDocument(docId: docId, title: title, content: graphText, config: nil)
            }
            if let idx = self.loadedDocuments.firstIndex(where: { $0.id == docId }) {
                if !reindexing && self.loadedDocuments[idx].content != content {
                    self.warnAboutImport("Replaced the earlier '\(title)': a document with that file name was already loaded.")
                }
                self.loadedDocuments[idx] = document
            } else {
                self.loadedDocuments.append(document)
            }
            self.documentChunks.removeAll { $0.docId == docId }
            self.documentChunks.append(contentsOf: newChunks)
            self.saveChunksCache()
            self.ingestionMessage = "Ingested '\(title)': \(stats.entityCount) entities, \(newChunks.count) chunks\(noteSuffix)"
            self.refreshGraph()
            self.autoSave()
            self.startBackgroundEmbeddingIndex()
            if !self.currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.executeQuery()
            }
        } catch {
            self.ingestionMessage = "Ingestion failed: \(error.localizedDescription)"
        }
    }

    /// Undoes a stopped import in the graph, putting back the earlier version if there was one.
    @MainActor
    private func discardImport(docId: String, from engine: KnowledgeGraphEngine) {
        if let kept = loadedDocuments.first(where: { $0.id == docId }) {
            _ = try? engine.ingestDocument(docId: docId, title: kept.title, content: kept.graphText, config: nil)
        } else {
            try? engine.removeDocument(docId: docId)
        }
    }

    /// Reads every document again from its file. Those without one are rebuilt from the saved text.
    @MainActor
    public func reindexAll() {
        guard !isIngesting else { return }
        for doc in loadedDocuments {
            enqueueImport("Re-indexing '\(doc.title)'...") {
                if let path = doc.sourcePath, FileManager.default.fileExists(atPath: path) {
                    await self.importFile(URL(fileURLWithPath: path), runAI: self.useAIExtract, reindexing: true)
                } else {
                    await self.ingestText(
                        docId: doc.id, title: doc.title, content: doc.content, extracted: doc.extracted, sourcePath: doc.sourcePath,
                        reindexing: true)
                    self.warnAboutImport(
                        "'\(doc.title)' was rebuilt from saved text: its file is not known or has moved. Add the file again to fix that.")
                }
            }
        }
    }

    /// Shows one document's part of the graph, or all of it, and puts away any open answer.
    @MainActor
    func showDocument(_ docId: String?) {
        showsMemory = false
        clearChat()
        latestTrace = nil
        selectedNode = nil
        showInspector = false
        selectedDocId = docId
        frameScope()
    }

    /// Shows what Claude has saved, and puts away any open answer.
    @MainActor
    func showMemory() {
        clearChat()
        latestTrace = nil
        selectedNode = nil
        showInspector = false
        showsMemory = true
    }

    /// Read fresh each time: Claude writes this file while the app is open.
    func readMemory() throws -> [MemoryNote] {
        try memoryNotes(in: paths.mcpGraphURL, excluding: Set(loadedDocuments.map(\.id)))
    }

    /// When the shared file last changed. Nil if it is not there.
    var memoryChanged: Date? {
        try? FileManager.default.attributesOfItem(atPath: paths.mcpGraphURL.path)[.modificationDate] as? Date
    }

    /// Shows the chosen document's part of the graph, or all of it.
    @MainActor
    private func frameScope() {
        frame(scopedNodeIDs.map { .nodes(Array($0)) } ?? .everything)
    }

    private nonisolated static func builtEngine(_ documents: [StoredDocument]) -> (KnowledgeGraphEngine, failure: String?) {
        let engine = KnowledgeGraphEngine()
        var failure: String?
        for doc in documents {
            do { _ = try engine.ingestDocument(docId: doc.id, title: doc.title, content: doc.graphText, config: nil) } catch {
                failure = error.localizedDescription
            }
        }
        return (engine, failure)
    }

    /// Rebuilds the graph from the loaded documents off the main thread. The engine is empty
    /// until it is done, and graph.json is left alone so a half-built graph never reaches it.
    @MainActor
    private func rebuildGraph() {
        graphBuild?.cancel()
        engine = KnowledgeGraphEngine()
        isBuildingGraph = true
        graphBuild = Task { @MainActor in
            while !Task.isCancelled {
                let documents = self.loadedDocuments
                let built = await Task.detached(priority: .userInitiated) { Self.builtEngine(documents) }.value
                if Task.isCancelled { return }
                // Something was imported or replaced meanwhile: build again so it is included.
                if documents != self.loadedDocuments { continue }
                self.finishGraph(built)
                return
            }
        }
    }

    @MainActor
    private func finishGraph(_ built: (KnowledgeGraphEngine, failure: String?)) {
        engine = built.0
        isBuildingGraph = false
        graphBuild = nil
        if let failure = built.failure { ingestionMessage = "Failed to load part of the graph: \(failure)" }
        refreshGraph()
        let valid = Set(nodes.map(\.id))
        nodePositions = nodePositions.filter { valid.contains($0.key) }
        exportGraphForMCP()
    }

    @MainActor
    public func removeDocument(docId: String) {
        let remaining = loadedDocuments.filter { $0.id != docId }
        self.pendingStoreRemovals.insert(docId)
        self.loadedDocuments = remaining
        if self.selectedDocId == docId { self.selectedDocId = nil }
        self.selectedNode = nil
        self.latestTrace = nil
        self.documentChunks.removeAll { $0.docId == docId }
        self.saveChunksCache()
        self.rebuildGraph()
        self.startBackgroundEmbeddingIndex()
        self.ingestionMessage = "Removed document."
        self.autoSave()
    }

    @MainActor
    public func clearGraph(includeMCPDocs: Bool = false) {
        self.pendingStoreRemovals.formUnion(loadedDocuments.map(\.id))
        self.graphBuild?.cancel()
        self.graphBuild = nil
        self.isBuildingGraph = false
        self.engine = KnowledgeGraphEngine()
        self.nodes = []
        self.edges = []
        self.graphIndex = GraphIndex()
        self.imports.cancelAll()
        self.isIngesting = false
        self.embeddingIndexTask?.cancel()
        self.loadedDocuments = []
        self.documentChunks = []
        self.saveChunksCache()
        self.nodePositions = [:]
        self.selectedNode = nil
        self.selectedEdge = nil
        self.latestTrace = nil
        self.selectedDocId = nil
        self.showInspector = false
        self.clearChat()
        self.framing = .everything
        self.canvasScale = 1.0
        self.canvasOffset = .zero
        self.lastScale = 1.0
        self.lastPanOffset = .zero
        self.ingestionMessage = includeMCPDocs ? "Cleared graph, including MCP documents." : "Cleared app documents."
        self.autoSave(wipeMCPDocs: includeMCPDocs)
    }

    @MainActor
    public func autoSave(wipeMCPDocs: Bool = false) {
        saveWorkspace(to: autosaveURL)
        exportGraphForMCP(wipeMCPDocs: wipeMCPDocs)
    }

    @MainActor
    public func copyMCPConfig() {
        let fm = FileManager.default
        let bundleDir = Bundle.main.bundleURL
        let candidates = [
            bundleDir.appendingPathComponent("Contents/MacOS/knowledge-mapper").path,
            bundleDir.deletingLastPathComponent().appendingPathComponent("knowledge-mapper").path,
            "/opt/homebrew/bin/knowledge-mapper",
            "/usr/local/bin/knowledge-mapper",
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".cargo/bin/knowledge-mapper").path,
        ]
        let cmdPath = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) ?? "knowledge-mapper"
        let json = """
            {
              "knowledge-mapper": {
                "command": "\(cmdPath)",
                "args": ["--mcp"]
              }
            }
            """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
        self.aiConnectionStatus = "Copied MCP config to clipboard"
    }

    @MainActor
    public func openLogsFolder() {
        let dir = autosaveURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// Merges the app's documents into ~/.knowledge_mapper/graph.json, leaving MCP-only documents alone.
    @MainActor
    public func exportGraphForMCP(wipeMCPDocs: Bool = false, completion: (@MainActor (Bool) -> Void)? = nil) {
        // The finished build writes graph.json itself.
        guard !isBuildingGraph, let json = try? engine.exportJson() else {
            completion?(false)
            return
        }
        let outURL = paths.mcpGraphURL
        let removed = pendingStoreRemovals
        // Other tools cannot tell the model's sentences from the document, so they never see them.
        let documents = loadedDocuments
        // Only touched back on the main actor.
        nonisolated(unsafe) let state = self
        graphExportQueue.async {
            let result = Result {
                var json = json
                if documents.contains(where: { $0.extracted != nil }) {
                    let plain = documents.map { StoredDocument(id: $0.id, title: $0.title, content: $0.content) }
                    json = try Self.builtEngine(plain).0.exportJson()
                }
                try exportGraph(json: json, to: outURL, removedDocIds: Array(removed), wipeMCPDocs: wipeMCPDocs)
            }
            Task { @MainActor in
                var failure: String? = nil
                if case .failure(let error) = result {
                    failure = String(describing: error)
                    print("Warning: graph.json not updated: \(error)")
                }
                if let failure {
                    state.ingestionMessage = "graph.json not updated: \(failure)"
                    state.aiConnectionStatus = "graph.json not updated: \(failure)"
                } else {
                    state.pendingStoreRemovals.subtract(removed)
                }
                completion?(failure == nil)
            }
        }
    }

    /// Waits for queued graph.json writes, so quitting does not drop one.
    public func flushGraphExport() {
        // Quitting mid-build: finish now, or a removal would never reach graph.json.
        MainActor.assumeIsolated {
            guard isBuildingGraph else { return }
            graphBuild?.cancel()
            finishGraph(Self.builtEngine(loadedDocuments))
        }
        cacheQueue.sync {}
        graphExportQueue.sync {}
    }

    @MainActor
    public func loadAutoSave() {
        guard FileManager.default.fileExists(atPath: autosaveURL.path) else { return }
        if loadWorkspace(from: autosaveURL) { return }
        // The next autosave would replace the file that failed to load.
        do {
            let kept = try setAsideUnreadable(autosaveURL)
            self.ingestionMessage = "Your saved library could not be read. It is kept as \(kept.lastPathComponent) in the logs folder."
        } catch {
            self.ingestionMessage = "Your saved library could not be read or moved: \(error.localizedDescription)"
        }
    }

    @MainActor
    public func saveWorkspaceAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "KnowledgeGraph.json"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            saveWorkspace(to: url)
            self.ingestionMessage = "Saved graph to \(url.lastPathComponent)"
        }
    }

    @MainActor
    public func openWorkspace() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            open(workspaceAt: url)
        }
    }

    @MainActor
    func open(workspaceAt url: URL) {
        imports.cancelAll()
        isIngesting = false
        guard loadWorkspace(from: url) else { return }
        if let selected = selectedDocId, !loadedDocuments.contains(where: { $0.id == selected }) { selectedDocId = nil }
        self.ingestionMessage = "Opened \(url.lastPathComponent)"
        autoSave()
    }

    @MainActor
    private func saveWorkspace(to url: URL) {
        let positions = nodePositions.mapValues { StoredPoint(x: Double($0.x), y: Double($0.y)) }
        let payload = SavedWorkspace(documents: loadedDocuments, positions: positions)
        do {
            try payload.write(to: url)
        } catch {
            self.ingestionMessage = "Your library was not saved: \(error.localizedDescription)"
        }
    }

    @MainActor
    private func loadWorkspace(from url: URL) -> Bool {
        var decoded = false
        do {
            let payload = try SavedWorkspace.read(from: url)
            decoded = true
            self.pendingStoreRemovals.formUnion(Set(loadedDocuments.map(\.id)).subtracting(payload.documents.map(\.id)))
            self.loadedDocuments = payload.documents
            self.selectedNode = nil
            self.latestTrace = nil
            self.loadOrRebuildChunksCache(for: payload.documents)
            self.nodePositions = payload.positions.mapValues { CGPoint(x: $0.x, y: $0.y) }
            self.nodes = []
            self.edges = []
            self.graphIndex = GraphIndex()
            self.rebuildGraph()
            self.startBackgroundEmbeddingIndex()
        } catch {
            self.ingestionMessage = "Failed to load workspace: \(error.localizedDescription)"
        }
        // Once decoded, the documents are in memory and safe to save again.
        return decoded
    }

    @MainActor
    func traceMarkdown() -> String {
        let turn = queryTurns(chatMessages).last
        var md = "## Query: \(turn?.question.text ?? currentQuery)\n\n"
        // A deterministic reply is already covered by the trace, unless the thread was reopened without one.
        if let answer = turn?.answer, answer.note?.hasPrefix("Deterministic Graph") != true || latestTrace == nil {
            let heading = answer.note?.hasPrefix("Deterministic Graph") == true ? "Deterministic Answer" : "Local AI Answer"
            md += "### \(heading)\n\(answer.text)\n\n"
        }
        if let trace = latestTrace {
            md += "### Deterministic Answer\n\(trace.answer)\n\n"
            if !trace.matchedTriples.isEmpty {
                md +=
                    "### Triples\n"
                    + trace.matchedTriples.map { "- \($0.source) -> \($0.relation) -> \($0.target)" }.joined(separator: "\n") + "\n\n"
            }
            // The same full sentences the view shows, each once.
            let evidence = passages(trace.tracePath, in: loadedDocuments)
            if !evidence.isEmpty {
                md += "### Evidence\n" + evidence.map { "- [\($0.source)] \($0.text)" }.joined(separator: "\n") + "\n\n"
            }
        }
        if !latestSemanticExcerpts.isEmpty {
            md +=
                "### Source Excerpts\n"
                + latestSemanticExcerpts.map { excerpt in
                    "- [\(excerpt.source)] " + excerpt.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                }.joined(separator: "\n") + "\n"
        }
        return md
    }

    @MainActor
    public func copyTraceAsMarkdown() {
        let md = traceMarkdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        ingestionMessage = "Copied trace to clipboard as Markdown."
    }

    @MainActor
    public func saveChats() {
        let snapshot = self.chatSessions
        let url = self.chatsCacheURL
        // Only touched back on the main actor.
        nonisolated(unsafe) let state = self
        cacheQueue.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            } catch {
                let reason = error.localizedDescription
                Task { @MainActor in state.ingestionMessage = "Your recent searches were not saved: \(reason)" }
            }
        }
    }

    @MainActor
    public func loadChats() {
        guard FileManager.default.fileExists(atPath: chatsCacheURL.path) else { return }
        do {
            let loaded = try JSONDecoder().decode([ChatSession].self, from: Data(contentsOf: chatsCacheURL))
            self.chatSessions = loaded.sorted { $0.updatedAt > $1.updatedAt }
        } catch {
            // The next save would replace the file that failed to load.
            do {
                let kept = try setAsideUnreadable(chatsCacheURL)
                self.ingestionMessage =
                    "Your recent searches could not be read. They are kept as \(kept.lastPathComponent) in the logs folder."
            } catch {
                self.ingestionMessage = "Your recent searches could not be read or moved: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func syncActiveChat(titleHint: String? = nil) {
        let now = Date()
        if let activeId = self.activeChatId,
            let idx = self.chatSessions.firstIndex(where: { $0.id == activeId })
        {
            var session = self.chatSessions.remove(at: idx)
            session.messages = self.chatMessages
            session.updatedAt = now
            self.chatSessions.insert(session, at: 0)
        } else if !self.chatMessages.isEmpty {
            let rawTitle = (titleHint ?? self.chatMessages.first?.text ?? "New Chat").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.count > 42 ? String(rawTitle.prefix(42)) + "..." : rawTitle
            let session = ChatSession(id: UUID(), title: title, createdAt: now, updatedAt: now, messages: self.chatMessages)
            self.activeChatId = session.id
            self.chatSessions.insert(session, at: 0)
        }
        saveChats()
    }

    @MainActor
    public func selectChat(id: UUID) {
        showsMemory = false
        guard let session = self.chatSessions.first(where: { $0.id == id }) else { return }
        self.selectedNode = nil
        self.showInspector = true
        // Already on screen: reloading would only drop what is showing.
        guard session.id != self.activeChatId else { return }
        self.activeChatId = session.id
        self.chatMessages = session.messages
        self.queryError = nil
        self.aiSynthesizedAnswer = session.messages.last(where: { !$0.isUser })?.text
        self.aiAnswerNote = session.messages.last(where: { !$0.isUser })?.note
        if let running = inFlight, running.chatId == id {
            show(running.sources)
        } else {
            show(queryTurns(session.messages).last?.answer?.sources ?? QuerySources())
        }
        frameAnswer()
    }

    @MainActor
    public func deleteChat(id: UUID) {
        self.chatSessions.removeAll { $0.id == id }
        saveChats()
        if self.activeChatId == id {
            closeAnswer()
        }
    }

    @MainActor
    public func deleteAllChats() {
        self.chatSessions = []
        // Queued behind earlier saves, so none of them brings the file back.
        let url = chatsCacheURL
        cacheQueue.async { try? FileManager.default.removeItem(at: url) }
        closeAnswer()
    }

    /// Puts the open answer away, leaving a selected node on screen.
    @MainActor
    private func closeAnswer() {
        clearChat()
        latestTrace = nil
        if selectedNode == nil {
            showInspector = false
            frameScope()
        }
    }

    @MainActor
    public func clearChat() {
        self.activeChatId = nil
        self.chatMessages = []
        self.aiSynthesizedAnswer = nil
        self.aiAnswerNote = nil
        self.latestSemanticExcerpts = []
        self.queryError = nil
        self.latestRetrievalTrace = nil
        self.canTryAnywayQuestion = nil
    }

    /// The sentences around the spans, best first: the model is given only the first few.
    @MainActor
    func evidenceSpans(_ path: [SourceSpanBridge], for question: String) -> [String] {
        bestFirst(passages(path.filter { !isModelText($0) }, in: loadedDocuments), for: question, text: \.text)
            // The form the model is asked to cite in.
            .map { "[\($0.source.replacingOccurrences(of: "· p. ", with: "· p."))] \($0.text)" }
    }

    /// True for a span taken from the model's import sentences.
    @MainActor
    private func isModelText(_ span: SourceSpanBridge) -> Bool {
        loadedDocuments.first { $0.id == span.docId }?.isModelText(start: Int(span.start)) ?? false
    }

    /// The triples the model may be told about: not those resting only on its own earlier sentences.
    @MainActor
    private func documented(_ triples: [MatchedTripleBridge]) -> [MatchedTripleBridge] {
        triples.filter { $0.attributions.isEmpty || !$0.attributions.allSatisfy(isModelText) }
    }

    /// The graph's own answer or, where one says more about the question, a sentence from the documents.
    @MainActor
    private func directAnswer(_ trace: QueryTraceBridge, to question: String) -> String {
        let written = passages(trace.tracePath.filter { !isModelText($0) }, in: loadedDocuments)
        guard let best = bestFirst(written, for: question, text: \.text).first?.text else { return trace.answer }
        let saysMore = sharedWords(best, with: question) > sharedWords(trace.answer, with: question)
        return trace.matchedTriples.isEmpty || saysMore ? best : trace.answer
    }

    /// Records a finding of the running query, showing it if its thread is on screen.
    @MainActor
    private func publish(_ change: (inout QuerySources) -> Void) {
        guard var running = inFlight else { return }
        change(&running.sources)
        inFlight = running
        guard running.chatId == activeChatId else { return }
        latestSemanticExcerpts = running.sources.excerpts
        latestRetrievalTrace = running.sources.retrieval
        canTryAnywayQuestion = running.sources.tryAnyway
    }

    @MainActor
    private func show(_ sources: QuerySources) {
        latestSemanticExcerpts = sources.excerpts
        latestRetrievalTrace = sources.retrieval
        latestTrace = sources.graph?.trace
        canTryAnywayQuestion = sources.tryAnyway
    }

    /// Appends a reply to the chat that asked, even if another one is open now.
    @MainActor
    private func deliver(_ reply: ChatMessage, to chatId: UUID?) {
        var message = reply
        if let running = inFlight, running.chatId == chatId {
            message.sources = running.sources
            inFlight = nil
        }
        if activeChatId == chatId {
            chatMessages.append(message)
            syncActiveChat()
            if selectedNode == nil && framing != .free { frameAnswer() }
        } else if let idx = chatSessions.firstIndex(where: { $0.id == chatId }) {
            chatSessions[idx].messages.append(message)
            chatSessions[idx].updatedAt = Date()
            saveChats()
        }
    }

    @MainActor
    public func executeQuery() {
        let q = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isQuerying else { return }

        // Every search stands alone; nothing carries over from the last one.
        clearChat()
        let activeDocId = self.selectedDocId
        let scopeTitle = activeDocId.flatMap { id in self.loadedDocuments.first(where: { $0.id == id })?.title }
        // Searching for the same thing again replaces the earlier result.
        chatSessions.removeAll { session in
            guard session.messages.filter(\.isUser).count == 1, let first = session.messages.first else { return false }
            return first.scopeTitle == scopeTitle && first.text.caseInsensitiveCompare(q) == .orderedSame
        }

        self.chatMessages.append(ChatMessage(id: UUID(), isUser: true, text: q, note: nil, scopeTitle: scopeTitle))
        self.syncActiveChat(titleHint: q)
        self.currentQuery = ""
        self.isQuerying = true
        self.selectedNode = nil
        self.showInspector = true

        var triples: [String] = []
        var spans: [String] = []
        do {
            let trace = try engine.query(question: q)
            self.latestTrace = trace
            self.frameAnswer()
            triples = documented(trace.matchedTriples).map { "\($0.source) -\($0.relation)-> \($0.target)" }
            spans = evidenceSpans(trace.tracePath, for: q)
            if !useAIExtract {
                let note =
                    trace.tracePath.contains(where: isModelText) ? "Deterministic Graph · includes AI summary" : "Deterministic Graph"
                self.chatMessages.append(
                    ChatMessage(
                        id: UUID(), isUser: false, text: directAnswer(trace, to: q), note: note, scopeTitle: scopeTitle,
                        sources: QuerySources(trace: trace)))
                self.syncActiveChat()
                self.frameAnswer()
            }
        } catch {
            self.latestTrace = nil
            if !useAIExtract {
                self.queryError = error.localizedDescription
                self.chatMessages.append(
                    ChatMessage(
                        id: UUID(), isUser: false, text: "Nothing in your documents matches that.", note: "Deterministic Graph",
                        scopeTitle: scopeTitle))
            }
        }

        if useAIExtract {
            var docs = activeDocId != nil ? self.loadedDocuments.filter { $0.id == activeDocId } : self.loadedDocuments
            var tCopy = triples
            var sCopy =
                activeDocId != nil
                ? evidenceSpans(self.latestTrace?.tracePath.filter { $0.docId == activeDocId } ?? [], for: q)
                : spans
            var versionIds: Set<String> = []
            if activeDocId == nil {
                versionIds = matchVersionedDocuments(question: q, docs: docs)
            }
            if !versionIds.isEmpty {
                docs = docs.filter { versionIds.contains($0.id) }
                tCopy = documented(self.latestTrace?.matchedTriples ?? [])
                    .filter { $0.attributions.contains { versionIds.contains($0.docId) } }
                    .map { "\($0.source) -\($0.relation)-> \($0.target)" }
                sCopy = evidenceSpans(self.latestTrace?.tracePath.filter { versionIds.contains($0.docId) } ?? [], for: q)
            }
            let scopedDocs = docs
            let scopedTriples = tCopy
            let scopedSpans = sCopy
            let versionScoped = !versionIds.isEmpty
            let chatId = self.activeChatId
            self.inFlight = (chatId, QuerySources(trace: self.latestTrace))

            Task.detached(priority: .userInitiated) {
                let (ans, note) = await self.synthesizeAnswerWithLocalStack(
                    question: q, triples: scopedTriples, spans: scopedSpans, docs: scopedDocs, selectedDocId: activeDocId,
                    versionScoped: versionScoped
                )
                await MainActor.run {
                    if self.activeChatId == chatId {
                        self.aiSynthesizedAnswer = ans
                        self.aiAnswerNote = note
                        if ans != nil { self.queryError = nil }
                    }
                    if let ans {
                        self.deliver(ChatMessage(id: UUID(), isUser: false, text: ans, note: note, scopeTitle: scopeTitle), to: chatId)
                    } else if let note {
                        self.deliver(
                            ChatMessage(id: UUID(), isUser: false, text: note, note: "Offline", scopeTitle: scopeTitle), to: chatId)
                    }
                    self.isQuerying = false
                }
            }
            return
        }
        self.isQuerying = false
    }

    private func resolveEmbeddingModel(embedEndpoint: String) async -> String? {
        let custom = await MainActor.run { self.embedModelID.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !custom.isEmpty {
            return custom
        }
        let modelsURLStr = embedEndpoint.replacingOccurrences(of: "/embeddings", with: "/models")
        guard let url = URL(string: modelsURLStr),
            let (data, _) = try? await URLSession.shared.data(from: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = json["data"] as? [[String: Any]],
            let embed = list.first(where: { ($0["id"] as? String)?.lowercased().contains("embed") == true }),
            let id = embed["id"] as? String
        else { return nil }
        return id
    }

    private func fetchEmbedding(text: String, embedURL: URL, model: String) async -> [Double]? {
        let (vec, _) = await fetchEmbeddingWithStatus(text: text, embedURL: embedURL, model: model)
        return vec
    }

    private func fetchEmbeddingWithStatus(text: String, embedURL: URL, model: String) async -> ([Double]?, String) {
        let payload: [String: Any] = ["model": model, "input": text]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return (nil, "encode_error") }
        var req = URLRequest(url: embedURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 10
        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return (nil, "http_\(http.statusCode)")
            }
            guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                let arr = json["data"] as? [[String: Any]],
                let vec = arr.first?["embedding"] as? [Double]
            else { return (nil, "parse_error") }
            return (vec, "ok")
        } catch let err as URLError where err.code == .timedOut {
            return (nil, "timeout")
        } catch {
            return (nil, "error")
        }
    }

    private func appendRetrievalTraceLog(_ trace: RetrievalTrace) {
        guard saveRetrievalTraceLog else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: paths.directory, withIntermediateDirectories: true)
        let logURL = paths.retrievalTraceLogURL
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let jsonData = try? enc.encode(trace),
            var line = String(data: jsonData, encoding: .utf8)
        else { return }
        line += "\n"
        if fm.fileExists(atPath: logURL.path), let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            if let d = line.data(using: .utf8) { fh.write(d) }
            try? fh.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    private struct ChunkCacheEnvelope: Codable {
        let version: Int
        let chunks: [DocumentChunk]
    }

    @MainActor
    private func saveChunksCache() {
        let snapshot = self.documentChunks
        let url = self.chunksCacheURL
        cacheQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let env = ChunkCacheEnvelope(version: 3, chunks: snapshot)
            if let data = try? JSONEncoder().encode(env) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    @MainActor
    private func loadOrRebuildChunksCache(for docs: [StoredDocument]) {
        let fresh = docs.flatMap { buildChunks(docId: $0.id, docTitle: $0.title, content: $0.content) }
        cacheQueue.sync {}
        guard let data = try? Data(contentsOf: chunksCacheURL),
            let env = try? JSONDecoder().decode(ChunkCacheEnvelope.self, from: data),
            env.version == 3
        else {
            self.documentChunks = fresh
            return
        }
        self.documentChunks = reusingEmbeddings(fresh, from: env.chunks)
    }

    private func fetchEmbeddingsBatch(texts: [String], embedURL: URL, model: String) async -> [[Float]]? {
        guard !texts.isEmpty else { return [] }
        let payload: [String: Any] = ["model": model, "input": texts]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            var req = URLRequest(url: embedURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
            req.timeoutInterval = 120
            if let (respData, _) = try? await URLSession.shared.data(for: req),
                let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                let arr = json["data"] as? [[String: Any]],
                arr.count == texts.count
            {
                let sorted = arr.sorted { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }
                let vecs = sorted.compactMap { ($0["embedding"] as? [Double])?.map(Float.init) }
                if vecs.count == texts.count { return vecs }
            }
        }
        // Fallback: single-input requests if server doesn't accept array input
        var singleVecs: [[Float]] = []
        for t in texts {
            guard let v = await fetchEmbedding(text: t, embedURL: embedURL, model: model) else { return nil }
            singleVecs.append(v.map(Float.init))
        }
        return singleVecs
    }

    @MainActor
    private func startBackgroundEmbeddingIndex() {
        embeddingIndexTask?.cancel()
        isIndexing = false
        let pending = documentChunks.filter { $0.embedding == nil }
        guard !pending.isEmpty else { return }
        isIndexing = true

        let embedEndpoint = self.embedEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        embeddingIndexTask = Task.detached(priority: .utility) {
            guard let embedModel = await self.resolveEmbeddingModel(embedEndpoint: embedEndpoint),
                let embedURL = URL(string: embedEndpoint)
            else {
                await MainActor.run {
                    if Task.isCancelled { return }
                    self.isIndexing = false
                    // Without local AI nothing uses the index, so there is nothing to warn about.
                    guard self.useAIExtract else { return }
                    self.ingestionMessage = [self.ingestionMessage, "Semantic search is off. Check the embedding server in Settings."]
                        .compactMap { $0 }.joined(separator: " · ")
                }
                return
            }

            let batchSize = 16
            for (batch, start) in stride(from: 0, to: pending.count, by: batchSize).enumerated() {
                if Task.isCancelled { return }
                let chunks = Array(pending[start..<min(start + batchSize, pending.count)])
                guard let vecs = await self.fetchEmbeddingsBatch(texts: chunks.map(\.text), embedURL: embedURL, model: embedModel) else {
                    await MainActor.run {
                        if Task.isCancelled { return }
                        self.saveChunksCache()
                        self.isIndexing = false
                        self.ingestionMessage =
                            "Indexing stopped at \(start) of \(pending.count) chunks: the embedding server did not answer. It resumes when the server is back."
                    }
                    return
                }
                await MainActor.run {
                    if Task.isCancelled { return }
                    let positions = Dictionary(
                        self.documentChunks.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
                    for (chunk, vec) in zip(chunks, vecs) {
                        if let idx = positions[chunk.id], self.documentChunks[idx].text == chunk.text {
                            self.documentChunks[idx].embedding = vec
                        }
                    }
                    // Save now and then, so quitting does not throw away the work so far.
                    if batch % 20 == 19 { self.saveChunksCache() }
                    self.ingestionMessage = "Indexed \(start + chunks.count)/\(pending.count) chunks for semantic search..."
                }
            }
            await MainActor.run {
                if Task.isCancelled { return }
                self.isIndexing = false
                self.saveChunksCache()
                self.ingestionMessage = "Semantic index ready (\(self.documentChunks.count) chunks)."
            }
        }
    }

    private struct SemanticSearchResult {
        let excerpts: [String]
        let embedStatus: String
        let embedMs: Int
        let chunksEmbedded: Int
        let chunksTotal: Int
        let topScore: Double?
        let topDocs: [RetrievalDocScore]
        let gateThreshold: Double
        let gatePassed: Bool
        let retrievalMs: Int
    }

    private func topSemanticChunks(question: String, docs: [StoredDocument], selectedDocId: String? = nil) async -> [String] {
        let res = await topSemanticChunksWithTrace(question: question, docs: docs, selectedDocId: selectedDocId)
        return res.excerpts
    }

    private func topSemanticChunksWithTrace(
        question: String, docs: [StoredDocument], selectedDocId: String? = nil, priorDocIds: Set<String> = [], bypassGate: Bool = false
    ) async -> SemanticSearchResult {
        let retStart = Date()
        var gateThreshold = relevanceMinScore
        let chunksSnapshot = await MainActor.run { self.documentChunks }
        let baseChunks =
            chunksSnapshot.isEmpty
            ? docs.flatMap { buildChunks(docId: $0.id, docTitle: $0.title, content: $0.content) }
            : chunksSnapshot
        let docIds = Set(selectedDocId.map { [$0] } ?? docs.map(\.id))
        let chunks = baseChunks.filter { docIds.contains($0.docId) }
        let chunksTotal = chunks.count
        let chunksEmbedded = chunks.filter { $0.embedding != nil }.count

        let embedEndpoint = await MainActor.run { self.embedEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !docs.isEmpty,
            let embedModel = await resolveEmbeddingModel(embedEndpoint: embedEndpoint),
            let embedURL = URL(string: embedEndpoint)
        else {
            return SemanticSearchResult(
                excerpts: [], embedStatus: "off", embedMs: 0, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: nil,
                topDocs: [], gateThreshold: gateThreshold, gatePassed: false, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
        }

        let profile = embeddingProfile(for: embedModel)
        gateThreshold = profile.minScore
        let embStart = Date()
        let (qVecOpt, embedStatus) = await fetchEmbeddingWithStatus(
            text: profile.queryPrefix + question, embedURL: embedURL, model: embedModel)
        let embedMs = Int(Date().timeIntervalSince(embStart) * 1000)
        guard let qVec = qVecOpt else {
            return SemanticSearchResult(
                excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal,
                topScore: nil, topDocs: [], gateThreshold: gateThreshold, gatePassed: false,
                retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
        }

        let qVecF = qVec.map(Float.init)
        let stopWords: Set<String> = [
            "the", "and", "for", "are", "but", "not", "you", "all", "can", "had",
            "her", "was", "one", "our", "out", "what", "when", "where", "which",
            "who", "why", "how", "with", "this", "that", "from", "they", "will",
            "would", "there", "their", "have", "has", "been", "being", "each",
            "between", "into", "about", "than", "then", "them", "these", "those",
            "does", "did", "use", "using", "used", "best", "difference", "different",
        ]
        let qWords = question.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 && !stopWords.contains($0) }

        if chunksEmbedded > 0 {
            // Chunks still waiting for the index are embedded now if their words match.
            var vectors = chunks.map(\.embedding)
            if chunksEmbedded < chunksTotal {
                let unindexed = chunks.indices.filter { vectors[$0] == nil }
                    .map { idx -> (Int, Int) in
                        let lower = chunks[idx].text.lowercased()
                        return (idx, qWords.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) })
                    }
                    .filter { $0.1 > 0 }
                    .sorted { $0.1 > $1.1 }
                for (idx, _) in unindexed.prefix(24) {
                    vectors[idx] = await fetchEmbedding(text: chunks[idx].text, embedURL: embedURL, model: embedModel)?.map(Float.init)
                }
            }
            let boosted = boostedDocIds(preferred: priorDocIds, searched: Set(chunks.map(\.docId)))

            var scoredIndices: [(Double, Int)] = []
            scoredIndices.reserveCapacity(chunks.count)
            for (idx, chunk) in chunks.enumerated() {
                guard let vec = vectors[idx] else { continue }
                let lower = chunk.text.lowercased()
                let hits = qWords.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                let priorBoost = boosted.contains(chunk.docId) ? 0.04 : 0.0
                let hybridScore = cosineSimFloat(qVecF, vec) + min(Double(hits) * 0.015, 0.06) + priorBoost
                scoredIndices.append((hybridScore, idx))
            }
            let sortedScored = scoredIndices.sorted { $0.0 > $1.0 }
            var bestByDoc: [String: (String, Double)] = [:]
            for (score, idx) in sortedScored {
                let c = chunks[idx]
                if bestByDoc[c.docId] == nil { bestByDoc[c.docId] = (c.docTitle, score) }
            }

            guard let topScore = sortedScored.first?.0 else {
                return SemanticSearchResult(
                    excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal,
                    topScore: nil, topDocs: [], gateThreshold: gateThreshold, gatePassed: false,
                    retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            let gateInputs = sortedScored.map {
                ScoredChunkInput(index: $0.1, docId: chunks[$0.1].docId, docTitle: chunks[$0.1].docTitle, score: $0.0)
            }
            let gate = evaluateRelevanceGate(scoredChunks: gateInputs, minAbsoluteScore: profile.minScore, priorDocIds: priorDocIds)
            if !gate.passed && !bypassGate {
                let closest = sortedScored.prefix(4).map { SemanticExcerpt(chunks[$0.1]) }
                let topDocs = gate.decisions.prefix(4).map {
                    RetrievalDocScore(docId: $0.docId, docTitle: $0.docTitle, topScore: $0.topScore, keptCount: 0)
                }
                await MainActor.run { self.publish { $0.excerpts = closest } }
                return SemanticSearchResult(
                    excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal,
                    topScore: topScore, topDocs: topDocs, gateThreshold: gateThreshold, gatePassed: false,
                    retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            var picked = Set<Int>()
            let maxTotal = 12
            let absoluteFloor = max(profile.excerptFloor, topScore - 0.08)
            // Contents-like passages give way to other ones; the gate and the floor use the plain score.
            let demoted = demotedPassages(chunks)
            func rank(_ item: (Double, Int)) -> Double { item.0 - (demoted.contains(item.1) ? 0.05 : 0) }
            let ranked = sortedScored.sorted {
                let a = $0.0 >= absoluteFloor
                let b = $1.0 >= absoluteFloor
                return a == b ? rank($0) > rank($1) : a
            }
            if bypassGate {
                for (_, seed) in ranked.prefix(8) { picked.insert(seed) }
            } else if selectedDocId == nil {
                let keptDocs = gate.keptDocIds
                var perDoc: [String: Int] = [:]
                for (score, idx) in ranked where score >= absoluteFloor {
                    let d = chunks[idx].docId
                    guard keptDocs.contains(d) else { continue }
                    if perDoc[d, default: 0] < 4 && picked.count < maxTotal {
                        picked.insert(idx)
                        perDoc[d, default: 0] += 1
                    }
                }
            } else {
                for (score, seed) in ranked.prefix(6) where score >= absoluteFloor && picked.count < maxTotal {
                    picked.insert(seed)
                }
            }
            if picked.isEmpty {
                let topDocs = bestByDoc.sorted { $0.value.1 > $1.value.1 }.prefix(4).map {
                    RetrievalDocScore(docId: $0.key, docTitle: $0.value.0, topScore: $0.value.1, keptCount: 0)
                }
                await MainActor.run { self.publish { $0.excerpts = [] } }
                return SemanticSearchResult(
                    excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal,
                    topScore: topScore, topDocs: topDocs, gateThreshold: gateThreshold, gatePassed: true,
                    retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            for (_, seed) in ranked.prefix(2) {
                for offset in [-1, 1, 2, 3] {
                    let j = seed + offset
                    guard j >= 0, j < chunks.count, chunks[j].docId == chunks[seed].docId else { continue }
                    // A contents page next to real text adds nothing to it.
                    if demoted.contains(j) && !demoted.contains(seed) { continue }
                    if picked.count < maxTotal { picked.insert(j) }
                }
            }
            let selectedChunks = picked.sorted().map { chunks[$0] }
            var keptByDoc: [String: Int] = [:]
            for c in selectedChunks { keptByDoc[c.docId, default: 0] += 1 }
            let topDocs = bestByDoc.sorted { $0.value.1 > $1.value.1 }.prefix(4).map {
                RetrievalDocScore(docId: $0.key, docTitle: $0.value.0, topScore: $0.value.1, keptCount: keptByDoc[$0.key, default: 0])
            }
            let excerpts = selectedChunks.map { SemanticExcerpt($0) }
            await MainActor.run { self.publish { $0.excerpts = excerpts } }
            let formatted = selectedChunks.map(labelled)
            return SemanticSearchResult(
                excerpts: formatted, embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal,
                topScore: topScore, topDocs: topDocs, gateThreshold: gateThreshold, gatePassed: true,
                retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
        }

        // Fallback while background indexing is still running
        var candidates: [(Int, DocumentChunk)] = chunks.map { chunk in
            let lower = chunk.text.lowercased()
            let hits = qWords.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
            return (hits, chunk)
        }
        candidates.sort { $0.0 > $1.0 }
        var scored: [(Double, String)] = []
        for (_, chunk) in candidates.prefix(24) {
            if let cVec = await fetchEmbedding(text: chunk.text, embedURL: embedURL, model: embedModel) {
                scored.append((cosineSim(qVec, cVec), labelled(chunk)))
            }
        }
        let topFallback = scored.sorted { $0.0 > $1.0 }.prefix(8)
        let excerpts = topFallback.enumerated().map { idx, item in
            SemanticExcerpt(id: "fb-\(idx)", docTitle: "Excerpt", page: nil, text: item.1)
        }
        await MainActor.run { self.publish { $0.excerpts = excerpts } }
        let topScore = topFallback.first?.0
        return SemanticSearchResult(
            excerpts: topFallback.map(\.1), embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded,
            chunksTotal: chunksTotal, topScore: topScore, topDocs: [], gateThreshold: gateThreshold, gatePassed: true,
            retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
    }

    private func routeScope(question: String, docs: [StoredDocument]) async -> String? {
        let (docId, _, _) = await routeScopeWithStatus(question: question, docs: docs)
        return docId
    }

    private func routeScopeWithStatus(question: String, docs: [StoredDocument]) async -> (String?, String, Int) {
        let endpoint = await MainActor.run { self.routerEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !endpoint.isEmpty, let url = URL(string: endpoint), !docs.isEmpty else { return (nil, "off", 0) }
        let start = Date()
        let modelId = await resolveOpenAIModel(baseEndpoint: endpoint)
        let titles = docs.map { "\($0.title) (id: \($0.id))" }.joined(separator: "\n")
        let body: [String: Any] = [
            "model": modelId,
            "messages": [
                [
                    "role": "system",
                    "content":
                        "Pick the single document the user's question is about. Reply with JSON only: {\"scope\": \"<document id or title>\"} or {\"scope\": null} if no document clearly applies.",
                ],
                ["role": "user", "content": "Documents:\n\(titles)\n\nQuestion: \(question)"],
            ],
            "max_tokens": 40, "temperature": 0,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return (nil, "encode_error", 0) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 3
        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return (nil, "http_\(http.statusCode)", ms)
            }
            guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]],
                let content = (choices.first?["message"] as? [String: Any])?["content"] as? String,
                let startIdx = content.firstIndex(of: "{"), let endIdx = content.lastIndex(of: "}"),
                let parsed = try? JSONSerialization.jsonObject(with: Data(content[startIdx...endIdx].utf8)) as? [String: Any],
                let scope = parsed["scope"] as? String
            else { return (nil, "null", ms) }
            let needle = scope.lowercased()
            let matched = docs.first { $0.id.lowercased() == needle || $0.title.lowercased() == needle }?.id
            return (matched, matched != nil ? "ok" : "unmatched", ms)
        } catch let err as URLError where err.code == .timedOut {
            return (nil, "timeout", Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return (nil, "error", Int(Date().timeIntervalSince(start) * 1000))
        }
    }

    private func synthesizeAnswerWithLocalStack(
        question: String, triples: [String], spans: [String], docs: [StoredDocument], selectedDocId: String? = nil,
        bypassGate: Bool = false, versionScoped: Bool = false
    ) async -> (String?, String?) {
        await MainActor.run { self.publish { $0.tryAnyway = nil } }
        let endpoint = await MainActor.run { self.aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = URL(string: endpoint) else { return (nil, "The chat endpoint in AI Settings is not a valid URL.") }

        var contextParts: [String] = []
        var usedSemanticFallback = false
        var routerStatus = selectedDocId != nil ? "manual_scope" : "off"
        var routerScopeTitle: String? = nil
        var routerMs = 0
        var searchResult = SemanticSearchResult(
            excerpts: [], embedStatus: "off", embedMs: 0, chunksEmbedded: 0, chunksTotal: 0, topScore: nil, topDocs: [],
            gateThreshold: relevanceMinScore, gatePassed: false, retrievalMs: 0)

        if !docs.isEmpty {
            var priorIds = selectedDocId == nil ? matchDocumentTitles(question: question, docs: docs) : []
            if versionScoped {
                routerStatus = "version_match"
                routerScopeTitle = docs.map(\.title).joined(separator: ", ")
            } else if selectedDocId == nil && priorIds.isEmpty {
                let (rId, rStat, rMs) = await routeScopeWithStatus(question: question, docs: docs)
                routerStatus = rStat
                routerMs = rMs
                if let rId {
                    priorIds.insert(rId)
                    routerScopeTitle = docs.first(where: { $0.id == rId })?.title
                }
            } else if !priorIds.isEmpty {
                routerStatus = "title_match"
                routerScopeTitle = docs.filter { priorIds.contains($0.id) }.map(\.title).joined(separator: ", ")
            }
            searchResult = await topSemanticChunksWithTrace(
                question: question, docs: docs, selectedDocId: selectedDocId, priorDocIds: priorIds, bypassGate: bypassGate)
            if !searchResult.excerpts.isEmpty {
                usedSemanticFallback = true
                let grounded = groundedTriples(triples, in: searchResult.excerpts.joined(separator: "\n"))
                if selectedDocId == nil && !grounded.isEmpty {
                    contextParts.append("Graph Triples:\n" + grounded.prefix(12).joined(separator: "\n"))
                }
                contextParts.append("Semantic Excerpts:\n" + searchResult.excerpts.joined(separator: "\n---\n"))
            } else {
                if selectedDocId == nil && !triples.isEmpty {
                    contextParts.append("Graph Triples:\n" + triples.prefix(12).joined(separator: "\n"))
                }
                if !spans.isEmpty { contextParts.append("Evidence Spans:\n" + spans.prefix(6).joined(separator: "\n")) }
            }
        }

        func recordTrace(llmMs: Int) async {
            let trace = RetrievalTrace(
                timestamp: ISO8601DateFormatter().string(from: Date()),
                question: question,
                embedStatus: searchResult.embedStatus,
                embedMs: searchResult.embedMs,
                chunksEmbedded: searchResult.chunksEmbedded,
                chunksTotal: searchResult.chunksTotal,
                routerStatus: routerStatus,
                routerScope: routerScopeTitle,
                routerMs: routerMs,
                gateThreshold: searchResult.gateThreshold,
                gatePassed: searchResult.gatePassed,
                topScore: searchResult.topScore,
                topDocs: searchResult.topDocs,
                excerptsKept: searchResult.excerpts.count,
                retrievalMs: searchResult.retrievalMs,
                llmMs: llmMs
            )
            await MainActor.run {
                self.publish { $0.retrieval = trace }
                self.appendRetrievalTraceLog(trace)
            }
        }

        if !docs.isEmpty && searchResult.embedStatus == "ok" && !searchResult.gatePassed && !bypassGate {
            await recordTrace(llmMs: 0)
            let scoreStr = searchResult.topScore.map { String(format: "%.3f", $0) } ?? "n/a"
            await MainActor.run { self.publish { $0.tryAnyway = question } }
            return (
                "Your loaded library does not appear to cover this question (best match: \(scoreStr)). Closest passages are shown below.",
                "Gate blocked · 0 LLM tokens"
            )
        }

        if contextParts.isEmpty {
            await recordTrace(llmMs: 0)
            return (
                "Not enough context in your loaded documents to answer that. Try adding a document that covers it.",
                "No matching graph or document context"
            )
        }

        let modelId = await resolveOpenAIModel(baseEndpoint: endpoint)
        let msgs: [[String: String]] = [
            [
                "role": "system",
                "content":
                    "Answer the user's question concisely using ONLY the provided context. The excerpts may come from several documents; cite each claim with the source label exactly as it appears in the context, e.g. [Document Title · p.12] or [Document Title · line 40]. A line number is not a page number. Never attribute a claim to a document unless its excerpt supports it. If the excerpts do not address the question, reply that the loaded library does not cover it, and do not guess. If sources differ, state which document says what.",
            ], ["role": "user", "content": "Context:\n\(contextParts.joined(separator: "\n\n"))\n\nQuestion: \(question)"],
        ]

        let body: [String: Any] = [
            "model": modelId, "messages": msgs, "max_tokens": 1000, "temperature": 0.2,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            await recordTrace(llmMs: 0)
            return (nil, "The question could not be sent to the AI server.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120

        let started = Date()
        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            let elapsed = max(Date().timeIntervalSince(started), 0.01)
            let llmMs = Int(elapsed * 1000)
            await recordTrace(llmMs: llmMs)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                let detail = String(decoding: respData.prefix(200), as: UTF8.self)
                return (nil, "The AI server returned an error (HTTP \(http.statusCode)). \(detail)")
            }
            if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]],
                let msg = choices.first?["message"] as? [String: Any],
                let content = msg["content"] as? String
            {
                var note = usedSemanticFallback ? "Graph + Embedder + AI" : "Graph + AI"
                if let docId = selectedDocId, let title = docs.first(where: { $0.id == docId })?.title {
                    note += " · Scoped: \(title)"
                }
                if let usage = json["usage"] as? [String: Any],
                    let toks = usage["completion_tokens"] as? Int, toks > 0
                {
                    note += String(format: " (%d tok @ %.1f tok/s)", toks, Double(toks) / elapsed)
                }
                let given = contextParts.joined(separator: "\n")
                let checked = checkedCitations(
                    content.trimmingCharacters(in: .whitespacesAndNewlines), given: given, titles: docs.map(\.title))
                if checked.removed > 0 {
                    note += " · \(checked.removed) unmatched or repeated citations removed"
                }
                return (checked.text, note)
            }
        } catch {
            await recordTrace(llmMs: Int(Date().timeIntervalSince(started) * 1000))
            return (nil, "Local AI offline — showing deterministic trace only")
        }
        return (nil, "The AI server sent a reply the app could not read.")
    }

    @MainActor
    public func tryAnywayWithLocalAI() {
        guard let q = canTryAnywayQuestion else { return }
        canTryAnywayQuestion = nil
        isQuerying = true
        let allDocs = self.loadedDocuments
        let activeDocId = self.selectedDocId
        let scopeTitle = activeDocId.flatMap { id in allDocs.first(where: { $0.id == id })?.title }
        let versionIds = activeDocId == nil ? matchVersionedDocuments(question: q, docs: allDocs) : []
        let docs = versionIds.isEmpty ? allDocs : allDocs.filter { versionIds.contains($0.id) }
        let chatId = activeChatId
        var sources = QuerySources()
        sources.graph = queryTurns(chatMessages).last?.answer?.sources?.graph
        inFlight = (chatId, sources)
        Task.detached(priority: .userInitiated) {
            let (ans, note) = await self.synthesizeAnswerWithLocalStack(
                question: q, triples: [], spans: [], docs: docs, selectedDocId: activeDocId, bypassGate: true,
                versionScoped: !versionIds.isEmpty
            )
            await MainActor.run {
                self.isQuerying = false
                if self.activeChatId == chatId {
                    self.aiSynthesizedAnswer = ans
                    self.aiAnswerNote = note
                }
                if let text = ans ?? note {
                    self.deliver(
                        ChatMessage(id: UUID(), isUser: false, text: text, note: ans == nil ? "Offline" : note, scopeTitle: scopeTitle),
                        to: chatId)
                }
            }
        }
    }

    /// Back to the bare graph, ready to type.
    @MainActor
    public func startNewQuery() {
        showsMemory = false
        clearChat()
        latestTrace = nil
        selectedNode = nil
        showInspector = false
        currentQuery = ""
        frameScope()
        searchFocusRequests += 1
    }

    struct Connection: Identifiable {
        let node: NodeBridge
        let relations: String
        var id: String { node.id }
    }

    /// The node's direct neighbours, best-connected first.
    @MainActor
    func connections(of id: String) -> [Connection] {
        let neighbours = graphIndex.neighbours[id] ?? []
        guard !neighbours.isEmpty else { return [] }
        var relations: [String: [String]] = [:]
        for edge in edges where edge.from == id || edge.to == id {
            let other = edge.from == id ? edge.to : edge.from
            let relation = readableRelation(edge.relation)
            var name = edge.from == id ? "\(relation) →" : "← \(relation)"
            // A link only the model's own sentences support.
            if !edge.attributions.isEmpty && edge.attributions.allSatisfy(isModelText) { name += " (AI)" }
            if !relations[other, default: []].contains(name) { relations[other, default: []].append(name) }
        }
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return neighbours.compactMap { other in
            byID[other].map { Connection(node: $0, relations: relations[other]?.joined(separator: ", ") ?? "") }
        }
    }

    /// Every sentence about the node: those that name it and those its connections come from.
    @MainActor
    func mentions(of node: NodeBridge) -> [Passage] {
        let linked = edges.filter { $0.from == node.id || $0.to == node.id }.flatMap(\.attributions)
        return passages(node.attributions + linked, in: loadedDocuments)
    }

    /// Selects a node and keeps it and its neighbours in view until the user moves the canvas.
    @MainActor
    func jump(to node: NodeBridge) {
        selectedNode = node
        showInspector = true
        frame(.nodes([node.id] + (graphIndex.neighbours[node.id] ?? [])))
    }

    /// Back to the open answer, or to the bare graph when there is none.
    @MainActor
    func deselectNode() {
        selectedNode = nil
        if chatMessages.isEmpty {
            showInspector = false
            // Unless the user has moved the view since, go back to the wider one.
            if framing != .free { frameScope() }
        } else {
            frameAnswer()
        }
    }

    /// Shows what the open answer rests on. With nothing to show, the view stays put.
    @MainActor
    private func frameAnswer() {
        guard !answerNodeIDs.isEmpty else { return }
        frame(.nodes(answerNodeIDs))
    }

    @MainActor
    func frame(_ target: CanvasFraming) {
        framing = target
        reframe()
    }

    /// Run again whenever the layout or the canvas size changes, as when the details pane opens.
    @MainActor
    func reframe() {
        let placed = nodePositions
        let size = canvasSize
        let points: [CGPoint]
        switch framing {
        case .everything: points = Array(nodePositions.values)
        case .nodes(let ids): points = ids.compactMap { nodePositions[$0] }
        case .free: return
        }
        guard let view = CognitiveMediatorLogic.framing(points, in: canvasSize, current: canvasScale) else { return }
        withMotion {
            canvasScale = view.scale
            canvasOffset = view.offset
        }
        lastScale = view.scale
        lastPanOffset = view.offset
        // Publishing the view can make the canvas place more dots, or resize, before the lines above
        // finish; they then overwrite the newer view with this older one.
        if nodePositions != placed || canvasSize != size { reframe() }
    }

    private func autoDetectLocalAIIfNeeded() {
        let defaults = UserDefaults.standard
        guard
            shouldAutoDetectEndpoints(
                savedChat: defaults.string(forKey: "cm_ai_endpoint") ?? ProcessInfo.processInfo.environment["CM_AI_URL"],
                savedEmbed: defaults.string(forKey: "cm_embed_endpoint") ?? ProcessInfo.processInfo.environment["CM_EMBED_URL"]
            )
        else { return }
        let currentCheck = modelsCheckURL()
        Task.detached(priority: .utility) {
            if let url = currentCheck, await self.isEndpointReachable(url) {
                return
            }
            let candidates = [
                ("MLX", "http://127.0.0.1:8080/v1"),
                ("Ollama", "http://127.0.0.1:11434/v1"),
                ("LM Studio", "http://127.0.0.1:1234/v1"),
                ("llama.cpp", "http://127.0.0.1:8082/v1"),
            ]
            for (name, base) in candidates {
                guard let modelsURL = URL(string: "\(base)/models") else { continue }
                if await self.isEndpointReachable(modelsURL) {
                    await MainActor.run {
                        self.aiEndpointURL = "\(base)/chat/completions"
                        self.embedEndpointURL = "\(base)/embeddings"
                        self.aiConnectionStatus = "Connected (auto-detected \(name))"
                    }
                    return
                }
            }
        }
    }

    private func modelsCheckURL() -> URL? {
        let t = aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix("/chat/completions") { return URL(string: String(t.dropLast(17)) + "/models") }
        if t.hasSuffix("/v1") { return URL(string: t + "/models") }
        return URL(string: t)
    }

    private func isEndpointReachable(_ url: URL) async -> Bool {
        var req = URLRequest(url: url, timeoutInterval: 1.5)
        req.httpMethod = "GET"
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// Asks both servers for their model list. A listing does not count as use, so idle servers still stop.
    @MainActor
    public func refreshServerStatus() async {
        let chat = aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let embed = embedEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        chatHealth = await health(of: chat.replacingOccurrences(of: "/chat/completions", with: "/models"), needsEmbedder: false)
        embedHealth = await health(of: embed.replacingOccurrences(of: "/embeddings", with: "/models"), needsEmbedder: true)
        if embedHealth == .ready && !isIndexing && !isIngesting && documentChunks.contains(where: { $0.embedding == nil }) {
            startBackgroundEmbeddingIndex()
        }
    }

    @MainActor
    private func health(of modelsURL: String, needsEmbedder: Bool) async -> ServerHealth {
        guard let url = URL(string: modelsURL) else { return .offline }
        let reply = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 2))
        return serverHealth(
            status: (reply?.1 as? HTTPURLResponse)?.statusCode, body: reply?.0,
            needsEmbedder: needsEmbedder, chosenModel: needsEmbedder ? embedModelID : "")
    }
}

/// Animates a change, unless the user has asked macOS for less motion.
@MainActor
func withMotion(_ change: () -> Void) {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        change()
    } else {
        withAnimation(.smooth(duration: 0.45), change)
    }
}
