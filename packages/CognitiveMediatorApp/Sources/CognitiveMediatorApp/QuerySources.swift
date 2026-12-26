import CognitiveMediatorCore

/// What an answer rested on, saved with it so a reopened query shows it again.
struct QuerySources: Codable, Sendable {
    var excerpts: [SemanticExcerpt] = []
    var retrieval: RetrievalTrace? = nil
    var graph: SavedTrace? = nil
    /// The question the relevance gate held back, while "Try anyway" is still on offer.
    var tryAnyway: String? = nil

    init(trace: QueryTraceBridge? = nil) {
        graph = trace.map(SavedTrace.init)
    }
}

/// The graph trace in a form that can be written to disk.
struct SavedTrace: Codable {
    struct Span: Codable {
        let docId: String
        let line, start, end: UInt64
        let excerpt: String

        init(_ span: SourceSpanBridge) {
            (docId, line, start, end, excerpt) = (span.docId, span.line, span.start, span.end, span.excerpt)
        }

        var bridge: SourceSpanBridge { SourceSpanBridge(docId: docId, line: line, start: start, end: end, excerpt: excerpt) }
    }

    struct Triple: Codable {
        let source, relation, target: String
        let attributions: [Span]
    }

    let answer: String
    let tracePath: [Span]
    let matchedNodes: [String]
    let triples: [Triple]

    init(_ trace: QueryTraceBridge) {
        answer = trace.answer
        tracePath = trace.tracePath.map(Span.init)
        matchedNodes = trace.matchedNodes
        triples = trace.matchedTriples.map {
            Triple(source: $0.source, relation: $0.relation, target: $0.target, attributions: $0.attributions.map(Span.init))
        }
    }

    var trace: QueryTraceBridge {
        QueryTraceBridge(
            answer: answer, tracePath: tracePath.map(\.bridge), matchedNodes: matchedNodes,
            matchedTriples: triples.map {
                MatchedTripleBridge(
                    source: $0.source, relation: $0.relation, target: $0.target, attributions: $0.attributions.map(\.bridge))
            })
    }
}
