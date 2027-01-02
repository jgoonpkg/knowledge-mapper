// Ranks passages for a question by their words and, when an embedding model is running, by meaning.
import Accelerate
import Foundation

/// The passages and what search needs to know about them, worked out once per change to the library.
public struct PassageIndex: Sendable {
    public let passages: [DocumentChunk]
    let keywords: KeywordIndex
    /// Contents pages and indexes name every topic but explain none.
    let demoted: Set<Int>

    public init(_ passages: [DocumentChunk]) {
        keywords = KeywordIndex(passages.map(\.text))
        demoted = demotedPassages(passages)
        self.passages = passages
    }
}

public struct PassageSearchResult: Sendable {
    /// Positions of the passages to show, best first.
    public var best: [Int] = []
    /// Passages right beside the best ones, which often finish what those began.
    public var beside: [Int] = []
    /// False if the library does not seem to cover the question. `best` then holds the closest passages.
    public var isCovered = false
    /// How close the best passage is: by meaning if a model was used, else the share of the question's words it has.
    public var topScore: Double?
    /// The same for each document, closest first.
    public var documents: [(id: String, score: Double)] = []
}

/// How much the words count against the meaning. The most that helped on manuals and science questions without
/// hurting on everyday money questions, which often use other words than their answers.
private let keywordWeight = 0.2
/// The share of a question's words one passage must have when there is no model to ask.
public let wordsMinCoverage = 0.4
private let namedDocumentBoost = 0.1
private let contentsPenalty = 0.2

/// - Parameters:
///   - similarity: each passage's closeness in meaning. Nil without a model, and for passages not indexed yet.
///   - minSimilarity: how close a passage must be to count as covering the question.
///   - minCoverage: the share of the question's words that also makes it count, for passages the model has read.
///   - scope: the documents to search.
///   - named: documents the question itself points to, which come first among equals.
///   - anyway: gives the closest passages even if they do not seem to cover the question.
public func searchPassages(
    _ question: String, in index: PassageIndex, similarity: [Double?], minSimilarity: Double,
    minCoverage: Double = wordsMinCoverage, scope: Set<String>, named: Set<String> = [], anyway: Bool = false
) -> PassageSearchResult {
    let passages = index.passages
    var result = PassageSearchResult()
    let searched = passages.indices.filter { scope.contains(passages[$0].docId) }
    guard !searched.isEmpty else { return result }

    let words = index.keywords.scores(for: question)
    let coverage = index.keywords.coverage(of: question)
    let known = searched.compactMap { similarity[$0] }
    let usesMeaning = !known.isEmpty
    let (lowest, highest) = (known.min() ?? 0, known.max() ?? 0)
    let mostWords = searched.map { words[$0] }.max() ?? 0
    let boosted = boostedDocIds(preferred: named, searched: scope)

    func rank(_ passage: Int) -> Double {
        let wordShare = mostWords > 0 ? words[passage] / mostWords : 0
        var rank = wordShare
        // A passage the model has not read yet is judged by its words alone.
        if let closeness = similarity[passage] {
            let meaning = highest > lowest ? (closeness - lowest) / (highest - lowest) : 1
            rank = (1 - keywordWeight) * meaning + keywordWeight * wordShare * coverage[passage]
        }
        if boosted.contains(passages[passage].docId) { rank += namedDocumentBoost }
        if index.demoted.contains(passage) { rank -= contentsPenalty }
        return rank
    }
    var ranked: [(passage: Int, rank: Double)] = []
    for passage in searched where usesMeaning || words[passage] > 0 { ranked.append((passage, rank(passage))) }
    ranked.sort { $0.rank == $1.rank ? $0.passage < $1.passage : $0.rank > $1.rank }
    guard let first = ranked.first else { return result }

    func closeness(_ passage: Int) -> Double { usesMeaning ? similarity[passage] ?? 0 : coverage[passage] }
    for passage in searched {
        let id = passages[passage].docId
        let score = closeness(passage)
        if let at = result.documents.firstIndex(where: { $0.id == id }) {
            result.documents[at].score = max(result.documents[at].score, score)
        } else {
            result.documents.append((id, score))
        }
    }
    result.documents.sort { $0.score > $1.score }
    result.topScore = result.documents.first?.score
    result.isCovered =
        usesMeaning && highest >= minSimilarity
        || searched.contains { coverage[$0] >= (similarity[$0] == nil ? wordsMinCoverage : minCoverage) }
    guard result.isCovered || anyway else {
        result.best = ranked.prefix(4).map(\.passage)
        return result
    }

    // Several editions of one book say the same thing, so no document may crowd out the others.
    var taken: [String: Int] = [:]
    for (passage, rank) in ranked where result.best.count < 8 && (rank >= first.rank * 0.5 || searched.count <= 8) {
        let id = passages[passage].docId
        guard scope.count == 1 || taken[id, default: 0] < 4 else { continue }
        taken[id, default: 0] += 1
        result.best.append(passage)
    }
    for seed in result.best.prefix(2) {
        for next in [seed - 1, seed + 1, seed + 2] where passages.indices.contains(next) {
            guard passages[next].docId == passages[seed].docId, !index.demoted.contains(next) else { continue }
            if !result.best.contains(next) && !result.beside.contains(next) { result.beside.append(next) }
        }
    }
    return result
}

/// The closeness of each vector to the question's, from -1 to 1. Nil where there is no vector of the same size.
public func similarities(of vectors: [[Float]?], to question: [Float]) -> [Double?] {
    func length(_ vector: [Float]) -> Float { vDSP.sumOfSquares(vector).squareRoot() }
    let asked = length(question)
    return vectors.map { vector in
        guard let vector, vector.count == question.count, asked > 0 else { return nil }
        let size = length(vector)
        return size > 0 ? Double(vDSP.dot(vector, question) / (size * asked)) : nil
    }
}
