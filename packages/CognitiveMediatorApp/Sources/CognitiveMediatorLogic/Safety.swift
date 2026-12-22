import Foundation

/// Runs operations one after another, so a new import never cancels the one before it.
@MainActor
public final class SerialTaskQueue {
    private var tail: Task<Void, Never>?
    private var pending: [UUID: Task<Void, Never>] = [:]
    public var onIdle: (@MainActor () -> Void)?

    public nonisolated init() {}

    public func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = tail
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            if !Task.isCancelled { await operation() }
            self.pending[id] = nil
            if self.pending.isEmpty { self.onIdle?() }
        }
        pending[id] = task
        tail = task
    }

    public func cancelAll() {
        pending.values.forEach { $0.cancel() }
        pending = [:]
        tail = nil
    }
}

/// Renames a file that could not be read, so later saves cannot overwrite it.
public func setAsideUnreadable(_ url: URL) throws -> URL {
    let stamp = Int(Date().timeIntervalSince1970)
    let kept = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).json")
    try FileManager.default.moveItem(at: url, to: kept)
    return kept
}

/// Auto-detection may only fill in endpoints nobody has chosen yet.
public func shouldAutoDetectEndpoints(savedChat: String?, savedEmbed: String?) -> Bool {
    savedChat == nil && savedEmbed == nil
}

/// Keeps cached embeddings only for chunks whose document and text are unchanged.
public func reusingEmbeddings(_ fresh: [DocumentChunk], from cached: [DocumentChunk]) -> [DocumentChunk] {
    let known = Dictionary(cached.compactMap { chunk in chunk.embedding.map { ([chunk.docId, chunk.text], $0) } },
                           uniquingKeysWith: { first, _ in first })
    return fresh.map { chunk in
        var chunk = chunk
        chunk.embedding = known[[chunk.docId, chunk.text]]
        return chunk
    }
}

/// A fresh layout that leaves already placed nodes where the user last saw them.
public func keepingPositions(_ existing: [String: CGPoint], over computed: [String: CGPoint]) -> [String: CGPoint] {
    computed.merging(existing.filter { computed[$0.key] != nil }) { _, placed in placed }
}

public enum ServerHealth: Equatable {
    case unknown, ready, offline, noModel
}

/// Reads an OpenAI-style `/models` reply.
public func serverHealth(status: Int?, body: Data?, needsEmbedder: Bool, chosenModel: String) -> ServerHealth {
    guard status == 200 else { return .offline }
    guard needsEmbedder, chosenModel.isEmpty else { return .ready }
    let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let ids = (json?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
    return ids.contains { $0.lowercased().contains("embed") } ? .ready : .noModel
}
