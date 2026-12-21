import AppKit
import PDFKit
import Foundation
import Combine
import UniformTypeIdentifiers
import CognitiveMediatorCore

public struct StoredDocument: Codable, Identifiable {
    public let id: String
    public let title: String
    public let content: String
}

public struct DocumentChunk: Codable, Identifiable {
    public let id: String
    public let docId: String
    public let docTitle: String
    public let page: Int?
    public let text: String
    public var embedding: [Float]?
}

public struct SemanticExcerpt: Identifiable {
    public let id: String
    public let docTitle: String
    public let page: Int?
    public let text: String
}

public struct ChatMessage: Codable, Identifiable {
    public let id: UUID
    public let isUser: Bool
    public let text: String
    public let note: String?
    public let scopeTitle: String?
}

public struct ChatSession: Codable, Identifiable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var updatedAt: Date
    public var messages: [ChatMessage]
}

public struct StoredPoint: Codable {
    public let x: Double
    public let y: Double
}

public struct SavedWorkspace: Codable {
    public let documents: [StoredDocument]
    public let positions: [String: StoredPoint]
}

public struct RetrievalDocScore: Codable, Identifiable {
    public var id: String { docId }
    public let docId: String
    public let docTitle: String
    public let topScore: Double
    public let keptCount: Int
}

public struct RetrievalTrace: Codable {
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

public final class AppState: ObservableObject {
    public private(set) var engine: KnowledgeGraphEngine

    @Published public var nodes: [NodeBridge] = []
    @Published public var edges: [EdgeBridge] = []
    @Published public var loadedDocuments: [StoredDocument] = []
    @Published public var selectedNode: NodeBridge? = nil
    @Published public var selectedEdge: EdgeBridge? = nil
    @Published public var showInspector: Bool = true

    @Published public var currentQuery: String = ""
    @Published public var latestTrace: QueryTraceBridge? = nil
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
    @Published public var chatMessages: [ChatMessage] = []
    @Published public var chatSessions: [ChatSession] = []
    @Published public var activeChatId: UUID? = nil
    @Published public var showTraceDetails: Bool = false

    @Published public var ingestedTitle: String = ""
    @Published public var ingestedContent: String = ""
    @Published public var isIngesting: Bool = false
    @Published public var useAIExtract: Bool = false
    @Published public var ingestionMessage: String? = nil

    @Published public var documentsCount: UInt64 = 0
    @Published public var nodesCount: UInt64 = 0
    @Published public var edgesCount: UInt64 = 0

    // UI View State
    @Published public var canvasScale: CGFloat = 1.0
    @Published public var canvasOffset: CGSize = .zero
    @Published public var nodePositions: [String: CGPoint] = [:]
    @Published public var selectedTab: AppTab = .graph
    @Published public var showSettings: Bool = false
    @Published public var appearanceMode: String = UserDefaults.standard.string(forKey: "cm_appearance") ?? "auto" {
        didSet { UserDefaults.standard.set(appearanceMode, forKey: "cm_appearance") }
    }
    @Published public var accentTheme: String = UserDefaults.standard.string(forKey: "cm_accent_theme") ?? "blue" {
        didSet { UserDefaults.standard.set(accentTheme, forKey: "cm_accent_theme") }
    }
    @Published public var aiConnectionStatus: String = ""
    @Published public var aiEndpointURL: String = UserDefaults.standard.string(forKey: "cm_ai_endpoint")
        ?? ProcessInfo.processInfo.environment["CM_AI_URL"]
        ?? "http://127.0.0.1:8080/v1/chat/completions" {
        didSet { UserDefaults.standard.set(aiEndpointURL, forKey: "cm_ai_endpoint") }
    }
    @Published public var aiModelID: String = UserDefaults.standard.string(forKey: "cm_ai_model")
        ?? ProcessInfo.processInfo.environment["CM_AI_MODEL"]
        ?? "" {
        didSet { UserDefaults.standard.set(aiModelID, forKey: "cm_ai_model") }
    }
    @Published public var routerEndpointURL: String = UserDefaults.standard.string(forKey: "cm_router_endpoint") ?? ""
    {
        didSet { UserDefaults.standard.set(routerEndpointURL, forKey: "cm_router_endpoint") }
    }

    @Published public var embedEndpointURL: String = UserDefaults.standard.string(forKey: "cm_embed_endpoint")
        ?? ProcessInfo.processInfo.environment["CM_EMBED_URL"]
        ?? "http://127.0.0.1:8080/v1/embeddings" {
        didSet { UserDefaults.standard.set(embedEndpointURL, forKey: "cm_embed_endpoint") }
    }
    @Published public var embedModelID: String = UserDefaults.standard.string(forKey: "cm_embed_model")
        ?? ProcessInfo.processInfo.environment["CM_EMBED_MODEL"]
        ?? "" {
        didSet { UserDefaults.standard.set(embedModelID, forKey: "cm_embed_model") }
    }
    @Published public var nodeFilter: String = ""
    @Published public var selectedDocId: String? = nil

    public var lastPanOffset: CGSize = .zero
    public var lastScale: CGFloat = 1.0
    public var dragStartPositions: [String: CGPoint] = [:]
    public var canvasSize: CGSize = CGSize(width: 800, height: 600)
    public var isHoveringCanvas: Bool = false
    public var isDraggingNode: Bool = false
    public var scrollMonitor: Any? = nil
    public var panMonitor: Any? = nil
    public var panDragOrigin: CGPoint? = nil
    @Published public var manageServerLifecycle: Bool = UserDefaults.standard.bool(forKey: "cm_manage_server") {
        didSet { UserDefaults.standard.set(manageServerLifecycle, forKey: "cm_manage_server") }
    }
    @Published public var serverStartCommand: String = UserDefaults.standard.string(forKey: "cm_server_start_cmd") ?? "" {
        didSet { UserDefaults.standard.set(serverStartCommand, forKey: "cm_server_start_cmd") }
    }
    @Published public var serverStopCommand: String = UserDefaults.standard.string(forKey: "cm_server_stop_cmd") ?? "" {
        didSet { UserDefaults.standard.set(serverStopCommand, forKey: "cm_server_stop_cmd") }
    }
    public var didStartManagedServer: Bool = false
    private var ingestionTask: Task<Void, Never>? = nil
    private var embeddingIndexTask: Task<Void, Never>? = nil
    private var documentChunks: [DocumentChunk] = []
    /// Documents the app dropped that must still be removed from the shared graph.json.
    private var pendingStoreRemovals: Set<String> = []
    /// Serial, so graph.json writes land in the order they were requested.
    private let graphExportQueue = DispatchQueue(label: "cm.graph-export", qos: .utility)

