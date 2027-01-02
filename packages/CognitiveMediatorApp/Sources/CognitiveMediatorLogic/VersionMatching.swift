import Foundation
import Synchronization

// Finds which documents a question means when several versions of something are loaded.
// Names and numbers come from the documents themselves; no products are listed here.

private struct NameNumber: Hashable {
    let name: String
    let number: String
    var major: Substring { number.prefix { $0 != "." } }
}

/// Words that may sit between a name and its number, as in "Reference Manual Version 9".
private let transparentWords: Set<String> = ["v", "version", "manual", "reference", "guide", "user", "edition"]

/// A number after one of these is not a version.
private let blockingWords: Set<String> = [
    "the", "an", "of", "to", "in", "on", "at", "for", "and", "or", "with", "by", "is", "vs",
    "chapter", "section", "page", "figure", "fig", "table", "part", "step", "volume", "copyright",
    "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
]

private func tokens(_ line: String) -> [String] {
    var result: [String] = []
    let lower = line.lowercased()
    var start = lower.startIndex
    while let range = lower.range(of: #"\d+(\.\d+)*|\p{L}+"#, options: .regularExpression, range: start..<lower.endIndex) {
        result.append(String(lower[range]))
        start = range.upperBound
    }
    return result
}

private func isNumber(_ token: String) -> Bool { token.first?.isNumber == true }

/// Pairs on one line of a filename or cover: each number with up to two names before it.
private func declaredPairs(_ words: [String]) -> [NameNumber] {
    var pairs: [NameNumber] = []
    for (i, number) in words.enumerated() where isNumber(number) {
        var found = 0
        for word in words[..<i].reversed() {
            if transparentWords.contains(word) { continue }
            if isNumber(word) || blockingWords.contains(word) || word.count < 2 || found == 2 { break }
            pairs.append(NameNumber(name: word, number: number))
            found += 1
        }
    }
    return pairs
}

/// Pairs in a question: only the word right before a number, plus "Live 8 and 12".
private func questionPairs(_ question: String) -> [NameNumber] {
    let words = tokens(question).filter { $0 != "v" && $0 != "version" }
    var pairs: [NameNumber] = []
    for (i, number) in words.enumerated() where isNumber(number) && i > 0 {
        let previous = words[i - 1]
        if ["and", "or", "vs", "versus"].contains(previous), let name = pairs.last?.name {
            pairs.append(NameNumber(name: name, number: number))
        } else if !isNumber(previous) {
            pairs.append(NameNumber(name: previous, number: number))
        }
    }
    return pairs
}

/// The opening of the first two pages, where a document usually names itself.
private func coverLines(_ content: String) -> [String] {
    var pages: [Substring] = []
    var start = content.startIndex
    while pages.count < 2, let header = content.range(of: #"\[Page \d+\]"#, options: .regularExpression, range: start..<content.endIndex) {
        let next = content.range(of: "[Page ", range: header.upperBound..<content.endIndex)?.lowerBound ?? content.endIndex
        pages.append(content[header.upperBound..<next].prefix(600))
        start = header.upperBound
    }
    if pages.isEmpty { pages = [content.prefix(600)] }
    return pages.flatMap { $0.components(separatedBy: .newlines) }
}

/// For each name, the version the text uses with it far more than any other, if there is one.
private func dominantVersions(of names: Set<String>, in content: String) -> [NameNumber] {
    guard !names.isEmpty else { return [] }
    let pattern = "\\b(\(names.sorted().joined(separator: "|")))[\\s_-]*([0-9]{1,2})\\b"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
    let text = content as NSString
    var counts: [String: [String: Int]] = [:]
    regex.enumerateMatches(in: content, range: NSRange(location: 0, length: text.length)) { match, _, _ in
        guard let match else { return }
        let name = text.substring(with: match.range(at: 1)).lowercased()
        counts[name, default: [:]][text.substring(with: match.range(at: 2)), default: 0] += 1
    }
    return counts.compactMap { name, numbers in
        let ranked = numbers.sorted { $0.value > $1.value }
        guard let top = ranked.first, top.value >= 3, top.value >= 2 * (ranked.dropFirst().first?.value ?? 0) else { return nil }
        return NameNumber(name: name, number: top.key)
    }
}

private struct VersionIndex {
    var pairs: [String: Set<NameNumber>] = [:]
    var titleNames: Set<String> = []
    /// Names that appear with different numbers in different documents.
    var familyNames: Set<String> = []

