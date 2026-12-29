import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

@MainActor
final class ReindexAndStatusTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-re-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var states: [AppState] = []

    override func tearDown() async throws {
        // A graph.json write still queued would land in a deleted folder.
        await MainActor.run {
            states.forEach { $0.flushGraphExport() }
            states = []
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    private func wait(for condition: () -> Bool) async { for _ in 0..<300 where !condition() { await pause(0.02) } }

    private func makeState() async -> AppState {
        let state = AppState(
            paths: WorkspacePaths(
                autosaveURL: directory.appendingPathComponent("support/autosave.json"),
                mcpGraphURL: directory.appendingPathComponent("store/graph.json")
            ), startServices: false)
        states.append(state)
        state.aiEndpointURL = "http://127.0.0.1:9/v1/chat/completions"
        state.embedEndpointURL = "http://127.0.0.1:9/v1/embeddings"
        state.routerEndpointURL = ""
        state.useAIExtract = false
        await pause(0.1)
        return state
    }

    func testReindexReadsTheFileAgain() async throws {
        let file = directory.appendingPathComponent("notes.txt")
        try "Alice Johnson works at Acme Corporation.".write(to: file, atomically: true, encoding: .utf8)
        let state = await makeState()
        state.ingestFile(url: file)
        await wait { !state.isIngesting }
        try "Bob Smith founded Globex in Springfield.".write(to: file, atomically: true, encoding: .utf8)

        state.reindexAll()
        await wait { !state.isIngesting }

        XCTAssertEqual(state.loadedDocuments.map(\.content), ["Bob Smith founded Globex in Springfield."])
        XCTAssertNil(state.importWarning)
    }

    func testReindexKeepsDocumentsWithNoFileAndSaysSo() async throws {
        let saved = directory.appendingPathComponent("support/autosave.json")
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A library written before file locations were remembered.
        try #"{"documents":[{"id":"old","title":"old","content":"Alice Johnson works at Acme Corporation."}],"positions":{}}"#
            .write(to: saved, atomically: true, encoding: .utf8)
        let state = await makeState()

        state.reindexAll()
        await wait { !state.isIngesting }

        XCTAssertEqual(state.loadedDocuments.map(\.id), ["old"])
        XCTAssertTrue(state.importWarning?.contains("old") == true, state.importWarning ?? "nil")
    }

    func testAFileReplacedDuringARebuildShowsItsNewText() async throws {
        let saved = directory.appendingPathComponent("support/autosave.json")
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Large enough that the rebuild is still running when the short replacement is imported.
        let filler = String(repeating: "the quiet river keeps moving past the old stone bridge. ", count: 6_000)
        let old = StoredDocument(id: "file-notes.txt", title: "notes", content: "Alice Johnson works at Acme Corporation.\n\n\(filler)")
        try SavedWorkspace(documents: [old], positions: [:]).write(to: saved)
        let file = directory.appendingPathComponent("notes.txt")
        try "Bob Smith founded Globex in Springfield.".write(to: file, atomically: true, encoding: .utf8)
        let state = await makeState()
        state.loadAutoSave()
        XCTAssertTrue(state.isBuildingGraph)

        state.ingestFile(url: file)
        await wait { !state.isIngesting }
        try XCTSkipIf(!state.isBuildingGraph, "the rebuild finished before the import")
        for _ in 0..<1500 where state.isBuildingGraph { await pause(0.02) }

        let graph = try state.engine.exportJson()
        XCTAssertTrue(graph.contains("Globex"))
        XCTAssertFalse(graph.contains("Acme"))
    }

    func testSearchHistoryThatCannotBeSavedSaysSo() async throws {
        let state = await makeState()
        // A file where the folder should be.
        try Data().write(to: directory.appendingPathComponent("support"))

        state.saveChats()
        await wait { state.ingestionMessage != nil }

        XCTAssertTrue(state.ingestionMessage?.contains("searches were not saved") == true, state.ingestionMessage ?? "nil")
    }

    func testServerHealth() {
        let chatOnly = Data(#"{"data":[{"id":"main-lm"}]}"#.utf8)
        let embedder = Data(#"{"data":[{"id":"models/embedder"}]}"#.utf8)
        XCTAssertEqual(serverHealth(status: nil, body: nil, needsEmbedder: false, chosenModel: ""), .offline)
        XCTAssertEqual(serverHealth(status: 500, body: nil, needsEmbedder: false, chosenModel: ""), .offline)
        XCTAssertEqual(serverHealth(status: 200, body: chatOnly, needsEmbedder: false, chosenModel: ""), .ready)
        XCTAssertEqual(serverHealth(status: 200, body: chatOnly, needsEmbedder: true, chosenModel: ""), .noModel)
        XCTAssertEqual(serverHealth(status: 200, body: embedder, needsEmbedder: true, chosenModel: ""), .ready)
        XCTAssertEqual(serverHealth(status: 200, body: chatOnly, needsEmbedder: true, chosenModel: "mine"), .ready)
    }

    func testStatusReportsUnreachableServers() async throws {
        let state = await makeState()
        await state.refreshServerStatus()

        XCTAssertEqual(state.chatHealth, .offline)
        XCTAssertEqual(state.embedHealth, .offline)
    }
}