    private var autosaveURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("CognitiveMediator", isDirectory: true).appendingPathComponent("autosave.json")
    }

    private var chunksCacheURL: URL {
        autosaveURL.deletingLastPathComponent().appendingPathComponent("chunks.json")
    }

    private var chatsCacheURL: URL {
        autosaveURL.deletingLastPathComponent().appendingPathComponent("chats.json")
    }

    public init() {
        self.engine = KnowledgeGraphEngine()
        DispatchQueue.main.async {
            self.loadAutoSave()
            self.loadChats()
            self.startManagedServerIfNeeded()
            self.autoDetectLocalAIIfNeeded()
        }
    }

    @MainActor
    public func refreshGraph() {
        do {
            self.nodes = try engine.getNodes()
            self.edges = try engine.getEdges()
            let counts = try engine.summaryCounts()
            if counts.count >= 3 {
                self.documentsCount = counts[0]
                self.nodesCount = counts[1]
                self.edgesCount = counts[2]
            }
        } catch {
            print("Failed to refresh graph: \(error)")
        }
    }

    @MainActor
    public func cancelIngestion() {
        ingestionTask?.cancel()
        ingestionTask = nil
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

        if useAIExtract {
            self.ingestionTask?.cancel()
            self.isIngesting = true
            self.ingestionMessage = "Extracting entities via local AI..."
            self.ingestionTask = Task {
                let (extracted, tokPerSec) = await self.extractTriplesWithMLX(text: String(content.prefix(6000)))
                if Task.isCancelled { return }
                await MainActor.run {
                    let finalContent = extracted.map { $0 + "\n\n" + content } ?? content
                    let suffix = tokPerSec != nil ? " (\(tokPerSec!))" : (extracted == nil ? " (local AI offline; used standard parser)" : "")
                    self.ingestText(docId: docId, title: finalTitle, content: finalContent, noteSuffix: suffix)
                }
            }
        } else {
            ingestText(docId: docId, title: finalTitle, content: content)
        }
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
                   let list = json["data"] as? [[String: Any]] {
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
                   let first = list.first?["id"] as? String {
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
           let id = first["id"] as? String {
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
                    "content": "Extract key entities and relationships from the text as short, clear Subject-Verb-Object sentences, one per line (e.g., 'Alice created ProjectX.'). Output ONLY the sentences."
                ],
                ["role": "user", "content": text]
            ],
            "max_tokens": 700,
            "temperature": 0.1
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
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var speedNote: String? = nil
                if let usage = json["usage"] as? [String: Any],
                   let toks = usage["completion_tokens"] as? Int, toks > 0 {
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

    private func stripTOCLines(_ pageText: String) -> String? {
        let lines = pageText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        var tocLike = 0
        var kept: [String] = []
        for line in lines {
            let hasDotLeader = line.contains("...") || line.contains("…")
            let parts = line.split(separator: " ")
            let endsWithPageNum = parts.count >= 2 && parts.last!.allSatisfy(\.isNumber)
            if hasDotLeader || endsWithPageNum {
                tocLike += 1
            } else {
                kept.append(line)
            }
        }
        // Skip page if most lines look like a Table of Contents
        if Double(tocLike) / Double(lines.count) > 0.45 {
            return nil
        }
        return kept.isEmpty ? nil : kept.joined(separator: "\n")
    }

    @MainActor
    public func ingestFile(url: URL) {
        self.ingestionTask?.cancel()
        self.isIngesting = true
        self.ingestionMessage = "Reading \(url.lastPathComponent)..."
        self.selectedTab = .graph
        let runAI = self.useAIExtract

        self.ingestionTask = Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let rawText: String
                var pageCountNote = ""
                if url.pathExtension.lowercased() == "pdf", let pdf = PDFDocument(url: url) {
                    let totalPages = pdf.pageCount
                    var pages: [String] = []
                    for idx in 0..<totalPages {
                        if Task.isCancelled { return }
                        if idx % 100 == 0 && totalPages > 100 {
                            await MainActor.run {
                                self.ingestionMessage = "Reading \(url.lastPathComponent) (page \(idx + 1)/\(totalPages))..."
                            }
                        }
                        if let rawPage = pdf.page(at: idx)?.string {
                            let cleanPage = self.stripTOCLines(rawPage) ?? rawPage.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleanPage.isEmpty {
                                pages.append("[Page \(idx + 1)]\n\(cleanPage)")
                            }
                        }
                    }
                    rawText = pages.joined(separator: "\n\n")
                    pageCountNote = " (\(totalPages) pages)"
                } else {
                    rawText = try String(contentsOf: url, encoding: .utf8)
                }

                let title = url.deletingPathExtension().lastPathComponent
                let docId = "file-\(url.lastPathComponent)"
                var finalContent = rawText
                var suffix = pageCountNote

                if runAI && !Task.isCancelled {
                    await MainActor.run {
                        self.ingestionMessage = "Extracting entities from '\(title)' via local AI..."
                    }
                    let (extracted, tokPerSec) = await self.extractTriplesWithMLX(text: String(rawText.prefix(6000)))
                    if Task.isCancelled { return }
                    if let extracted = extracted {
                        finalContent = extracted + "\n\n" + rawText
                        if let rate = tokPerSec { suffix += " (\(rate))" }
                    } else {
                        suffix += " (local AI offline; used standard parser)"
                    }
                }

                let contentToIngest = finalContent
                let noteSuffix = suffix
                await MainActor.run {
                    self.ingestedTitle = title
                    // Keep SwiftUI preview bounded so 700-page PDFs never freeze the text editor
                    self.ingestedContent = contentToIngest.count > 20_000
                        ? String(contentToIngest.prefix(20_000)) + "\n\n[Preview truncated — full document indexed for search]"
                        : contentToIngest
                    self.ingestText(docId: docId, title: title, content: contentToIngest, noteSuffix: noteSuffix)
                }
            } catch {
                await MainActor.run {
                    self.isIngesting = false
                    self.ingestionMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    @MainActor
    private func ingestText(docId: String, title: String, content: String, noteSuffix: String = "") {
        self.isIngesting = true
        let eng = self.engine
        self.ingestionTask?.cancel()
        self.ingestionTask = Task.detached(priority: .userInitiated) {
            do {
                // Keep Rust visual graph responsive on 700+ page manuals; full text is still chunked & indexed below
                let graphContent = content.count > 150_000 ? String(content.prefix(150_000)) : content
                let stats = try eng.ingestDocument(
                    docId: docId,
                    title: title,
                    content: graphContent,
                    config: nil
                )
                let newChunks = self.buildChunks(docId: docId, docTitle: title, content: content)
                await MainActor.run {
                    self.isIngesting = false
                    if let idx = self.loadedDocuments.firstIndex(where: { $0.id == docId }) {
                        self.loadedDocuments[idx] = StoredDocument(id: docId, title: title, content: content)
                    } else {
                        self.loadedDocuments.append(StoredDocument(id: docId, title: title, content: content))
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
                }
            } catch {
                await MainActor.run {
                    self.isIngesting = false
                    self.ingestionMessage = "Ingestion failed: \(error.localizedDescription)"
                }
            }
        }
    }

    @MainActor
    public func selectDocument(docId: String) {
        self.selectedNode = nil
        self.selectedDocId = (self.selectedDocId == docId) ? nil : docId
    }

    @MainActor
    public func removeDocument(docId: String) {
        let remaining = loadedDocuments.filter { $0.id != docId }
        let savedPositions = nodePositions
        self.pendingStoreRemovals.insert(docId)
        self.engine = KnowledgeGraphEngine()
        self.loadedDocuments = remaining
        if self.selectedDocId == docId { self.selectedDocId = nil }
        self.selectedNode = nil
        self.latestTrace = nil
        for doc in remaining {
            let graphContent = doc.content.count > 150_000 ? String(doc.content.prefix(150_000)) : doc.content
            _ = try? engine.ingestDocument(docId: doc.id, title: doc.title, content: graphContent, config: nil)
        }
        self.documentChunks.removeAll { $0.docId == docId }
        self.saveChunksCache()
        self.refreshGraph()
        let validIds = Set(self.nodes.map(\.id))
        self.nodePositions = savedPositions.filter { validIds.contains($0.key) }
        self.ingestionMessage = "Removed document."
        self.autoSave()
    }

    @MainActor
    public func clearGraph(includeMCPDocs: Bool = false) {
        self.pendingStoreRemovals.formUnion(loadedDocuments.map(\.id))
        self.engine = KnowledgeGraphEngine()
        self.nodes = []
        self.edges = []
        self.embeddingIndexTask?.cancel()
        self.loadedDocuments = []
        self.documentChunks = []
        self.saveChunksCache()
        self.nodePositions = [:]
        self.selectedNode = nil
        self.selectedEdge = nil
        self.latestTrace = nil
        self.queryError = nil
        self.aiSynthesizedAnswer = nil
        self.aiAnswerNote = nil
        self.latestSemanticExcerpts = []
        self.chatMessages = []
        self.documentsCount = 0
        self.nodesCount = 0
        self.edgesCount = 0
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
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".cargo/bin/knowledge-mapper").path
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
        guard let json = try? engine.exportJson() else {
            completion?(false)
            return
        }
        let outURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".knowledge_mapper/graph.json")
        let removed = pendingStoreRemovals
        // Only touched back on the main actor.
        nonisolated(unsafe) let state = self
        graphExportQueue.async {
            let result = Result {
                try mergeGraphIntoStore(appGraphJson: json, storePath: outURL.path, removedDocIds: Array(removed), wipeUnmanaged: wipeMCPDocs)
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
        graphExportQueue.sync {}
    }

    @MainActor
    public func loadAutoSave() {
        guard FileManager.default.fileExists(atPath: autosaveURL.path) else { return }
        loadWorkspace(from: autosaveURL)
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
            loadWorkspace(from: url)
            self.ingestionMessage = "Opened \(url.lastPathComponent)"
        }
    }

    @MainActor
    private func saveWorkspace(to url: URL) {
        let positions = nodePositions.mapValues { StoredPoint(x: Double($0.x), y: Double($0.y)) }
        let payload = SavedWorkspace(documents: loadedDocuments, positions: positions)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(payload)
            try data.write(to: url, options: .atomic)
        } catch {
            print("Failed to save workspace: \(error)")
        }
    }

    @MainActor
    private func loadWorkspace(from url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let payload = try JSONDecoder().decode(SavedWorkspace.self, from: data)
            self.pendingStoreRemovals.formUnion(Set(loadedDocuments.map(\.id)).subtracting(payload.documents.map(\.id)))
            self.engine = KnowledgeGraphEngine()
            self.loadedDocuments = payload.documents
            self.selectedNode = nil
            self.latestTrace = nil
            for doc in payload.documents {
                let graphContent = doc.content.count > 150_000 ? String(doc.content.prefix(150_000)) : doc.content
                _ = try engine.ingestDocument(docId: doc.id, title: doc.title, content: graphContent, config: nil)
            }
            self.loadOrRebuildChunksCache(for: payload.documents)
            self.nodePositions = payload.positions.mapValues { CGPoint(x: $0.x, y: $0.y) }
            self.refreshGraph()
            self.startBackgroundEmbeddingIndex()
        } catch {
            self.ingestionMessage = "Failed to load workspace: \(error.localizedDescription)"
        }
    }

    @MainActor
    public func copyTraceAsMarkdown() {
        var md = "## Query: \(currentQuery)\n\n"
        if let ai = aiSynthesizedAnswer {
            md += "### Local AI Answer\n\(ai)\n\n"
        }
        if let trace = latestTrace {
            md += "### Deterministic Answer\n\(trace.answer)\n\n"
            if !trace.matchedTriples.isEmpty {
                md += "### Triples\n" + trace.matchedTriples.map { "- \($0.source) -> \($0.relation) -> \($0.target)" }.joined(separator: "\n") + "\n\n"
            }
            if !trace.tracePath.isEmpty {
                md += "### Evidence\n" + trace.tracePath.map { "- [\($0.docId):L\($0.line)] \($0.excerpt)" }.joined(separator: "\n") + "\n"
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        ingestionMessage = "Copied trace to clipboard as Markdown."
    }

    @MainActor
    public func saveChats() {
        let snapshot = self.chatSessions
        let url = self.chatsCacheURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    @MainActor
    public func loadChats() {
        guard let data = try? Data(contentsOf: chatsCacheURL),
              let loaded = try? JSONDecoder().decode([ChatSession].self, from: data) else { return }
        self.chatSessions = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    @MainActor
    private func syncActiveChat(titleHint: String? = nil) {
        let now = Date()
        if let activeId = self.activeChatId,
           let idx = self.chatSessions.firstIndex(where: { $0.id == activeId }) {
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
        guard let session = self.chatSessions.first(where: { $0.id == id }) else { return }
        self.selectedTab = .query
        self.activeChatId = session.id
        self.chatMessages = session.messages
        self.latestTrace = nil
        self.latestSemanticExcerpts = []
        self.queryError = nil
        self.aiSynthesizedAnswer = session.messages.last(where: { !$0.isUser })?.text
        self.aiAnswerNote = session.messages.last(where: { !$0.isUser })?.note
    }

    @MainActor
    public func deleteChat(id: UUID) {
        self.chatSessions.removeAll { $0.id == id }
        saveChats()
        if self.activeChatId == id {
            clearChat()
        }
    }

    @MainActor
    public func deleteAllChats() {
        self.chatSessions = []
        try? FileManager.default.removeItem(at: chatsCacheURL)
        clearChat()
    }

    @MainActor
    public func clearChat() {
        self.activeChatId = nil
        self.chatMessages = []
        self.aiSynthesizedAnswer = nil
        self.aiAnswerNote = nil
        self.latestSemanticExcerpts = []
        self.queryError = nil
    }

    @MainActor
    public func executeQuery() {
        if self.selectedTab == .ingest { self.selectedTab = .query }
        let q = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        let prevUserQ = self.chatMessages.last(where: { $0.isUser })?.text
        let activeDocId = self.selectedDocId
        let scopeTitle = activeDocId.flatMap { id in self.loadedDocuments.first(where: { $0.id == id })?.title }

        self.chatMessages.append(ChatMessage(id: UUID(), isUser: true, text: q, note: nil, scopeTitle: scopeTitle))
        self.syncActiveChat(titleHint: q)
        self.currentQuery = ""
        self.isQuerying = true
        self.queryError = nil
        self.aiSynthesizedAnswer = nil
        self.aiAnswerNote = nil
        self.latestSemanticExcerpts = []

        var triples: [String] = []
        var spans: [String] = []
        do {
            let trace = try engine.query(question: q)
            self.latestTrace = trace
            if let firstNodeId = trace.matchedNodes.first {
                self.selectedNode = self.nodes.first(where: { $0.id == firstNodeId })
            }
            self.zoomToFitMatchedNodes()
            triples = trace.matchedTriples.map { "\($0.source) -\($0.relation)-> \($0.target)" }
            spans = trace.tracePath.map { "[\($0.docId):L\($0.line)] \($0.excerpt)" }
            if !useAIExtract {
                self.chatMessages.append(ChatMessage(id: UUID(), isUser: false, text: trace.answer, note: "Deterministic Graph", scopeTitle: scopeTitle))
                self.syncActiveChat()
            }
        } catch {
            self.latestTrace = nil
            if !useAIExtract {
                self.queryError = error.localizedDescription
                self.chatMessages.append(ChatMessage(id: UUID(), isUser: false, text: "No deterministic graph match found: \(error.localizedDescription)", note: "Deterministic Graph", scopeTitle: scopeTitle))
            }
        }

        if useAIExtract {
            let docs = activeDocId != nil ? self.loadedDocuments.filter { $0.id == activeDocId } : self.loadedDocuments
            let tCopy = triples
            let sCopy = activeDocId != nil
                ? (self.latestTrace?.tracePath.filter { $0.docId == activeDocId }.map { "[\($0.docId):L\($0.line)] \($0.excerpt)" } ?? [])
                : spans
            let historyCopy = Array(self.chatMessages.dropLast().suffix(4))
            let qTokens = q.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let isFollowUp = qTokens.count <= 6 || !Set(["it", "that", "this", "those", "them", "they", "same", "above", "more"]).isDisjoint(with: qTokens)
            let retrievalQ = (isFollowUp && prevUserQ != nil) ? "\(prevUserQ!) \(q)" : q

            Task.detached(priority: .userInitiated) {
                let (ans, note) = await self.synthesizeAnswerWithLocalStack(
                    question: q, retrievalQuery: retrievalQ, history: historyCopy,
                    triples: tCopy, spans: sCopy, docs: docs, selectedDocId: activeDocId
                )
                await MainActor.run {
                    self.aiSynthesizedAnswer = ans
                    self.aiAnswerNote = note
                    if let ans = ans {
                        self.queryError = nil
                        self.chatMessages.append(ChatMessage(id: UUID(), isUser: false, text: ans, note: note, scopeTitle: scopeTitle))
                        self.syncActiveChat()
                    } else if let note = note {
                        self.chatMessages.append(ChatMessage(id: UUID(), isUser: false, text: note, note: "Offline", scopeTitle: scopeTitle))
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
              let id = embed["id"] as? String else { return nil }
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
                  let vec = arr.first?["embedding"] as? [Double] else { return (nil, "parse_error") }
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
        guard let appSup = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = appSup.appendingPathComponent("CognitiveMediator", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let logURL = dir.appendingPathComponent("retrieval_trace.jsonl")
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let jsonData = try? enc.encode(trace),
              var line = String(data: jsonData, encoding: .utf8) else { return }
        line += "\n"
        if fm.fileExists(atPath: logURL.path), let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            if let d = line.data(using: .utf8) { fh.write(d) }
            try? fh.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    private func cosineSim(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(na) * sqrt(nb)
        return denom > 0 ? dot / denom : -1
    }

    /// Returns an index snapped to a whitespace boundary so chunks never start or end mid-word.
    private func wordBoundary(_ s: String, at offset: Int, forward: Bool) -> String.Index {
        let clamped = min(max(offset, 0), s.count)
        let idx = s.index(s.startIndex, offsetBy: clamped)
        if idx == s.startIndex || idx == s.endIndex { return idx }
        if forward {
            var i = idx
            while i < s.endIndex, !s[i].isWhitespace { i = s.index(after: i) }
            return i < s.endIndex ? s.index(after: i) : s.endIndex
        } else {
            var i = idx
            while i > s.startIndex, !s[s.index(before: i)].isWhitespace { i = s.index(before: i) }
            return i
        }
    }

    private func buildChunks(docId: String, docTitle: String, content: String, targetSize: Int = 1000, overlap: Int = 150) -> [DocumentChunk] {
        let blocks = content.components(separatedBy: "\n\n")
        var chunks: [DocumentChunk] = []
        var buffer = ""
        var currentPage: Int? = nil
        var chunkIndex = 0

        func flush(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 30 else { return }
            chunks.append(DocumentChunk(
                id: "\(docId)#\(chunkIndex)",
                docId: docId,
                docTitle: docTitle,
                page: currentPage,
                text: trimmed,
                embedding: nil
            ))
            chunkIndex += 1
        }

        for rawBlock in blocks {
            var block = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !block.isEmpty else { continue }

            if block.hasPrefix("[Page "), let endBracket = block.firstIndex(of: "]") {
                let numStr = block[block.index(block.startIndex, offsetBy: 6)..<endBracket]
                if let p = Int(numStr) { currentPage = p }
                block = String(block[block.index(after: endBracket)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !block.isEmpty else { continue }
            }

            if !buffer.isEmpty && (buffer.count + block.count + 2) > targetSize {
                flush(buffer)
                let tailStart = buffer.count > overlap ? wordBoundary(buffer, at: buffer.count - overlap, forward: true) : buffer.startIndex
                let tail = String(buffer[tailStart...])
                buffer = tail + "\n\n" + block
            } else {
                buffer = buffer.isEmpty ? block : (buffer + "\n\n" + block)
            }

            while buffer.count > Int(Double(targetSize) * 1.4) {
                let cutEnd = wordBoundary(buffer, at: targetSize, forward: false)
                let cut = String(buffer[..<cutEnd])
                flush(cut)
                let dropCount = max(1, targetSize - overlap)
                let nextStart = wordBoundary(buffer, at: dropCount, forward: true)
                buffer = String(buffer[nextStart...])
            }
        }
        if !buffer.isEmpty { flush(buffer) }
        return chunks
    }

    private struct ChunkCacheEnvelope: Codable {
        let version: Int
        let chunks: [DocumentChunk]
    }

    @MainActor
    private func saveChunksCache() {
        let snapshot = self.documentChunks
        let url = self.chunksCacheURL
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let env = ChunkCacheEnvelope(version: 2, chunks: snapshot)
            if let data = try? JSONEncoder().encode(env) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    @MainActor
    private func loadOrRebuildChunksCache(for docs: [StoredDocument]) {
        if let data = try? Data(contentsOf: chunksCacheURL),
           let env = try? JSONDecoder().decode(ChunkCacheEnvelope.self, from: data),
           env.version == 2 {
            let validDocIds = Set(docs.map(\.id))
            let filtered = env.chunks.filter { validDocIds.contains($0.docId) }
            let cachedDocIds = Set(filtered.map(\.docId))
            var combined = filtered
            for doc in docs where !cachedDocIds.contains(doc.id) {
                combined.append(contentsOf: buildChunks(docId: doc.id, docTitle: doc.title, content: doc.content))
            }
            self.documentChunks = combined
            return
        }
        self.documentChunks = docs.flatMap { buildChunks(docId: $0.id, docTitle: $0.title, content: $0.content) }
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
               arr.count == texts.count {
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

    private func cosineSimFloat(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = sqrt(Double(na)) * sqrt(Double(nb))
        return denom > 0 ? Double(dot) / denom : -1
    }

    @MainActor
    private func startBackgroundEmbeddingIndex() {
        embeddingIndexTask?.cancel()
        let pendingIndices = documentChunks.indices.filter { documentChunks[$0].embedding == nil }
        guard !pendingIndices.isEmpty else { return }

        let snapshot = documentChunks
        let embedEndpoint = self.embedEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        embeddingIndexTask = Task.detached(priority: .utility) {
            guard let embedModel = await self.resolveEmbeddingModel(embedEndpoint: embedEndpoint),
                  let embedURL = URL(string: embedEndpoint) else { return }

            let batchSize = 16
            var indexedCount = 0
            for start in stride(from: 0, to: pendingIndices.count, by: batchSize) {
                if Task.isCancelled { return }
                let end = min(start + batchSize, pendingIndices.count)
                let batchIdx = Array(pendingIndices[start..<end])
                let texts = batchIdx.map { snapshot[$0].text }
                guard let vecs = await self.fetchEmbeddingsBatch(texts: texts, embedURL: embedURL, model: embedModel) else {
                    return
                }
                indexedCount += batchIdx.count
                let currentIndexedCount = indexedCount
                await MainActor.run {
                    for (offset, chunkIdx) in batchIdx.enumerated() where chunkIdx < self.documentChunks.count {
                        if self.documentChunks[chunkIdx].id == snapshot[chunkIdx].id {
                            self.documentChunks[chunkIdx].embedding = vecs[offset]
                        }
                    }
                    self.ingestionMessage = "Indexed \(currentIndexedCount)/\(pendingIndices.count) chunks for semantic search..."
                }
            }
            await MainActor.run {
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

    private func topSemanticChunksWithTrace(question: String, docs: [StoredDocument], selectedDocId: String? = nil, priorDocIds: Set<String> = [], bypassGate: Bool = false) async -> SemanticSearchResult {
        let retStart = Date()
        let gateThreshold = 0.85
        let chunksSnapshot = await MainActor.run { self.documentChunks }
        let baseChunks = chunksSnapshot.isEmpty
            ? docs.flatMap { buildChunks(docId: $0.id, docTitle: $0.title, content: $0.content) }
            : chunksSnapshot
        let chunks = selectedDocId != nil ? baseChunks.filter { $0.docId == selectedDocId } : baseChunks
        let chunksTotal = chunks.count
        let chunksEmbedded = chunks.filter { $0.embedding != nil }.count

        let embedEndpoint = await MainActor.run { self.embedEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !docs.isEmpty,
              let embedModel = await resolveEmbeddingModel(embedEndpoint: embedEndpoint),
              let embedURL = URL(string: embedEndpoint) else {
            return SemanticSearchResult(excerpts: [], embedStatus: "off", embedMs: 0, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: nil, topDocs: [], gateThreshold: gateThreshold, gatePassed: false, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
        }

        let embStart = Date()
        let (qVecOpt, embedStatus) = await fetchEmbeddingWithStatus(text: question, embedURL: embedURL, model: embedModel)
        let embedMs = Int(Date().timeIntervalSince(embStart) * 1000)
        guard let qVec = qVecOpt else {
            return SemanticSearchResult(excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: nil, topDocs: [], gateThreshold: gateThreshold, gatePassed: false, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
        }

        let qVecF = qVec.map(Float.init)
        let stopWords: Set<String> = [
            "the", "and", "for", "are", "but", "not", "you", "all", "can", "had",
            "her", "was", "one", "our", "out", "what", "when", "where", "which",
            "who", "why", "how", "with", "this", "that", "from", "they", "will",
            "would", "there", "their", "have", "has", "been", "being", "each",
            "between", "into", "about", "than", "then", "them", "these", "those",
            "does", "did", "use", "using", "used", "best", "difference", "different"
        ]
        let qWords = question.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 && !stopWords.contains($0) }

        if chunksEmbedded > 0 {
            var scoredIndices: [(Double, Int)] = []
            scoredIndices.reserveCapacity(chunks.count)
            for (idx, chunk) in chunks.enumerated() {
                guard let vec = chunk.embedding else { continue }
                let lower = chunk.text.lowercased()
                let hits = qWords.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                let priorBoost = priorDocIds.contains(chunk.docId) ? 0.04 : 0.0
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
                return SemanticSearchResult(excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: nil, topDocs: [], gateThreshold: gateThreshold, gatePassed: false, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            let gateInputs = sortedScored.map { ScoredChunkInput(index: $0.1, docId: chunks[$0.1].docId, docTitle: chunks[$0.1].docTitle, score: $0.0) }
            let gate = evaluateRelevanceGate(scoredChunks: gateInputs, priorDocIds: priorDocIds)
            if !gate.passed && !bypassGate {
                let closest = sortedScored.prefix(4).map { chunks[$0.1] }.map {
                    SemanticExcerpt(id: $0.id, docTitle: $0.docTitle, page: $0.page, text: $0.text)
                }
                let topDocs = gate.decisions.prefix(4).map {
                    RetrievalDocScore(docId: $0.docId, docTitle: $0.docTitle, topScore: $0.topScore, keptCount: 0)
                }
                Task { @MainActor in self.latestSemanticExcerpts = closest }
                return SemanticSearchResult(excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: topScore, topDocs: topDocs, gateThreshold: 0.76, gatePassed: false, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            var picked = Set<Int>()
            let maxTotal = 12
            let absoluteFloor = max(0.35, topScore - 0.08)
            if bypassGate {
                for (_, seed) in sortedScored.prefix(8) { picked.insert(seed) }
            } else if selectedDocId == nil {
                let keptDocs = gate.keptDocIds
                var perDoc: [String: Int] = [:]
                for (score, idx) in sortedScored where score >= absoluteFloor {
                    let d = chunks[idx].docId
                    guard keptDocs.contains(d) else { continue }
                    if perDoc[d, default: 0] < 4 && picked.count < maxTotal {
                        picked.insert(idx)
                        perDoc[d, default: 0] += 1
                    }
                }
            } else {
                for (score, seed) in sortedScored.prefix(6) where score >= absoluteFloor && picked.count < maxTotal {
                    picked.insert(seed)
                }
            }
            if picked.isEmpty {
                let topDocs = bestByDoc.sorted { $0.value.1 > $1.value.1 }.prefix(4).map {
                    RetrievalDocScore(docId: $0.key, docTitle: $0.value.0, topScore: $0.value.1, keptCount: 0)
                }
                Task { @MainActor in self.latestSemanticExcerpts = [] }
                return SemanticSearchResult(excerpts: [], embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: topScore, topDocs: topDocs, gateThreshold: gateThreshold, gatePassed: true, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
            }

            for (_, seed) in sortedScored.prefix(2) {
                for offset in [-1, 1, 2, 3] {
                    let j = seed + offset
                    guard j >= 0, j < chunks.count, chunks[j].docId == chunks[seed].docId else { continue }
                    if picked.count < maxTotal { picked.insert(j) }
                }
            }
            let selectedChunks = picked.sorted().map { chunks[$0] }
            var keptByDoc: [String: Int] = [:]
            for c in selectedChunks { keptByDoc[c.docId, default: 0] += 1 }
            let topDocs = bestByDoc.sorted { $0.value.1 > $1.value.1 }.prefix(4).map {
                RetrievalDocScore(docId: $0.key, docTitle: $0.value.0, topScore: $0.value.1, keptCount: keptByDoc[$0.key, default: 0])
            }
            let excerpts = selectedChunks.map { SemanticExcerpt(id: $0.id, docTitle: $0.docTitle, page: $0.page, text: $0.text) }
            Task { @MainActor in self.latestSemanticExcerpts = excerpts }
            let formatted = selectedChunks.map { chunk in
                let label = chunk.page.map { "[\(chunk.docTitle) · p.\($0)]" } ?? "[\(chunk.docTitle)]"
                return "\(label) \(chunk.text)"
            }
            return SemanticSearchResult(excerpts: formatted, embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: topScore, topDocs: topDocs, gateThreshold: gateThreshold, gatePassed: true, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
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
                let label = chunk.page.map { "[\(chunk.docTitle) · p.\($0)]" } ?? "[\(chunk.docTitle)]"
                scored.append((cosineSim(qVec, cVec), "\(label) \(chunk.text)"))
            }
        }
        let topFallback = scored.sorted { $0.0 > $1.0 }.prefix(8)
        let excerpts = topFallback.enumerated().map { idx, item in
            SemanticExcerpt(id: "fb-\(idx)", docTitle: "Excerpt", page: nil, text: item.1)
        }
        Task { @MainActor in self.latestSemanticExcerpts = excerpts }
        let topScore = topFallback.first?.0
        return SemanticSearchResult(excerpts: topFallback.map(\.1), embedStatus: embedStatus, embedMs: embedMs, chunksEmbedded: chunksEmbedded, chunksTotal: chunksTotal, topScore: topScore, topDocs: [], gateThreshold: gateThreshold, gatePassed: true, retrievalMs: Int(Date().timeIntervalSince(retStart) * 1000))
    }

    private func routeScope(question: String, docs: [StoredDocument]) async -> String? {
        let (docId, _, _) = await routeScopeWithStatus(question: question, docs: docs)
        return docId
    }

    private func matchDocumentTitles(question: String, docs: [StoredDocument]) -> Set<String> {
        let q = question.lowercased()
        var matched = Set<String>()
        for doc in docs {
            let t = doc.title.lowercased()
            let tokens = t.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 && $0 != "manual" && $0 != "english" }
            if tokens.contains(where: { q.contains($0) }) {
                matched.insert(doc.id)
            }
        }
        return matched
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
                ["role": "system", "content": "Pick the single document the user's question is about. Reply with JSON only: {\"scope\": \"<document id or title>\"} or {\"scope\": null} if no document clearly applies."],
                ["role": "user", "content": "Documents:\n\(titles)\n\nQuestion: \(question)"]
            ],
            "max_tokens": 40, "temperature": 0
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
                  let scope = parsed["scope"] as? String else { return (nil, "null", ms) }
            let needle = scope.lowercased()
            let matched = docs.first { $0.id.lowercased() == needle || $0.title.lowercased() == needle }?.id
            return (matched, matched != nil ? "ok" : "unmatched", ms)
        } catch let err as URLError where err.code == .timedOut {
            return (nil, "timeout", Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return (nil, "error", Int(Date().timeIntervalSince(start) * 1000))
        }
    }

    private func synthesizeAnswerWithLocalStack(question: String, retrievalQuery: String? = nil, history: [ChatMessage] = [], triples: [String], spans: [String], docs: [StoredDocument], selectedDocId: String? = nil, bypassGate: Bool = false) async -> (String?, String?) {
        await MainActor.run { self.canTryAnywayQuestion = nil }
        let endpoint = await MainActor.run { self.aiEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let url = URL(string: endpoint) else { return (nil, nil) }

        var contextParts: [String] = []
        var usedSemanticFallback = false
        var routerStatus = selectedDocId != nil ? "manual_scope" : "off"
        var routerScopeTitle: String? = nil
        var routerMs = 0
        var searchResult = SemanticSearchResult(excerpts: [], embedStatus: "off", embedMs: 0, chunksEmbedded: 0, chunksTotal: 0, topScore: nil, topDocs: [], gateThreshold: 0.76, gatePassed: false, retrievalMs: 0)

        if !docs.isEmpty {
            var priorIds = selectedDocId == nil ? matchDocumentTitles(question: question, docs: docs) : []
            if selectedDocId == nil && priorIds.isEmpty {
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
            searchResult = await topSemanticChunksWithTrace(question: retrievalQuery ?? question, docs: docs, selectedDocId: selectedDocId, priorDocIds: priorIds, bypassGate: bypassGate)
            if !searchResult.excerpts.isEmpty {
                usedSemanticFallback = true
                let joinedLower = searchResult.excerpts.joined(separator: "\n").lowercased()
                let groundedTriples = triples.filter { t in
                    let parts = t.components(separatedBy: " -> ")
                    guard parts.count >= 3 else { return false }
                    let s = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    let o = parts[2].trimmingCharacters(in: .whitespaces).lowercased()
                    return (s.count >= 3 && joinedLower.contains(s)) || (o.count >= 3 && joinedLower.contains(o))
                }
                if selectedDocId == nil && !groundedTriples.isEmpty {
                    contextParts.append("Graph Triples:\n" + groundedTriples.prefix(12).joined(separator: "\n"))
                }
                contextParts.append("Semantic Excerpts:\n" + searchResult.excerpts.joined(separator: "\n---\n"))
            } else {
                if selectedDocId == nil && !triples.isEmpty {
                    contextParts.append("Graph Triples:\n" + triples.prefix(12).joined(separator: "\n"))
                }
                if !spans.isEmpty { contextParts.append("Evidence Spans:\n" + spans.prefix(6).joined(separator: "\n")) }
            }
        }

        func recordTrace(llmMs: Int) {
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
            Task { @MainActor in
                self.latestRetrievalTrace = trace
                self.appendRetrievalTraceLog(trace)
            }
        }

        if !docs.isEmpty && searchResult.embedStatus == "ok" && !searchResult.gatePassed && !bypassGate {
            recordTrace(llmMs: 0)
            let scoreStr = searchResult.topScore.map { String(format: "%.3f", $0) } ?? "n/a"
            await MainActor.run { self.canTryAnywayQuestion = question }
            return ("Your loaded library does not appear to cover this question (best match: \(scoreStr)). Closest passages are shown on the right.", "Gate blocked · 0 LLM tokens")
        }

        if contextParts.isEmpty {
            recordTrace(llmMs: 0)
            return ("Not enough context in your loaded documents to answer that. Try dropping a relevant document or pasting text in Document Studio.", "No matching graph or document context")
        }

        let modelId = await resolveOpenAIModel(baseEndpoint: endpoint)
        var msgs: [[String: String]] = [[
            "role": "system",
            "content": "Answer the user's question concisely using ONLY the provided context and prior conversation. The excerpts may come from several documents; cite the document name and page for each claim, e.g. [Document Title · p. 12]. Never attribute a claim to a document unless its excerpt supports it. If the excerpts do not address the question, reply that the loaded library does not cover it, and do not guess. If sources differ, state which document says what."
        ]]
        for msg in history {
            msgs.append(["role": msg.isUser ? "user" : "assistant", "content": msg.text])
        }
        msgs.append(["role": "user", "content": "Context:\n\(contextParts.joined(separator: "\n\n"))\n\nQuestion: \(question)"])

        let body: [String: Any] = [
            "model": modelId, "messages": msgs, "max_tokens": 1000, "temperature": 0.2
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            recordTrace(llmMs: 0)
            return (nil, nil)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        req.timeoutInterval = 120

        let started = Date()
        do {
            let (respData, _) = try await URLSession.shared.data(for: req)
            let elapsed = max(Date().timeIntervalSince(started), 0.01)
            let llmMs = Int(elapsed * 1000)
            recordTrace(llmMs: llmMs)
            if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String {
                var note = usedSemanticFallback ? "Graph + Embedder + AI" : "Graph + AI"
                if let docId = selectedDocId, let title = docs.first(where: { $0.id == docId })?.title {
                    note += " · Scoped: \(title)"
                }
                if let usage = json["usage"] as? [String: Any],
                   let toks = usage["completion_tokens"] as? Int, toks > 0 {
                    note += String(format: " (%d tok @ %.1f tok/s)", toks, Double(toks) / elapsed)
                }
                return (content.trimmingCharacters(in: .whitespacesAndNewlines), note)
            }
        } catch {
            recordTrace(llmMs: Int(Date().timeIntervalSince(started) * 1000))
            return (nil, "Local AI offline — showing deterministic trace only")
        }
        return (nil, nil)
    }

    @MainActor
    public func tryAnywayWithLocalAI() {
        guard let q = canTryAnywayQuestion else { return }
        canTryAnywayQuestion = nil
        isQuerying = true
        let docs = self.loadedDocuments
        let activeDocId = self.selectedDocId
        let scopeTitle = activeDocId.flatMap { id in docs.first(where: { $0.id == id })?.title }
        Task.detached(priority: .userInitiated) {
            let (ans, note) = await self.synthesizeAnswerWithLocalStack(
                question: q, triples: [], spans: [], docs: docs, selectedDocId: activeDocId, bypassGate: true
            )
            await MainActor.run {
                self.isQuerying = false
                self.aiSynthesizedAnswer = ans
                self.aiAnswerNote = note
                if let ans {
                    self.chatMessages.append(ChatMessage(id: UUID(), isUser: false, text: ans, note: note, scopeTitle: scopeTitle))
                    self.syncActiveChat()
                }
            }
        }
    }

    @MainActor
    public func zoomToFitMatchedNodes() {
        guard let matched = latestTrace?.matchedNodes, !matched.isEmpty else { return }
        let points = matched.compactMap { nodePositions[$0] }
        guard !points.isEmpty, canvasSize.width > 100, canvasSize.height > 100 else { return }

        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 0
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 0

        let boxW = max(maxX - minX, 180)
        let boxH = max(maxY - minY, 140)
        let targetScale = max(0.6, min(1.8, min((canvasSize.width * 0.65) / boxW, (canvasSize.height * 0.65) / boxH)))

        let midX = (minX + maxX) / 2
        let midY = (minY + maxY) / 2
        let viewMidX = canvasSize.width / 2
        let viewMidY = canvasSize.height / 2

        let offset = CGSize(
            width: (viewMidX - midX) * targetScale,
            height: (viewMidY - midY) * targetScale
        )
        self.canvasScale = targetScale
        self.canvasOffset = offset
        self.lastScale = targetScale
        self.lastPanOffset = offset
    }

    private func autoDetectLocalAIIfNeeded() {
        let currentCheck = modelsCheckURL()
        Task.detached(priority: .utility) {
            if let url = currentCheck, await self.isEndpointReachable(url) {
                return
            }
            let candidates = [
                ("MLX", "http://127.0.0.1:8080/v1"),
                ("Ollama", "http://127.0.0.1:11434/v1"),
                ("LM Studio", "http://127.0.0.1:1234/v1"),
                ("llama.cpp", "http://127.0.0.1:8082/v1")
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

    public func startManagedServerIfNeeded() {
        guard manageServerLifecycle else { return }
        let cmd = serverStartCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        Task {
            if let url = modelsCheckURL(), await isEndpointReachable(url) {
                await MainActor.run {
                    self.didStartManagedServer = false
                    if self.aiConnectionStatus.isEmpty { self.aiConnectionStatus = "Connected to running AI server" }
                }
                return
            }
            await MainActor.run {
                self.didStartManagedServer = true
                self.aiConnectionStatus = "Starting local AI server..."
            }
            let code = await Task.detached(priority: .utility) { () -> Int32 in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", cmd]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
            }.value
            await MainActor.run {
                if code == 0 { self.aiConnectionStatus = "Local AI server started" }
                else { self.didStartManagedServer = false; self.aiConnectionStatus = "Failed to start server (exit \(code))" }
            }
        }
    }

    public func stopManagedServerSync() {
        guard manageServerLifecycle, didStartManagedServer else { return }
        let cmd = serverStopCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        didStartManagedServer = false
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", cmd]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
}