    init(docs: [StoredDocument]) {
        var covers: [String: [[String]]] = [:]
        for doc in docs {
            let title = declaredPairs(tokens(doc.title))
            titleNames.formUnion(title.map(\.name))
            let cover = coverLines(doc.content).map(tokens)
            covers[doc.id] = cover
            pairs[doc.id] = Set(title + cover.flatMap(declaredPairs))
        }

        // A filename and cover may not tie a name to a number (the cover line can be lost on
        // import), so also use what the text itself says about names other documents declare.
        let declared = pairs
        for doc in docs {
            let own = Set((declared[doc.id] ?? []).map(\.name))
            let others = Set(declared.filter { $0.key != doc.id }.values.flatMap { $0 }.map(\.name))
            let inferred = dominantVersions(of: others.subtracting(own), in: doc.content)
            pairs[doc.id]?.formUnion(inferred)
            // "Ableton 9" should work when the cover names Ableton and the text says "Live 9".
            let coverWords = Set((covers[doc.id] ?? []).flatMap { $0 })
            for name in others.subtracting(own).intersection(coverWords) {
                for pair in inferred { pairs[doc.id]?.insert(NameNumber(name: name, number: pair.number)) }
            }
        }

        var majors: [String: [Substring: Set<String>]] = [:]
        for (id, found) in pairs {
            for pair in found { majors[pair.name, default: [:]][pair.major, default: []].insert(id) }
        }
        familyNames = Set(majors.filter { $0.value.count > 1 && Set($0.value.values).count > 1 }.keys)
    }
}

/// The index of the library last asked about. Building it reads every document, which takes half a second for a few manuals.
private let lastIndex = Mutex<(docs: [StoredDocument], index: VersionIndex)?>(nil)

private func versionIndex(for docs: [StoredDocument]) -> VersionIndex {
    lastIndex.withLock { last in
        if let last, last.docs == docs { return last.index }
        let index = VersionIndex(docs: docs)
        last = (docs, index)
        return index
    }
}

private func matches(_ question: String, _ index: VersionIndex) -> Set<String> {
    let asked = questionPairs(question).filter { index.titleNames.contains($0.name) || index.familyNames.contains($0.name) }
    return Set(
        index.pairs.filter { _, found in
            asked.contains { want in
                found.contains { $0.name == want.name && ($0.number == want.number || $0.number.hasPrefix(want.number + ".")) }
            }
        }.keys)
}

/// Documents whose name and version the question states. Empty if it names no loaded version.
public func matchVersionedDocuments(question: String, docs: [StoredDocument]) -> Set<String> {
    matches(question, versionIndex(for: docs))
}

/// The question without the names and versions that `matchVersionedDocuments` goes by, as in "tempo in Live 12".
/// Once they have picked the documents they only draw the search to passages that name the product.
public func withoutVersions(_ question: String, docs: [StoredDocument]) -> String {
    let index = versionIndex(for: docs)
    guard !matches(question, index).isEmpty else { return question }
    var rest = question
    for pair in questionPairs(question) where index.titleNames.contains(pair.name) || index.familyNames.contains(pair.name) {
        let before = #"(\b(in|on|for|with|using|from|of)\s+)?\b"#
        let number = NSRegularExpression.escapedPattern(for: pair.number)
        // "Live 8 and 12" names two.
        let more = #"(\s*(,|and|or|vs\.?|versus)\s+\d+(\.\d+)*)*(?![\w.]*\d)"#
        rest = rest.replacingOccurrences(
            of: "\(before)\(pair.name)[\\s_-]*(v|version)?[\\s.]*\(number)\(more)", with: " ",
            options: [.regularExpression, .caseInsensitive])
    }
    return searchTerms(rest).isEmpty ? question : rest.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// Documents the question points to, by stated version, version family or distinctive title word.
public func matchDocumentTitles(question: String, docs: [StoredDocument]) -> Set<String> {
    let index = versionIndex(for: docs)
    let versioned = matches(question, index)
    if !versioned.isEmpty { return versioned }

    let asked = Set(tokens(question)).intersection(index.familyNames)
    var matched = Set(index.pairs.filter { _, found in found.contains { asked.contains($0.name) } }.keys)

    let q = question.lowercased()
    let titleWords = docs.map { doc in
        (doc.id, Set(doc.title.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)))
    }
    for (id, words) in titleWords {
        let distinctive = words.filter { word in
            word.count >= 4 && word != "manual" && word != "english" && !index.familyNames.contains(word)
                && titleWords.filter { $0.1.contains(word) }.count == 1
        }
        if distinctive.contains(where: { q.contains($0) }) { matched.insert(id) }
    }
    return matched
}
