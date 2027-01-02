import CognitiveMediatorCore
import XCTest

@testable import CognitiveMediatorLogic

final class WorkspaceTests: XCTestCase {
    private var directory: URL!
    private var paths: WorkspacePaths!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        paths = WorkspacePaths(
            autosaveURL: directory.appendingPathComponent("support/autosave.json"),
            mcpGraphURL: directory.appendingPathComponent("store/graph.json")
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSavedWorkspaceRoundtrip() throws {
        let workspace = SavedWorkspace(
            documents: [StoredDocument(id: "a", title: "Ünïcode “title”", content: "line one\n\nline two 🎛️")],
            positions: ["node": StoredPoint(x: 12.5, y: -3)]
        )
        try workspace.write(to: paths.autosaveURL)
        let loaded = try SavedWorkspace.read(from: paths.autosaveURL)

        XCTAssertEqual(loaded.documents.map(\.id), ["a"])
        XCTAssertEqual(loaded.documents.first?.title, "Ünïcode “title”")
        XCTAssertEqual(loaded.documents.first?.content, "line one\n\nline two 🎛️")
        XCTAssertEqual(loaded.positions["node"]?.x, 12.5)
        XCTAssertEqual(loaded.positions["node"]?.y, -3)
    }

    func testDerivedPathsStayInInjectedDirectory() {
        for url in [paths.chunksCacheURL, paths.chatsCacheURL, paths.retrievalTraceLogURL] {
            XCTAssertEqual(url.deletingLastPathComponent().path, paths.autosaveURL.deletingLastPathComponent().path)
        }
    }

    func testDefaultPathsAreTheAppLocations() {
        let defaults = WorkspacePaths()
        XCTAssertTrue(defaults.autosaveURL.path.hasSuffix("/Library/Application Support/CognitiveMediator/autosave.json"))
        XCTAssertEqual(
            defaults.mcpGraphURL.path,
            FileManager.default.homeDirectoryForCurrentUser.path + "/.knowledge_mapper/graph.json"
        )
    }

    // MARK: - graph export

    private func graphJSON(_ docs: [String: String]) throws -> String {
        let engine = KnowledgeGraphEngine()
        for (id, text) in docs {
            _ = try engine.ingestDocument(docId: id, title: id, content: text, config: nil)
        }
        return try engine.exportJson()
    }

    private func export(_ docs: [String: String], removed: [String] = [], wipe: Bool = false) throws {
        try exportGraph(json: graphJSON(docs), to: paths.mcpGraphURL, removedDocIds: removed, wipeMCPDocs: wipe)
    }

    private func storedDocIds() throws -> Set<String> {
        let data = try Data(contentsOf: paths.mcpGraphURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let documents = try XCTUnwrap(json["documents"] as? [String: Any])
        return Set(documents.keys)
    }

    private let mcpText = "Acme Corporation acquired Beta Labs."
    private let appText = "Alice Johnson works at Acme Corporation."

    func testExportCreatesStoreAndKeepsMCPDocuments() throws {
        try export(["mcp": mcpText])
        XCTAssertEqual(try storedDocIds(), ["mcp"])

        try export(["app": appText])
        XCTAssertEqual(try storedDocIds(), ["mcp", "app"])
    }

    func testExportDropsRemovedDocuments() throws {
        try export(["mcp": mcpText, "app": appText])
        try export([:], removed: ["app"])
        XCTAssertEqual(try storedDocIds(), ["mcp"])
    }

    func testExportWipeDropsUnmanagedDocuments() throws {
        try export(["mcp": mcpText])
        try export(["app": appText], wipe: true)
        XCTAssertEqual(try storedDocIds(), ["app"])
    }

    func testExportLeavesCorruptStoreUntouched() throws {
        try FileManager.default.createDirectory(at: paths.mcpGraphURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: paths.mcpGraphURL)

        XCTAssertThrowsError(try export(["app": appText]))
        XCTAssertEqual(try String(contentsOf: paths.mcpGraphURL, encoding: .utf8), "not json")
    }
}

final class SafetyTests: XCTestCase {
    func testAutoDetectLeavesSavedEndpointsAlone() {
        XCTAssertTrue(shouldAutoDetectEndpoints(savedChat: nil, savedEmbed: nil))
        XCTAssertFalse(shouldAutoDetectEndpoints(savedChat: "http://x", savedEmbed: nil))
        XCTAssertFalse(shouldAutoDetectEndpoints(savedChat: nil, savedEmbed: "http://y"))
    }

    func testEmbeddingsAreReusedOnlyForUnchangedText() {
        func chunk(_ text: String, _ embedding: [Float]? = nil) -> DocumentChunk {
            DocumentChunk(id: "d#0", docId: "d", docTitle: "d", page: nil, text: text, embedding: embedding)
        }
        let result = reusingEmbeddings([chunk("same"), chunk("edited")], from: [chunk("same", [1]), chunk("before", [2])])
        XCTAssertEqual(result.map(\.embedding), [[1], nil])
    }
}

final class ScoringTests: XCTestCase {
    func testNoBoostWhenEveryDocumentWouldGetIt() {
        XCTAssertTrue(boostedDocIds(preferred: ["a", "b"], searched: ["a", "b"]).isEmpty)
        XCTAssertEqual(boostedDocIds(preferred: ["a"], searched: ["a", "b"]), ["a"])
    }

    func testTextWithoutSpacesIsNotDropped() {
        let content = String((0..<5000).compactMap { UnicodeScalar(0x4E00 + $0).map(Character.init) })
        let chunks = buildChunks(docId: "d", docTitle: "d", content: content)
        XCTAssertEqual(Set(chunks.flatMap(\.text)).count, 5000)
    }
}

final class LayoutTests: XCTestCase {
    func testPlacedNodesStayWhereTheyAre() {
        let result = keepingPositions(["a": CGPoint(x: 1, y: 1), "gone": .zero], over: ["a": .zero, "b": CGPoint(x: 2, y: 2)])
        XCTAssertEqual(result, ["a": CGPoint(x: 1, y: 1), "b": CGPoint(x: 2, y: 2)])
    }
}
