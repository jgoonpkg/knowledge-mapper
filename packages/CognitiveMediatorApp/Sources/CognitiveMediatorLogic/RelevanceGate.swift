import Foundation

public struct ScoredChunkInput {
    public let index: Int
    public let docId: String
    public let docTitle: String
    public let score: Double

    public init(index: Int, docId: String, docTitle: String, score: Double) {
        self.index = index
        self.docId = docId
        self.docTitle = docTitle
        self.score = score
    }
}

public struct DocRelevanceDecision: Identifiable {
    public var id: String { docId }
    public let docId: String
    public let docTitle: String
    public let topScore: Double
    public let zScore: Double
    public let passed: Bool
}

public struct RelevanceGateResult {
    public let passed: Bool
    public let decisions: [DocRelevanceDecision]
    public let keptDocIds: Set<String>
    public let topScore: Double?
    public let topZScore: Double?
}

/// The lowest score at which a passage counts as covering a question.
public let relevanceMinScore = 0.76

/// Similarity scores differ by embedding model, so the limits and the query form do too.
public struct EmbeddingProfile {
    public let queryPrefix: String
    public let minScore: Double
    public let excerptFloor: Double
}

public func embeddingProfile(for model: String) -> EmbeddingProfile {
    let name = model.lowercased()
    // shortcut: limits measured on a few questions with Qwen3 0.6B, re-measure if answers are refused or off-topic.
    if name.contains("qwen3") && name.contains("embed") {
        return EmbeddingProfile(
            queryPrefix: "Instruct: Given a search query, retrieve relevant passages that answer the query\nQuery:",
            minScore: 0.27, excerptFloor: 0.2)
    }
    return EmbeddingProfile(queryPrefix: "", minScore: relevanceMinScore, excerptFloor: 0.35)
}

public func evaluateRelevanceGate(
    scoredChunks: [ScoredChunkInput],
    minAbsoluteScore: Double = relevanceMinScore,
    minZScore: Double = 2.5,
    maxDocs: Int = 3,
    priorDocIds: Set<String> = []
) -> RelevanceGateResult {
    guard !scoredChunks.isEmpty else {
        return RelevanceGateResult(passed: false, decisions: [], keptDocIds: [], topScore: nil, topZScore: nil)
    }

    let n = Double(scoredChunks.count)
    let globalMean = scoredChunks.reduce(0.0) { $0 + $1.score } / n
    let globalVar = scoredChunks.reduce(0.0) { $0 + pow($1.score - globalMean, 2) } / n
    let globalStd = max(sqrt(globalVar), 0.02)

    var byDoc: [String: (title: String, scores: [Double])] = [:]
    for c in scoredChunks {
        var entry = byDoc[c.docId] ?? (c.docTitle, [])
        entry.scores.append(c.score)
        byDoc[c.docId] = entry
    }

    var decisions: [DocRelevanceDecision] = []
    for (docId, entry) in byDoc {
        guard let top = entry.scores.max() else { continue }
        let useDocStats = entry.scores.count >= 8
        let mean: Double
        let std: Double
        if useDocStats {
            let m = entry.scores.reduce(0.0, +) / Double(entry.scores.count)
            let v = entry.scores.reduce(0.0) { $0 + pow($1 - m, 2) } / Double(entry.scores.count)
            mean = m
            std = max(sqrt(v), 0.02)
        } else {
            mean = globalMean
            std = globalStd
        }
        let z = (top - mean) / std
        // A z-score is at most sqrt(n - 1), so below 8 passages none could stand out enough.
        let ok = top >= minAbsoluteScore && (scoredChunks.count < 8 || z >= minZScore)
        decisions.append(DocRelevanceDecision(docId: docId, docTitle: entry.title, topScore: top, zScore: z, passed: ok))
    }

    decisions.sort { $0.topScore > $1.topScore }
    let passing = decisions.filter { $0.passed }
    let prioritized = passing.filter { priorDocIds.contains($0.docId) } + passing.filter { !priorDocIds.contains($0.docId) }
    let kept = Set(prioritized.prefix(maxDocs).map { $0.docId })
    return RelevanceGateResult(
        passed: !kept.isEmpty,
        decisions: decisions,
        keptDocIds: kept,
        topScore: decisions.first?.topScore,
        topZScore: decisions.first?.zScore
    )
}

/// The documents whose chunks get a ranking boost. Boosting all of them only lowers the bar.
public func boostedDocIds(preferred: Set<String>, searched: Set<String>) -> Set<String> {
    preferred.isSuperset(of: searched) ? [] : preferred
}
