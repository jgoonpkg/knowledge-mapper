import Foundation

public func stripTOCLines(_ pageText: String) -> String? {
    let lines = pageText.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return nil }

    var tocLike = 0
    var kept: [String] = []
    for line in lines {
        let hasDotLeader = line.contains("...") || line.contains("…")
        let parts = line.split(separator: " ")
        let endsWithPageNum = parts.count >= 2 && parts.last!.allSatisfy(\.isNumber)
        if hasDotLeader || endsWithPageNum {
            tocLike += 1
        }
        // Outside a contents page, only "Title ..... 12" is removed: prose may end in a number.
        if line.range(of: #"(\.{3,}|…|(\. ){3,})\s*\d+$"#, options: .regularExpression) == nil {
            kept.append(line)
        }
    }
    // Skip page if most lines look like a Table of Contents
    if Double(tocLike) / Double(lines.count) > 0.45 {
        return nil
    }
    return kept.isEmpty ? nil : kept.joined(separator: "\n")
}

public func buildChunks(docId: String, docTitle: String, content: String, targetSize: Int = 1000, overlap: Int = 150) -> [DocumentChunk] {
    let blocks = content.components(separatedBy: "\n\n")
    var chunks: [DocumentChunk] = []
    var buffer = ""
    var currentPage: Int? = nil
    // Page where the buffer's new (non-overlap) text starts; currentPage may already be ahead.
    var bufferPage: Int? = nil
    var chunkIndex = 0

    func flush(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 30 else { return }
        chunks.append(
            DocumentChunk(
                id: "\(docId)#\(chunkIndex)",
                docId: docId,
                docTitle: docTitle,
                page: bufferPage,
                text: trimmed,
                embedding: nil
            ))
        chunkIndex += 1
    }

    for rawBlock in blocks {
        var block = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.isEmpty else { continue }

        if block.hasPrefix("[Page "), let endBracket = block.firstIndex(of: "]") {
            let numStr = block[block.index(block.startIndex, offsetBy: 6)..<endBracket]
            if let p = Int(numStr) { currentPage = p }
            block = String(block[block.index(after: endBracket)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !block.isEmpty else { continue }
        }

        if !buffer.isEmpty && (buffer.count + block.count + 2) > targetSize {
            flush(buffer)
            let tailStart = buffer.count > overlap ? wordBoundary(buffer, at: buffer.count - overlap, forward: true) : buffer.startIndex
            let tail = String(buffer[tailStart...])
            buffer = tail + "\n\n" + block
            bufferPage = currentPage
        } else {
            if buffer.isEmpty { bufferPage = currentPage }
            buffer = buffer.isEmpty ? block : (buffer + "\n\n" + block)
        }

        while buffer.count > Int(Double(targetSize) * 1.4) {
            let cutEnd = wordBoundary(buffer, at: targetSize, forward: false)
            let cut = String(buffer[..<cutEnd])
            flush(cut)
            let dropCount = max(1, targetSize - overlap)
            let nextStart = wordBoundary(buffer, at: dropCount, forward: true)
            buffer = String(buffer[nextStart...])
        }
    }
    if !buffer.isEmpty { flush(buffer) }
    return chunks
}

public func cosineSimFloat(_ a: [Float], _ b: [Float]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return -1 }
    var dot: Float = 0
    var na: Float = 0
    var nb: Float = 0
    for i in 0..<a.count {
        dot += a[i] * b[i]
        na += a[i] * a[i]
        nb += b[i] * b[i]
    }
    let denom = sqrt(Double(na)) * sqrt(Double(nb))
    return denom > 0 ? Double(dot) / denom : -1
}

public func cosineSim(_ a: [Double], _ b: [Double]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return -1 }
    var dot = 0.0
    var na = 0.0
    var nb = 0.0
    for i in 0..<a.count {
        dot += a[i] * b[i]
        na += a[i] * a[i]
        nb += b[i] * b[i]
    }
    let denom = sqrt(na) * sqrt(nb)
    return denom > 0 ? dot / denom : -1
}

/// Returns an index snapped to a whitespace boundary so chunks never start or end mid-word.
/// Text with no whitespace nearby, such as Chinese or Japanese, is cut where asked.
func wordBoundary(_ s: String, at offset: Int, forward: Bool) -> String.Index {
    let clamped = min(max(offset, 0), s.count)
    let idx = s.index(s.startIndex, offsetBy: clamped)
    if idx == s.startIndex || idx == s.endIndex { return idx }
    var i = idx
    for _ in 0..<100 {
        if forward {
            if i == s.endIndex { return i }
            if s[i].isWhitespace { return s.index(after: i) }
            i = s.index(after: i)
        } else {
            if i == s.startIndex || s[s.index(before: i)].isWhitespace { return i }
            i = s.index(before: i)
        }
    }
    return idx
}

/// The `[Page N]` section containing a 1-based line number, or nil if no header precedes it.
public func pageNumber(atLine line: Int, in content: String) -> Int? {
    guard line > 0 else { return nil }
    for text in content.components(separatedBy: "\n").prefix(line).reversed() {
        let header = text.trimmingCharacters(in: .whitespaces)
        if header.hasPrefix("[Page "), header.hasSuffix("]"), let page = Int(header.dropFirst(6).dropLast()) {
            return page
        }
    }
    return nil
}

/// Source label for graph evidence, in the same form as excerpt labels.
public func evidenceLabel(docId: String, line: Int, docs: [StoredDocument]) -> String {
    guard let doc = docs.first(where: { $0.id == docId }) else { return "[\(docId) · line \(line)]" }
    if let page = pageNumber(atLine: line, in: doc.content) { return "[\(doc.title) · p.\(page)]" }
    return "[\(doc.title) · line \(line)]"
}

/// Graph triples ("source -relation-> target") with an end that the text mentions.
public func groundedTriples(_ triples: [String], in text: String) -> [String] {
    let haystack = text.lowercased()
    return triples.filter { triple in
        guard let relationStart = triple.range(of: " -"),
            let relationEnd = triple.range(of: "-> ", options: .backwards),
            relationStart.upperBound <= relationEnd.lowerBound
        else { return false }
        return [triple[..<relationStart.lowerBound], triple[relationEnd.upperBound...]].contains { end in
            let name = end.trimmingCharacters(in: .whitespaces).lowercased()
            return name.count >= 3 && haystack.contains(name)
        }
    }
}
