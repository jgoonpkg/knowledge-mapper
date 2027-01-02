import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

final class AuditFixTests: XCTestCase {
    @MainActor
    func testUnreadableChatHistoryIsSetAside() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cm-chats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = WorkspacePaths(
            autosaveURL: folder.appendingPathComponent("autosave.json"),
            mcpGraphURL: folder.appendingPathComponent("graph.json"))
        try Data("not json".utf8).write(to: paths.chatsCacheURL)

        AppState(paths: paths, startServices: false).loadChats()

        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("chats.unreadable-") }
        XCTAssertEqual(kept.count, 1)
    }

    func testQwen3EmbedderGetsItsOwnLimits() {
        let qwen = embeddingProfile(for: "/models/embedder-qwen3-0.6b-8bit")
        XCTAssertTrue(qwen.queryPrefix.hasPrefix("Instruct:"))
        XCTAssertLessThan(qwen.minScore, 0.34)
        XCTAssertGreaterThan(qwen.minScore, 0.21)
        XCTAssertEqual(embeddingProfile(for: "nomic-embed-text").minScore, relevanceMinScore)
        XCTAssertEqual(embeddingProfile(for: "nomic-embed-text").queryPrefix, "")
    }
}
