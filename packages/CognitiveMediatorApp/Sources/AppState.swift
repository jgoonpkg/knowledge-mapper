import Foundation
import Combine
import CognitiveMediatorCore

public final class AppState: ObservableObject {
    public let engine: KnowledgeGraphEngine

    @Published public var nodes: [NodeBridge] = []
    @Published public var edges: [EdgeBridge] = []
    @Published public var selectedNode: NodeBridge? = nil
    @Published public var selectedEdge: EdgeBridge? = nil
    @Published public var showInspector: Bool = true

    @Published public var currentQuery: String = "What connects to Ableton Live?"
    @Published public var latestTrace: QueryTraceBridge? = nil
    @Published public var isQuerying: Bool = false
    @Published public var queryError: String? = nil

    @Published public var ingestedTitle: String = "Ableton Live Overview"
    @Published public var ingestedContent: String = """
    Ableton Live was created by Gerhard Behles and Robert Henke in 2001. Live features a non-linear Session View for real-time clip launching and an Arrangement View for traditional multitrack recording.
    The audio engine utilizes complex warping algorithms developed by Ableton to synchronize audio clips to the master project tempo. Live integrates Max for Live, which was co-developed with Cycling '74. Max for Live enables users to build custom synthesizer instruments, MIDI sequencers, and audio analysis devices.
    In 2015, Ableton introduced the Push hardware controller. Push connects to Live over USB to control drum racks, melodic step sequencers, and device parameters directly from touch-sensitive pads. Operator is a frequency modulation synthesizer built into Live Suite, conceived by Robert Henke to deliver 4-operator FM synthesis within a clean graphical interface.
    """
    @Published public var isIngesting: Bool = false
    @Published public var ingestionMessage: String? = nil

    @Published public var documentsCount: UInt64 = 0
    @Published public var nodesCount: UInt64 = 0
    @Published public var edgesCount: UInt64 = 0

    // UI View State
    @Published public var canvasScale: CGFloat = 1.0
    @Published public var canvasOffset: CGSize = .zero
    @Published public var nodePositions: [String: CGPoint] = [:]
    @Published public var selectedTab: AppTab = .graph

    public var lastPanOffset: CGSize = .zero
    public var lastScale: CGFloat = 1.0
    public var dragStartPositions: [String: CGPoint] = [:]
    public var canvasSize: CGSize = CGSize(width: 800, height: 600)

    public init() {
        self.engine = KnowledgeGraphEngine()
        DispatchQueue.main.async {
            self.ingestDefaultDocument()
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
    public func ingestDefaultDocument() {
        let slug = self.ingestedTitle
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
        let docId = slug.isEmpty ? "doc-\(Int(Date().timeIntervalSince1970))" : "doc-\(slug)"
        ingestText(docId: docId, title: self.ingestedTitle, content: self.ingestedContent)
    }

    @MainActor
    public func ingestFile(url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let title = url.deletingPathExtension().lastPathComponent
            self.ingestedTitle = title
            self.ingestedContent = text
            ingestText(docId: "file-\(url.lastPathComponent)", title: title, content: text)
            self.selectedTab = .graph
        } catch {
            self.ingestionMessage = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    @MainActor
    private func ingestText(docId: String, title: String, content: String) {
        self.isIngesting = true
        defer { self.isIngesting = false }
        do {
            let stats = try engine.ingestDocument(
                docId: docId,
                title: title,
                content: content,
                config: nil
            )
            self.ingestionMessage = "Ingested '\(title)': \(stats.entityCount) entities & \(stats.relationshipCount) relationships"
            self.refreshGraph()
            self.executeQuery()
        } catch {
            self.ingestionMessage = "Ingestion failed: \(error.localizedDescription)"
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
