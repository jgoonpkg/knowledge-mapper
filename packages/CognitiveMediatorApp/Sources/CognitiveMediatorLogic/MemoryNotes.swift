import Foundation

/// Something saved through MCP, as Claude reads it.
public struct MemoryNote: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    /// The text without blank lines or a first line that only repeats the title.
    public let lines: [String]
}

/// What the shared store holds besides the app's own documents, by title. Empty if nothing was ever saved.
public func memoryNotes(in storeURL: URL, excluding appDocIds: Set<String>) throws -> [MemoryNote] {
    struct Store: Decodable { let documents: [String: Document] }
    struct Document: Decodable {
        let title: String
        let content: String
    }
    guard FileManager.default.fileExists(atPath: storeURL.path) else { return [] }
    let store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: storeURL))
    return store.documents
        .filter { !appDocIds.contains($0.key) }
        .map { id, document in
            var lines = document.content.components(separatedBy: .newlines).filter { !$0.allSatisfy(\.isWhitespace) }
            if lines.first?.drop(while: { $0 == "#" || $0 == " " }) == document.title[...] { lines.removeFirst() }
            return MemoryNote(id: id, title: document.title, lines: lines)
        }
        .sorted { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
}

/// What a line like "The Tea rule is ..." is about, so it can stand out. Nil for any other line.
public func memorySubject(of line: String) -> String? {
    guard line.hasPrefix("The "), let verb = line.firstMatch(of: #/ (is|are|was|were|has|have) /#) else { return nil }
    let subject = line[..<verb.range.lowerBound]
    return subject.split(separator: " ").count <= 6 ? String(subject) : nil
}
