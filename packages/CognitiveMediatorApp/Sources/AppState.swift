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
        self.isIngesting = true
        defer { self.isIngesting = false }
        do {
            let stats = try engine.ingestDocument(
                docId: "doc-sample-1",
                title: self.ingestedTitle,
                content: self.ingestedContent,
                config: nil
            )
            self.ingestionMessage = "Ingested \(stats.entityCount) entities & \(stats.relationshipCount) relationships"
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
        } catch {
            self.queryError = error.localizedDescription
            self.latestTrace = nil
        }
    }
}
