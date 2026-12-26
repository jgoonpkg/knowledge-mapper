// Tidies the citations in a finished answer. Nothing here changes what the model is asked.
import Foundation

/// Removes citations that name no passage the model was given, drops list lines that repeat one,
/// and trims a citation cut off at the end. `given` is all the text the model had.
public func checkedCitations(_ answer: String, given: String, titles: [String]) -> (text: String, removed: Int) {
    let bracket = #"\[[^\[\]\n]+\]"#
    func normal(_ citation: Substring) -> String {
        citation.lowercased().filter { !$0.isWhitespace && $0 != "[" && $0 != "]" }
    }
    func matches(_ pattern: String, in text: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        var from = text.startIndex
        while let range = text.range(of: pattern, options: .regularExpression, range: from..<text.endIndex) {
            found.append(range)
            from = range.upperBound
        }
        return found
    }
    let known = Set(matches(bracket, in: given).map { normal(given[$0]) })
    let names = Set(titles.map { normal($0[...]) })
    // Only brackets that are plainly citations are judged; "[Ctrl]" and the like are left alone.
    func isCitation(_ part: Substring) -> Bool {
        part.range(of: #"·\s*(p\.|line)\s*\d+"#, options: .regularExpression) != nil
            || names.contains(normal(part))
            || ["graphtriples", "evidencespans", "semanticexcerpts"].contains { normal(part).hasPrefix($0) }
    }

    var removed = 0
    var listed: Set<String> = []
    var lines: [String] = []
    var source = answer
    // An answer that hit the length limit can stop inside a citation.
    if let cut = source.range(of: #"\[[^\]\n]*$"#, options: .regularExpression) {
        source.removeSubrange(cut)
        removed += 1
    }
    for original in source.components(separatedBy: "\n") {
        var line = original
        for range in matches(bracket, in: original).reversed() {
            let parts = original[range].dropFirst().dropLast().split(separator: ";")
            guard parts.contains(where: isCitation) else { continue }
            let kept = parts.filter { !isCitation($0) || known.contains(normal($0)) }
            guard kept.count < parts.count else { continue }
            removed += parts.count - kept.count
            let replacement = kept.isEmpty ? "" : "[" + kept.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "; ") + "]"
            line.replaceSubrange(range, with: replacement)
        }
        if line != original {
            line = line.replacingOccurrences(of: #"(?<=\S) +(?=[.,;:]|$)"#, with: "", options: .regularExpression)
        }
        let bare = line.trimmingCharacters(in: .whitespaces)
        // A line that was only a list marker and a citation.
        if (line != original || bare != original) && ["", "-", "*", "•"].contains(bare)
            && !original.trimmingCharacters(in: .whitespaces).isEmpty
        {
            continue
        }
        if bare.range(of: #"^([-*•]|\d+\.)\s*\[[^\[\]]+\]$"#, options: .regularExpression) != nil {
            let citation = normal(bare.drop { $0 != "[" })
            if !listed.insert(citation).inserted {
                removed += 1
                continue
            }
        }
        lines.append(line)
    }
    // A "Sources:" heading with nothing left under it.
    while let last = lines.last?.trimmingCharacters(in: .whitespaces),
        last.isEmpty
            || last.range(of: #"^[#*\s]*(sources|citations|references)[*\s:]*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    {
        lines.removeLast()
    }
    return (lines.joined(separator: "\n"), removed)
}
