// Display-only helpers. Nothing here feeds parsing or retrieval.
import CoreGraphics
import Foundation

// MARK: - Markdown

public enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// A list line: `marker` is "•" or a number such as "2.".
    case item(marker: String, depth: Int, text: String)
    case code(String)
}

/// Splits an answer into blocks. Inline styles (bold, code) are left in the text.
public func markdownBlocks(_ source: String) -> [MarkdownBlock] {
    var blocks: [MarkdownBlock] = []
    var paragraph: [String] = []
    var code: [String]? = nil

    func flush() {
        if !paragraph.isEmpty { blocks.append(.paragraph(balanced(paragraph.joined(separator: "\n")))) }
        paragraph = []
    }

    for line in source.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if let open = code {
                blocks.append(.code(open.joined(separator: "\n")))
                code = nil
            } else {
                flush()
                code = []
            }
            continue
        }
        if code != nil {
            code?.append(line)
            continue
        }
        if trimmed.isEmpty {
            flush()
        } else if let match = trimmed.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
            flush()
            let level = trimmed.prefix { $0 == "#" }.count
            blocks.append(.heading(level: level, text: balanced(String(trimmed[match.upperBound...]))))
        } else if let match = trimmed.range(of: #"^([-*+•]|\d{1,3}[.)])\s+"#, options: .regularExpression) {
            flush()
            let raw = trimmed[match].trimmingCharacters(in: .whitespaces)
            let marker = raw.first?.isNumber == true ? raw : "•"
            let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            blocks.append(.item(marker: marker, depth: min(indent / 2, 3), text: balanced(String(trimmed[match.upperBound...]))))
        } else if paragraph.isEmpty, line.first?.isWhitespace == true, case .item(let marker, let depth, let text)? = blocks.last {
            // An indented line carries on the list item above it.
            blocks[blocks.count - 1] = .item(marker: marker, depth: depth, text: balanced(text + " " + trimmed))
        } else {
            paragraph.append(trimmed)
        }
    }
    if let open = code { blocks.append(.code(open.joined(separator: "\n"))) }
    flush()
    return blocks
}

/// Drops a `**` with no partner, as left by an answer cut off mid-sentence.
private func balanced(_ text: String) -> String {
    // Inside backticks, asterisks are meant literally.
    guard !text.contains("`"), (text.components(separatedBy: "**").count - 1) % 2 == 1,
        let last = text.range(of: "**", options: .backwards)
    else { return text }
    return text.replacingCharacters(in: last, with: "")
}

// MARK: - Source context

public struct SourceContext: Equatable {
    public let sentence: String
    public let page: Int?

    public init(sentence: String, page: Int?) {
        self.sentence = sentence
        self.page = page
    }
}

/// A sentence ends at punctuation before a space, a blank line, or the start of a list or heading.
/// Prepared once: an answer looks up hundreds of sentences, and reading the pattern takes longer than using it.
private let sentenceEnd = try? NSRegularExpression(
    pattern: #"[.!?。！？]["”')\]]?\s+|\n\s*\n|\n(?=\s*([-*•#|]|\d+[.)]\s|\[Page ))|(?<=\])\n"#)

/// The sentence or line around a source span. `start` and `end` are UTF-8 offsets into `content`;
/// if they do not hold `excerpt`, the 1-based `line` is searched instead.
public func sourceContext(in content: String, start: Int, end: Int, line: Int, excerpt: String, limit: Int = 320) -> SourceContext? {
    let bytes = content.utf8
    var found: Range<String.Index>? = nil
    if start >= 0, end > start, end <= bytes.count {
        let lower = bytes.index(bytes.startIndex, offsetBy: start)
        let upper = bytes.index(bytes.startIndex, offsetBy: end)
        if bytes[lower..<upper].elementsEqual(excerpt.utf8) { found = lower..<upper }
    }
    if found == nil, line > 0 {
        var from = content.startIndex
        for _ in 1..<line {
            guard let newline = content[from...].firstIndex(of: "\n") else { return nil }
            from = content.index(after: newline)
        }
        let to = content[from...].firstIndex(of: "\n") ?? content.endIndex
        found = content.range(of: excerpt, range: from..<to) ?? (from..<to)
    }
    guard let span = found else { return nil }

    let reach = limit * 2
    let windowStart = content.index(span.lowerBound, offsetBy: -reach, limitedBy: content.startIndex) ?? content.startIndex
    let windowEnd = content.index(span.upperBound, offsetBy: reach, limitedBy: content.endIndex) ?? content.endIndex
    // A copy, so that positions in it do not have to be counted from the start of a whole book.
    let window = String(content[windowStart..<windowEnd])
    func inWindow(_ index: String.Index) -> String.Index {
        window.utf8.index(window.startIndex, offsetBy: content.utf8.distance(from: windowStart, to: index))
    }
    func firstEnd(in range: Range<String.Index>) -> String.Index? {
        sentenceEnd?.firstMatch(in: window, range: NSRange(range, in: window)).flatMap { Range($0.range, in: window)?.upperBound }
    }
    let (spanStart, spanEnd) = (inWindow(span.lowerBound), inWindow(span.upperBound))

    var lower = window.startIndex
    while let end = firstEnd(in: lower..<spanStart) { lower = end }
    // From the span's last character, as that may be the full stop that ends the sentence.
    // That stays; the whitespace after it is trimmed below.
    let last = span.isEmpty ? spanEnd : window.index(before: spanEnd)
    var upper = firstEnd(in: last..<window.endIndex) ?? window.endIndex

    var cutStart = lower == window.startIndex && windowStart != content.startIndex
    var cutEnd = upper == window.endIndex && windowEnd != content.endIndex
    if window.distance(from: lower, to: upper) > limit {
        let spare = max(limit - window.distance(from: spanStart, to: spanEnd), 0) / 2
        let near = window.index(spanStart, offsetBy: -spare, limitedBy: lower) ?? lower
        let far = window.index(spanEnd, offsetBy: spare, limitedBy: upper) ?? upper
        cutStart = cutStart || near != lower
        cutEnd = cutEnd || far != upper
        lower = near
        upper = far
    }
    let words = window[lower..<upper].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let sentence = (cutStart ? "…" : "") + words + (cutEnd ? "…" : "")

    var page: Int? = nil
    if let header = content.range(of: "[Page ", options: .backwards, range: content.startIndex..<span.lowerBound) {
        page = Int(content[header.upperBound...].prefix { $0.isNumber })
    }
    return SourceContext(sentence: sentence.isEmpty ? excerpt : sentence, page: page)
}

/// How many of the question's telling words the text also has. "store" counts as "stores".
public func sharedWords(_ text: String, with question: String) -> Int {
    func words(_ text: String) -> Set<String> {
        let all = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return Set(all.filter { $0.count > 2 }.map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 })
    }
    let common = words("the and who what when where which why how does did was were are for with about")
    return words(question).subtracting(common).intersection(words(text)).count
}

