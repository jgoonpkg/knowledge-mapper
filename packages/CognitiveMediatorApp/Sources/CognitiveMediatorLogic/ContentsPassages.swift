import CognitiveMediatorCore
// Passages shaped like a table of contents or an index. Judged by layout only, never by wording.
import Foundation

/// True when most lines are entries of a contents list: page numbers after dot leaders or in a
/// column, or numbered headings. Each kind only counts if its numbers run the way a contents
/// list's do, so prices, readings and measurements are not mistaken for one.
public func isContentsLike(_ text: String) -> Bool {
    let lines = text.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard lines.count >= 6 else { return false }

    var leaderPages: [Int] = []
    var columnPages: [Int] = []
    var headings: [[Int]] = []
    for line in lines {
        if let leader = line.range(of: #"(\.{3,}|…|(\. ){3,})\s*\d+"#, options: .regularExpression) {
            let digits = String(line[leader].reversed().prefix { $0.isNumber }.reversed())
            leaderPages.append(Int(digits) ?? 0)
        } else if line.count < 90, line.last.map({ !".,;:!?".contains($0) }) == true,
            let number = line.range(of: #"^\d{1,3}(\.\d{1,3})+(?=\.?\s+\p{Lu}\p{L})"#, options: .regularExpression)
        {
            headings.append(line[number].split(separator: ".").compactMap { Int($0) })
        } else if line.count <= 4, let number = Int(line) {
            columnPages.append(number)
        }
    }

    // Page numbers only go up.
    func rising(_ numbers: [Int]) -> Bool {
        zip(numbers, numbers.dropFirst()).filter { $0 <= $1 }.count * 10 >= (numbers.count - 1) * 9
    }
    var entries = 0
    if !leaderPages.isEmpty, rising(leaderPages) { entries += leaderPages.count }
    if columnPages.count >= 4, rising(columnPages) { entries += columnPages.count }
    if headings.count >= 3 {
        let pairs = Array(zip(headings, headings.dropFirst()))
        let ordered = pairs.filter { $0.0.lexicographicallyPrecedes($0.1) }.count
        // Neighbouring headings mostly belong to one chapter; 1.5, 2.5, 3.5 is a list of figures.
        let together = pairs.filter { $0.0.first == $0.1.first }.count
        if ordered * 10 >= pairs.count * 9 && together * 2 >= pairs.count { entries += headings.count }
    }
    return entries * 10 >= lines.count * 6
}

/// Positions of the passages to rank lower: contents-like ones in a document that is mostly
/// something else. A document that is largely lists keeps them all as they are.
public func demotedPassages(_ chunks: [DocumentChunk]) -> Set<Int> {
    var total: [String: Int] = [:]
    var flagged: [String: [Int]] = [:]
    for (index, chunk) in chunks.enumerated() {
        total[chunk.docId, default: 0] += 1
        if isContentsLike(chunk.text) { flagged[chunk.docId, default: []].append(index) }
    }
    return Set(flagged.filter { $0.value.count * 2 < total[$0.key, default: 0] }.values.joined())
}
