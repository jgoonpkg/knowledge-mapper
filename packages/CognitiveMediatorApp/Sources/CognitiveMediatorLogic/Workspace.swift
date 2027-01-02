import CognitiveMediatorCore
import Foundation

public struct StoredDocument: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let content: String
    /// The file it was read from, so it can be read again. Nil for pasted text.
    public let sourcePath: String?
    /// Sentences the local model wrote about the document. They help build the graph but are not
    /// the document, so they are never searched or quoted as it.
    public let extracted: String?

    public init(id: String, title: String, content: String, sourcePath: String? = nil, extracted: String? = nil) {
        self.id = id
        self.title = title
        self.content = content
        self.sourcePath = sourcePath
        self.extracted = extracted
    }

    /// What the graph is built from. The model's text comes last, so the document's own
    /// offsets, lines and pages stay as they are.
    public var graphText: String { extracted.map { content + "\n\n" + $0 } ?? content }

    /// True for a span that starts in the model's text rather than the document's.
    public func isModelText(start: Int) -> Bool { start >= content.utf8.count }
}

/// The part of a passage that stands on one page.
public struct PageText: Codable, Equatable, Sendable {
    public let page: Int?
    public let text: String
}

public struct DocumentChunk: Codable, Identifiable, Sendable {
    public let id: String
    public let docId: String
    public let docTitle: String
    public let page: Int?
    public let text: String
    /// The text page by page. Nil if it all stands on `page`.
    public let pages: [PageText]?
    public var embedding: [Float]?

    public init(id: String, docId: String, docTitle: String, page: Int?, text: String, pages: [PageText]? = nil, embedding: [Float]? = nil)
    {
        self.id = id
        self.docId = docId
        self.docTitle = docTitle
        self.page = page
        self.text = text
        self.pages = pages
        self.embedding = embedding
    }
}

/// Vectors are saved as half-precision bytes: written out as numbers they take five times the space.
extension DocumentChunk {
    private enum Field: String, CodingKey { case id, docId, docTitle, page, text, pages, vector }

    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: Field.self)
        let vector = try saved.decodeIfPresent(Data.self, forKey: .vector)
        self.init(
            id: try saved.decode(String.self, forKey: .id), docId: try saved.decode(String.self, forKey: .docId),
            docTitle: try saved.decode(String.self, forKey: .docTitle), page: try saved.decodeIfPresent(Int.self, forKey: .page),
            text: try saved.decode(String.self, forKey: .text), pages: try saved.decodeIfPresent([PageText].self, forKey: .pages),
            embedding: vector.map { bytes in
                stride(from: 0, to: bytes.count - 1, by: 2).map { at in
                    Float(Float16(bitPattern: UInt16(bytes[bytes.startIndex + at]) | UInt16(bytes[bytes.startIndex + at + 1]) << 8))
                }
            })
    }

    public func encode(to encoder: Encoder) throws {
        var saved = encoder.container(keyedBy: Field.self)
        try saved.encode(id, forKey: .id)
        try saved.encode(docId, forKey: .docId)
        try saved.encode(docTitle, forKey: .docTitle)
        try saved.encodeIfPresent(page, forKey: .page)
        try saved.encode(text, forKey: .text)
        try saved.encodeIfPresent(pages, forKey: .pages)
        let vector = embedding.map { values in
            Data(values.flatMap { value in [UInt8(truncatingIfNeeded: Float16(value).bitPattern), UInt8(Float16(value).bitPattern >> 8)] })
        }
        try saved.encodeIfPresent(vector, forKey: .vector)
    }
}

public struct StoredPoint: Codable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct SavedWorkspace: Codable {
    public let documents: [StoredDocument]
    public let positions: [String: StoredPoint]

    public init(documents: [StoredDocument], positions: [String: StoredPoint]) {
        self.documents = documents
        self.positions = positions
    }
}

extension SavedWorkspace {
    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> SavedWorkspace {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SavedWorkspace.self, from: data)
    }
}

/// Where the app reads and writes on disk. Tests pass temporary locations.
public struct WorkspacePaths {
    public let autosaveURL: URL
    public let mcpGraphURL: URL

    public init(autosaveURL: URL = WorkspacePaths.defaultAutosaveURL, mcpGraphURL: URL = WorkspacePaths.defaultMCPGraphURL) {
        self.autosaveURL = autosaveURL
        self.mcpGraphURL = mcpGraphURL
    }

    public static var defaultAutosaveURL: URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("CognitiveMediator", isDirectory: true).appendingPathComponent("autosave.json")
    }

    public static var defaultMCPGraphURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".knowledge_mapper/graph.json")
    }

    public var directory: URL { autosaveURL.deletingLastPathComponent() }
    public var chunksCacheURL: URL { directory.appendingPathComponent("chunks.json") }
    public var chatsCacheURL: URL { directory.appendingPathComponent("chats.json") }
    public var retrievalTraceLogURL: URL { directory.appendingPathComponent("retrieval_trace.jsonl") }
}

/// Merges an app graph snapshot into the shared store, leaving MCP-only documents alone.
public func exportGraph(json: String, to storeURL: URL, removedDocIds: [String], wipeMCPDocs: Bool) throws {
    try mergeGraphIntoStore(appGraphJson: json, storePath: storeURL.path, removedDocIds: removedDocIds, wipeUnmanaged: wipeMCPDocs)
}
