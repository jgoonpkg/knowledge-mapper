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

public struct StoredPoint: Codable {
    public let x: Double
    public let y: Double
}

public struct SavedWorkspace: Codable {
    public let documents: [StoredDocument]
    public let positions: [String: StoredPoint]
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
    private var ingestionTask: Task<Void, Never>? = nil

    private var autosaveURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("CognitiveMediator", isDirectory: true).appendingPathComponent("autosave.json")
    }

    public init() {
        self.engine = KnowledgeGraphEngine()
        DispatchQueue.main.async {
            self.loadAutoSave()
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
            self.ingestionMessage = "Extracting entities via MLX (:8080)..."
            self.ingestionTask = Task {
                let (extracted, tokPerSec) = await self.extractTriplesWithMLX(text: String(content.prefix(6000)))
                if Task.isCancelled { return }
                await MainActor.run {
                    let finalContent = extracted ?? content
                    let suffix = tokPerSec != nil ? " (\(tokPerSec!))" : (extracted == nil ? " (MLX offline; used standard parser)" : "")
                    self.ingestText(docId: docId, title: finalTitle, content: finalContent, noteSuffix: suffix)
                }
            }
        } else {
            ingestText(docId: docId, title: finalTitle, content: content)
        }
    }

    private func resolveOpenAIModel(baseEndpoint: String) async -> String {
        if let envModel = ProcessInfo.processInfo.environment["CM_AI_MODEL"], !envModel.isEmpty {
            return envModel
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
        let endpoint = ProcessInfo.processInfo.environment["CM_AI_URL"] ?? "http://127.0.0.1:8080/v1/chat/completions"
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
        req.timeoutInterval = 30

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

    @MainActor
    public func ingestFile(url: URL) {
        self.isIngesting = true
        self.ingestionMessage = "Reading \(url.lastPathComponent)..."
        self.selectedTab = .graph

        self.ingestionTask?.cancel()
        self.ingestionTask = Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                var wasTruncated = false
                let rawText: String
                if url.pathExtension.lowercased() == "pdf", let pdf = PDFDocument(url: url) {
                    let maxPages = min(pdf.pageCount, 30)
                    if pdf.pageCount > 30 { wasTruncated = true }
                    var pages: [String] = []
                    for idx in 0..<maxPages {
                        if let pageText = pdf.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pageText.isEmpty {
                            pages.append(pageText)
                        }
                    }
                    rawText = pages.joined(separator: "\n\n")
                } else {
                    rawText = try String(contentsOf: url, encoding: .utf8)
                }

                let text: String
                if rawText.count > 60_000 {
                    text = String(rawText.prefix(60_000))
                    wasTruncated = true
                } else {
                    text = rawText
                }

                let title = url.deletingPathExtension().lastPathComponent
                let docId = "file-\(url.lastPathComponent)"
                let suffix = wasTruncated ? " (capped at 30 pages / 60K chars)" : ""

                await MainActor.run {
                    self.ingestedTitle = title
                    self.ingestedContent = text
                    self.ingestText(docId: docId, title: title, content: text, noteSuffix: suffix)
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
                let stats = try eng.ingestDocument(
                    docId: docId,
                    title: title,
                    content: content,
                    config: nil
                )
                await MainActor.run {
                    self.isIngesting = false
                    if let idx = self.loadedDocuments.firstIndex(where: { $0.id == docId }) {
                        self.loadedDocuments[idx] = StoredDocument(id: docId, title: title, content: content)
                    } else {
                        self.loadedDocuments.append(StoredDocument(id: docId, title: title, content: content))
                    }
                    self.ingestionMessage = "Ingested '\(title)': \(stats.entityCount) entities & \(stats.relationshipCount) relationships\(noteSuffix)"
                    self.refreshGraph()
                    self.autoSave()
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
        self.engine = KnowledgeGraphEngine()
        self.loadedDocuments = remaining
        if self.selectedDocId == docId { self.selectedDocId = nil }
        self.selectedNode = nil
        self.latestTrace = nil
        for doc in remaining {
            _ = try? engine.ingestDocument(docId: doc.id, title: doc.title, content: doc.content, config: nil)
        }
        self.refreshGraph()
        let validIds = Set(self.nodes.map(\.id))
        self.nodePositions = savedPositions.filter { validIds.contains($0.key) }
        self.ingestionMessage = "Removed document."
        self.autoSave()
    }

    @MainActor
    public func clearGraph() {
        self.engine = KnowledgeGraphEngine()
        self.nodes = []
        self.edges = []
        self.loadedDocuments = []
        self.nodePositions = [:]
        self.selectedNode = nil
        self.selectedEdge = nil
        self.latestTrace = nil
        self.queryError = nil
        self.documentsCount = 0
        self.nodesCount = 0
        self.edgesCount = 0
        self.canvasScale = 1.0
        self.canvasOffset = .zero
        self.lastScale = 1.0
        self.lastPanOffset = .zero
        self.ingestionMessage = "Cleared graph."
        self.autoSave()
    }

    @MainActor
    public func autoSave() {
        saveWorkspace(to: autosaveURL)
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
            self.engine = KnowledgeGraphEngine()
            self.loadedDocuments = payload.documents
            self.selectedNode = nil
            self.latestTrace = nil
            for doc in payload.documents {
                _ = try engine.ingestDocument(docId: doc.id, title: doc.title, content: doc.content, config: nil)
            }
            self.nodePositions = payload.positions.mapValues { CGPoint(x: $0.x, y: $0.y) }
            self.refreshGraph()
        } catch {
            self.ingestionMessage = "Failed to load workspace: \(error.localizedDescription)"
        }
    }

    @MainActor
    public func executeQuery() {
        guard !currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        self.isQuerying = true
        self.queryError = nil
        defer { self.isQuerying = false }

        do {
            let trace = try engine.query(question: self.currentQuery)
            self.latestTrace = trace
            if let firstNodeId = trace.matchedNodes.first {
                self.selectedNode = self.nodes.first(where: { $0.id == firstNodeId })
            }
            self.zoomToFitMatchedNodes()
        } catch {
            self.queryError = error.localizedDescription
            self.latestTrace = nil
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
}
