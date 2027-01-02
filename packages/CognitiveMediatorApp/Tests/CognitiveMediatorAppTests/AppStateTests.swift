import AppKit
import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

@MainActor
final class AppStateTests: XCTestCase {
    private var directory: URL!
    private var paths: WorkspacePaths!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        paths = WorkspacePaths(
            autosaveURL: directory.appendingPathComponent("support/autosave.json"),
            mcpGraphURL: directory.appendingPathComponent("store/graph.json")
        )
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

    /// An app on temporary files whose AI endpoints point at a closed port.
    private func makeState() async -> AppState {
        let state = AppState(paths: paths, startServices: false)
        states.append(state)
        state.aiEndpointURL = "http://127.0.0.1:9/v1/chat/completions"
        state.embedEndpointURL = "http://127.0.0.1:9/v1/embeddings"
        state.routerEndpointURL = ""
        state.useAIExtract = false
        await pause(0.1)
        return state
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func wait(for condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { await pause(0.02) }
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func pdf(_ name: String, pages: Int) throws -> URL {
        let url = directory.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for page in 1...pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            ("Alice Johnson works at Acme Corporation on sheet number \(page) today." as NSString)
                .draw(at: CGPoint(x: 40, y: 700), withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
            context.endPDFPage()
        }
        NSGraphicsContext.current = nil
        context.closePDF()
        return url
    }

    private let sentence = "Alice Johnson works at Acme Corporation."

    func testSeveralFilesAtOnceAreAllImported() async throws {
        let state = await makeState()
        for i in 1...3 { state.ingestFile(url: try pdf("f\(i).pdf", pages: 80)) }

        await wait { state.loadedDocuments.count == 3 && !state.isIngesting }
        XCTAssertEqual(state.loadedDocuments.map(\.title).sorted(), ["f1", "f2", "f3"])
    }

    func testUnreadableLibraryIsNeverOverwritten() async throws {
        try FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true)
        try "not a library".write(to: paths.autosaveURL, atomically: true, encoding: .utf8)
        let state = await makeState()
        state.ingestFile(url: try file("new.txt", sentence))
        await wait { state.loadedDocuments.count == 1 }
        await pause(0.2)

        let kept = try FileManager.default.contentsOfDirectory(at: paths.directory, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(kept.contains("not a library"))
    }

    func testOpenedWorkspaceSurvivesRelaunch() async throws {
        let other = directory.appendingPathComponent("other.json")
        try SavedWorkspace(documents: [StoredDocument(id: "o", title: "opened", content: sentence)], positions: [:]).write(to: other)
        let state = await makeState()
        state.open(workspaceAt: other)
        await pause(0.2)

        let relaunched = await makeState()
        XCTAssertEqual(relaunched.loadedDocuments.map(\.id), ["o"])
    }

    func testClearingStopsAnImportInProgress() async throws {
        let state = await makeState()
        state.ingestFile(url: try file("big.txt", String(repeating: sentence + "\n", count: 2000)))
        state.clearGraph()
        await pause(1.5)

        XCTAssertTrue(state.loadedDocuments.isEmpty)
        XCTAssertFalse(state.isIngesting)
    }

    func testRemovingADocumentKeepsAnImportThatIsRunning() async throws {
        let state = await makeState()
        state.ingestFile(url: try file("old.txt", "Bob Smith founded Globex."))
        await wait { state.loadedDocuments.count == 1 && !state.isIngesting }
        state.ingestFile(url: try file("new.txt", String(repeating: sentence + "\n", count: 2000)))
        await pause(0.05)
        state.removeDocument(docId: "file-old.txt")

        await wait { state.loadedDocuments.map(\.title) == ["new"] && !state.isIngesting }
        XCTAssertEqual(state.loadedDocuments.map(\.title), ["new"])
        XCTAssertTrue(state.nodes.contains { $0.label.contains("Alice") }, "imported document missing from the graph")
    }

    func testFileWithNoTextIsReportedNotAdded() async throws {
        let state = await makeState()
        state.ingestFile(url: try file("scan.txt", "  \n "))
        await wait { !state.isIngesting }

        XCTAssertTrue(state.loadedDocuments.isEmpty)
        XCTAssertTrue(state.importWarning?.contains("scan.txt") == true)
    }

    func testReplacingADocumentIsReported() async throws {
        let state = await makeState()
        state.ingestFile(url: try file("same.txt", sentence))
        await wait { !state.isIngesting }
        XCTAssertNil(state.importWarning)
        state.ingestFile(url: try file("same.txt", "Bob Smith founded Globex."))
        await wait { !state.isIngesting }

        XCTAssertEqual(state.loadedDocuments.count, 1)
        XCTAssertTrue(state.importWarning?.contains("Replaced") == true)
    }

    func testFactsNearTheEndOfALongDocumentReachTheGraph() async throws {
        let state = await makeState()
        let filler = String(repeating: "The committee met again on a quiet afternoon.\n", count: 4_000)
        XCTAssertGreaterThan(filler.count, 150_000)
        state.ingestFile(url: try file("long.txt", filler + "Zeta Labs acquired Omega Works.\n"))
        await wait { !state.loadedDocuments.isEmpty && !state.isIngesting }
        XCTAssertTrue(state.nodes.contains { $0.label == "Omega Works" })
    }

    func testOpeningBuildsTheGraphInTheBackground() async throws {
        let state = await makeState()
        let saved = StoredDocument(id: "a", title: "a", content: "Zeta Labs acquired Omega Works.")
        try SavedWorkspace(documents: [saved], positions: [:]).write(to: paths.autosaveURL)
        state.loadAutoSave()
        XCTAssertEqual(state.loadedDocuments.count, 1)
        XCTAssertTrue(state.isBuildingGraph)
        await wait { !state.isBuildingGraph }
        XCTAssertTrue(state.nodes.contains { $0.label == "Omega Works" })
    }

    func testQuittingWhileTheGraphBuildsStillRemovesTheDocumentFromTheStore() async throws {
        let state = await makeState()
        state.ingestFile(url: try file("gone.txt", "Zeta Labs acquired Omega Works."))
        state.ingestFile(url: try file("stays.txt", "Alice Smith founded Globex."))
        await wait { state.loadedDocuments.count == 2 && !state.isIngesting }
        state.flushGraphExport()
        XCTAssertTrue(try String(contentsOf: paths.mcpGraphURL, encoding: .utf8).contains("Omega"))
        state.removeDocument(docId: "file-gone.txt")
        state.flushGraphExport()
        let store = try String(contentsOf: paths.mcpGraphURL, encoding: .utf8)
        XCTAssertFalse(store.contains("Omega"))
        XCTAssertTrue(store.contains("Globex"))
    }

    private func makeLibrary() async throws -> AppState {
        let state = await makeState()
        state.ingestFile(url: try file("one.txt", "Zeta Labs acquired Omega Works."))
        state.ingestFile(url: try file("two.txt", "Alice Smith founded Globex."))
        await wait { state.loadedDocuments.count == 2 && !state.isIngesting }
        return state
    }

    func testChoosingADocumentLightsUpOnlyItsNodes() async throws {
        let state = try await makeLibrary()
        XCTAssertNil(state.scopedNodeIDs)
        state.showDocument("file-one.txt")
        let lit = state.nodes.filter { state.scopedNodeIDs?.contains($0.id) == true }.map(\.label)
        XCTAssertTrue(lit.contains("Omega Works"))
        XCTAssertFalse(lit.contains("Globex"))
        state.showDocument(nil)
        XCTAssertNil(state.scopedNodeIDs)
    }

    func testAskingOpensTheAnswerAndANodeLeadsBackToIt() async throws {
        let state = try await makeLibrary()
        XCTAssertFalse(state.showInspector)
        state.currentQuery = "Omega Works"
        state.executeQuery()
        XCTAssertTrue(state.showInspector)
        XCTAssertNil(state.selectedNode)
        XCTAssertFalse(state.latestTrace?.matchedNodes.isEmpty ?? true)

        state.jump(to: try XCTUnwrap(state.nodes.first))
        XCTAssertNotNil(state.selectedNode)
        state.deselectNode()
        XCTAssertNil(state.selectedNode)
        XCTAssertTrue(state.showInspector, "the answer should still be open")

        state.startNewQuery()
        XCTAssertFalse(state.showInspector)
        XCTAssertNil(state.latestTrace)
    }

    func testDotsPlacedWhileTheViewMovesStayInView() async throws {
        let state = try await makeLibrary()
        state.canvasSize = CGSize(width: 1000, height: 700)
        let ids = state.nodes.map(\.id)
        state.nodePositions = [ids[0]: CGPoint(x: 500, y: 350)]
        // As the canvas does: the first change to the view places the rest and frames them.
        var placed = false
        let watcher = state.$canvasOffset.dropFirst().sink { _ in
            guard !placed else { return }
            placed = true
            state.nodePositions[ids[1]] = CGPoint(x: 4000, y: 2000)
            state.reframe()
        }
        defer { watcher.cancel() }
        state.frame(.nodes([ids[0], ids[1]]))
        for id in ids.prefix(2) {
            let at = try XCTUnwrap(state.nodePositions[id])
            let x = 500 + state.canvasOffset.width + (at.x - 500) * state.canvasScale
            XCTAssertTrue((0...1000).contains(x), "\(x)")
        }
    }

    func testEachSearchStandsAlone() async throws {
        let state = try await makeLibrary()
        for query in ["Globex", "Omega Works", "globex"] {
            state.currentQuery = query
            state.executeQuery()
        }
        XCTAssertEqual(state.chatMessages.filter(\.isUser).map(\.text), ["globex"])
        XCTAssertEqual(state.chatSessions.compactMap { $0.messages.first?.text }, ["globex", "Omega Works"])
    }

    func testClearingTheLibraryKeepsSavedQuestions() async throws {
        let state = try await makeLibrary()
        state.currentQuery = "Omega Works"
        state.executeQuery()
        state.clearGraph()
        state.currentQuery = "Globex"
        state.executeQuery()
        XCTAssertTrue(state.chatSessions.contains { $0.messages.first?.text == "Omega Works" })
    }
}
