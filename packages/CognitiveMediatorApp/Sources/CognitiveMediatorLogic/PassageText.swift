// Turns a passage into text that is pleasant to read, and picks the part that answers a question.
import Foundation

/// The passage without page numbers and with the lines of a PDF joined back into paragraphs.
/// Other files keep their lines, as those may be lists, tables or code.
public func readableText(_ passage: DocumentChunk) -> String {
    guard passage.page != nil || passage.pages != nil else { return passage.text }
    var lines: [String] = []
    for page in passage.pages?.map(\.text) ?? [passage.text] {
        var part = page.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        part = Array(part.drop(while: \.isEmpty))
        while part.last?.isEmpty == true { part.removeLast() }
        // A number alone at the top or bottom of a page is the page's own, with or without a running title beside it.
        let edges = [0, 1, part.count - 2, part.count - 1]
        lines += part.enumerated().filter { !(edges.contains($0.offset) && $0.element.allSatisfy(\.isNumber)) }.map(\.element)
    }
    var paragraphs: [String] = []
    var isOpen = false
    for line in lines {
        guard let first = line.first else {
            isOpen = false
            continue
        }
        if isOpen, let last = paragraphs.popLast() {
            paragraphs.append(last + (last.hasSuffix("-") ? "" : " ") + line)
        } else if first.isLowercase, let last = paragraphs.last, let end = last.last, end.isLetter || end == "," {
            paragraphs[paragraphs.count - 1] = last + " " + line
        } else {
            paragraphs.append(line)
        }
        // A long line without an end was only broken by the edge of the page.
        isOpen = line.count >= 50 && !(line.last.map { ".!?:;。！？".contains($0) } ?? true)
    }
    return paragraphs.joined(separator: "\n")
}

private func isWhole(_ sentence: String) -> Bool {
    sentence.contains { $0.isLetter } && sentence.last.map { ".!?。！？\")”’".contains($0) } == true
}

/// The sentences of a text that say most about the question, or its first ones if none shares a word with it.
public func quote(from text: String, for question: String, limit: Int = 360) -> String {
    let asked = Set(searchTerms(question))
    var sentences: [(text: String, words: Set<String>)] = []
    text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
        let sentence = (sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !sentence.isEmpty { sentences.append((sentence, asked.intersection(searchTerms(sentence)))) }
    }
    // The passage may begin in the middle of a sentence.
    if sentences.count > 1, sentences[0].text.first?.isLowercase == true { sentences.removeFirst() }

    var best = (text: "", found: -1)
    for start in sentences.indices {
        // Starting a sentence early only helps if it says something about the question itself.
        if sentences[start].words.isEmpty && best.found >= 0 { continue }
        var end = start
        var length = sentences[start].text.count
        while end + 1 < sentences.count, length + sentences[end + 1].text.count < limit {
            end += 1
            length += sentences[end].text.count + 1
        }
        // Not ending on the number of a list item or on the heading of what comes next.
        while end > start, !isWhole(sentences[end].text) { end -= 1 }
        // A heading alone answers nothing.
        if best.found >= 0 && !isWhole(sentences[end].text) { continue }
        let said = sentences[start...end]
        let found = said.reduce(into: Set<String>()) { $0.formUnion($1.words) }.count
        if found > best.found { best = (said.map(\.text).joined(separator: " "), found) }
    }
    return best.text.count > limit * 2 ? best.text.prefix(limit * 2) + "…" : best.text
}
