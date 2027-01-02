// Finds passages by their words (BM25). Needs no model or server and works in any language.
import Foundation

/// Words too common to say what a question is about.
private let commonWords: Set<String> = Set(
    """
    a an the and or but if of to in on at by for from with as is are was were be been being am do does did done have has had having \
    i me my mine you your yours he she it its we our us they them their this that these those there here what which who whom whose \
    when where why how can could will would shall should may might must no nor so than then too very just also any some all each \
    other own same such into onto out up down over under about between s t ll re ve don
    """.split(separator: " ").map(String.init))

/// Scripts written without spaces between words: Thai, Lao, Khmer, kana, Chinese characters.
private func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF: true
    default: false
    }
}

/// "recordings", "recording" and "recorded" all become "record". English endings only; other words stay whole.
private func stem(_ word: String) -> String {
    guard word.utf8.count > 3, word.utf8.allSatisfy({ $0 < 128 }) else { return word }
    var letters = Array(word.utf8)
    func cut(_ endings: [(String, String)]) {
        for (ending, replacement) in endings
        where letters.count - ending.utf8.count >= 3 && letters.suffix(ending.utf8.count) == Array(ending.utf8)[...] {
            letters.removeLast(ending.utf8.count)
            letters += Array(replacement.utf8)
            return
        }
    }
    // Plurals first, so "recordings" loses both endings. "glass" and "bus" are not plurals.
    if !"su".utf8.contains(letters[letters.count - 2]) { cut([("ies", "y"), ("es", ""), ("s", "")]) } else { cut([("sses", "ss")]) }
    cut([("ing", ""), ("edly", ""), ("ed", "")])
    // "planned" to "plan", but "call" stays.
    if letters.count > 3, let last = letters.last, last == letters[letters.count - 2], !"lsz".utf8.contains(last) { letters.removeLast() }
    if letters.count > 3, letters.last == UInt8(ascii: "e") { letters.removeLast() }
    return String(decoding: letters, as: UTF8.self)
}

/// The words of a text as search compares them: no case, accents, common words or English endings.
/// Scripts without spaces give overlapping pairs of characters instead.
func searchTerms(_ text: String) -> [String] {
    var terms: [String] = []
    var word = String.UnicodeScalarView()
    var previous: Unicode.Scalar?
    func finish() {
        guard !word.isEmpty else { return }
        let found = String(word)
        if !commonWords.contains(found) { terms.append(stem(found)) }
        word = String.UnicodeScalarView()
    }
    for scalar in text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars {
        if isUnspaced(scalar) {
            finish()
            if let previous { terms.append(String(previous) + String(scalar)) }
            previous = scalar
            continue
        }
        previous = nil
        if scalar.properties.isAlphabetic || scalar.properties.numericType != nil { word.append(scalar) } else { finish() }
    }
    finish()
    return terms
}

public struct KeywordIndex: Sendable {
    private struct Posting {
        let passage: Int
        let count: Double
    }

    private var postings: [String: [Posting]] = [:]
    /// Long passages repeat words by chance, so their counts weigh less.
    private var lengthPenalty: [Double] = []

    public init(_ passages: [String]) {
        var lengths: [Double] = []
        for (index, text) in passages.enumerated() {
            let terms = searchTerms(text)
            lengths.append(Double(terms.count))
            for (term, count) in Dictionary(terms.map { ($0, 1.0) }, uniquingKeysWith: +) {
                postings[term, default: []].append(Posting(passage: index, count: count))
            }
        }
        let average = max(lengths.reduce(0, +) / Double(max(lengths.count, 1)), 1)
        lengthPenalty = lengths.map { 1.2 * (0.25 + 0.75 * $0 / average) }
    }

    private func rarity(_ term: String) -> Double {
        let found = Double(max(1, postings[term]?.count ?? 0))
        return log(1 + (Double(lengthPenalty.count) - found + 0.5) / (found + 0.5))
    }

    /// One score per passage, 0 where no word of the question appears.
    public func scores(for question: String) -> [Double] {
        var scores = [Double](repeating: 0, count: lengthPenalty.count)
        for term in Set(searchTerms(question)) {
            let weight = rarity(term)
            for posting in postings[term] ?? [] {
                scores[posting.passage] += weight * posting.count * 2.2 / (posting.count + lengthPenalty[posting.passage])
            }
        }
        return scores
    }

    /// How much of the question each passage speaks of, 0 to 1. Rare words count for more.
    public func coverage(of question: String) -> [Double] {
        var covered = [Double](repeating: 0, count: lengthPenalty.count)
        // In a library of a few passages every word found is "common", so rarity may not decide alone.
        let weights = Set(searchTerms(question)).map { ($0, 1 + rarity($0)) }
        let total = weights.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return covered }
        for (term, weight) in weights {
            for posting in postings[term] ?? [] { covered[posting.passage] += weight / total }
        }
        return covered
    }
}
