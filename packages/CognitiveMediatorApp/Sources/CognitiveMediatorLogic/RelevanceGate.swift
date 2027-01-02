import Foundation

/// The lowest score at which a passage counts as covering a question.
public let relevanceMinScore = 0.76

/// Similarity scores differ by embedding model, so the limits and the query form do too.
public struct EmbeddingProfile {
    public let queryPrefix: String
    public let minScore: Double
    /// The share of the question's words that makes a passage count even when its score is lower.
    public let minCoverage: Double
}

public func embeddingProfile(for model: String) -> EmbeddingProfile {
    let name = model.lowercased()
    // shortcut: measured with Qwen3 0.6B on 303 real questions (0.37 and up) and 27 off-topic ones (0.335 at most).
    // Re-measure for the larger ones if answers are refused or off-topic.
    if name.contains("qwen3") && name.contains("embed") {
        return EmbeddingProfile(
            queryPrefix: "Instruct: Given a search query, retrieve relevant passages that answer the query\nQuery:",
            minScore: 0.335, minCoverage: 0.99)
    }
    // What counts as a high score is unknown for other models, so the words decide as they do without a model.
    return EmbeddingProfile(queryPrefix: "", minScore: relevanceMinScore, minCoverage: wordsMinCoverage)
}

/// The documents whose chunks get a ranking boost. Boosting all of them only lowers the bar.
public func boostedDocIds(preferred: Set<String>, searched: Set<String>) -> Set<String> {
    preferred.isSuperset(of: searched) ? [] : preferred
}
