import XCTest
@testable import CognitiveMediatorCore

final class CognitiveMediatorCoreTests: XCTestCase {
    func testKnowledgeGraphEngineIntegration() throws {
        let engine = KnowledgeGraphEngine.new()
        
        let sampleDoc = """
        Ableton Live was created by Gerhard Behles in 2001. Live features a warping engine for audio processing.
        """
        
        let stats = try engine.ingestDocument(
            docId: "doc-1",
            title: "Ableton Intro",
            content: sampleDoc,
            config: nil
        )
        
        XCTAssertGreaterThan(stats.entityCount, 0, "Should have extracted entities")
        
        let nodes = try engine.getNodes()
        XCTAssertTrue(nodes.contains(where: { $0.label.contains("Ableton Live") || $0.label.contains("Gerhard Behles") }))
        
        let trace = try engine.query(question: "Who created Ableton Live?")
        XCTAssertFalse(trace.answer.isEmpty)
        XCTAssertFalse(trace.tracePath.isEmpty)
        
        print("Engine Query Answer: \(trace.answer)")
    }
}
