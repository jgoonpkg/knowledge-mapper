import CognitiveMediatorCore
import Foundation

@main
struct CognitiveMediatorCLI {
    static func main() throws {
        print("🧠 Initializing CognitiveMediator via Swift UniFFI Bridge...")
        let engine = KnowledgeGraphEngine()

        let sampleDoc = """
            Ableton Live was created by Gerhard Behles in 2001. Live features a warping engine for audio processing.
            """

        print("📥 Ingesting test document into Swift knowledge graph...")
        let stats = try engine.ingestDocument(
            docId: "doc-swift-test",
            title: "Ableton Intro",
            content: sampleDoc,
            config: nil
        )

        print("✅ Ingested successfully: \(stats.entityCount) entities, \(stats.relationshipCount) relationships")

        let nodes = try engine.getNodes()
        print("📊 Current Nodes in Graph (\(nodes.count)):")
        for node in nodes {
            print("  • [\(node.kind ?? "Concept")] \(node.label) (Aliases: \(node.aliases))")
        }

        let question = "Who created Ableton Live?"
        print("🔍 Querying Graph: '\(question)'")
        let trace = try engine.query(question: question)
        print("💡 Answer: \(trace.answer)")
        print("📍 Attributed Source Spans: \(trace.tracePath.count)")
        for span in trace.tracePath {
            print("   - [\(span.docId):L\(span.line)] \"\(span.excerpt)\"")
        }

        let summary = try engine.summaryCounts()
        print("📈 Engine Summary: \(summary[0]) documents, \(summary[1]) nodes, \(summary[2]) edges")
        print("🎉 UniFFI Swift Bridge verified successfully!")
    }
}