/// The ids whose whole name appears in the text, ignoring case and punctuation.
public func namesMentioned(in text: String, among names: [(id: String, name: String)]) -> [String] {
    func plain(_ text: String) -> String {
        " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
    }
    let said = plain(text)
    return names.filter { $0.name.count > 2 && said.contains(plain($0.name)) }.map(\.id)
}

/// The passages that share most words with the question first; ties keep their order.
public func bestFirst<Item>(_ items: [Item], for question: String, text: (Item) -> String) -> [Item] {
    let scored = items.enumerated().map { order, item in
        (order: order, item: item, shared: sharedWords(text(item), with: question))
    }
    return
        scored
        .sorted { $0.shared == $1.shared ? $0.order < $1.order : $0.shared > $1.shared }
        .map(\.item)
}

/// "LOCATED_IN" as it would be said: "located in".
public func readableRelation(_ relation: String) -> String {
    relation.replacingOccurrences(of: "_", with: " ").lowercased()
}

// MARK: - Status

/// How long a finished-work notice stays: nil for progress, warnings and errors, 0 for never shown.
public func statusLifetime(_ message: String) -> TimeInterval? {
    // A warning may be appended to an otherwise routine notice.
    if message.contains("Semantic search is off") { return nil }
    if message.hasPrefix("Semantic index ready") { return 0 }
    let routine = ["Ingested '", "Removed document", "Cleared ", "Saved graph to", "Opened ", "Copied trace", "Ingestion cancelled"]
    return routine.contains { message.hasPrefix($0) } ? 5 : nil
}

public struct ServerSummary: Equatable {
    public enum Level: Equatable { case ready, checking, warning, error }
    public let text: String
    public let level: Level
    public var needsAttention: Bool { level == .warning || level == .error }
}

public func serverSummary(chat: ServerHealth, embedding: ServerHealth) -> ServerSummary {
    let both = [chat, embedding]
    if both.contains(.offline) { return ServerSummary(text: "AI Offline", level: .error) }
    if both.contains(.noModel) { return ServerSummary(text: "AI: no model", level: .warning) }
    if both.contains(.unknown) { return ServerSummary(text: "Checking AI…", level: .checking) }
    return ServerSummary(text: "AI Ready", level: .ready)
}

/// "300 / 5,963 · 671 edges", or "42 nodes · 30 edges" when everything is shown.
public func graphCountText(shown: Int, total: Int, edges: Int, locale: Locale = .current) -> String {
    func number(_ n: Int) -> String { n.formatted(.number.locale(locale)) }
    let nodes = shown == total ? "\(number(total)) nodes" : "\(number(shown)) / \(number(total))"
    return "\(nodes) · \(number(edges)) edges"
}

// MARK: - Framing

/// Zoom and pan that put all the points in view, leaving room for names and controls.
/// `current` is kept, within reason, when there is only one point to show.
public func framing(_ points: [CGPoint], in size: CGSize, current: CGFloat) -> (scale: CGFloat, offset: CGSize)? {
    guard let first = points.first, size.width > 200, size.height > 200 else { return nil }
    var box = CGRect(origin: first, size: .zero)
    for point in points.dropFirst() { box = box.union(CGRect(origin: point, size: .zero)) }
    var scale = min(max(current, 0.8), 1.2)
    if box.width > 0 || box.height > 0 {
        let fit = min((size.width - 200) / max(box.width, 1), (size.height - 220) / max(box.height, 1))
        scale = max(0.06, min(1.2, fit))
    }
    // A little above the middle, clear of the bottom bar.
    return (scale, CGSize(width: (size.width / 2 - box.midX) * scale, height: (size.height / 2 - box.midY) * scale - 40))
}
