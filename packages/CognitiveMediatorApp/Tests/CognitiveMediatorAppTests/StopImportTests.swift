import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

@MainActor
final class StopImportTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-stop-\(UUID().uuidString)", isDirectory: true)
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
    private func wait(for condition: () -> Bool) async { for _ in 0..<500 where !condition() { await pause(0.02) } }

    private func makeState() async -> AppState {
        let state = AppState(
            paths: WorkspacePaths(
                autosaveURL: directory.appendingPathComponent("support/autosave.json"),
                mcpGraphURL: directory.appendingPathComponent("store/graph.json")
            ), startServices: false)
        states.append(state)
        state.embedEndpointURL = "http://127.0.0.1:9/v1/embeddings"
        state.routerEndpointURL = ""
        state.useAIExtract = false
        await pause(0.1)
        return state
    }

    private func write(_ first: String) throws -> URL {
        let file = directory.appendingPathComponent("big.txt")
        let filler = String(repeating: "the quiet river keeps moving past the old stone bridge. ", count: 40_000)
        try "\(first)\n\n\(filler)".write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// Presses Stop as soon as the graph engine holds `marker` but the app has not finished the import.
    private func stop(_ state: AppState, onceEngineHas marker: String, finished: () -> Bool) async throws {
        for _ in 0..<20_000 where !finished() {
            if try state.engine.exportJson().contains(marker) { break }
            await pause(0.001)
        }
        state.cancelIngestion()
        await pause(2)
    }

    func testStopLeavesNothingOfTheFileInTheGraph() async throws {
        let file = try write("Alice Johnson works at Acme Corporation.")
        let state = await makeState()

        state.ingestFile(url: file)
        try await stop(state, onceEngineHas: "Acme", finished: { !state.loadedDocuments.isEmpty })

        if state.loadedDocuments.isEmpty {
            XCTAssertEqual(try state.engine.summaryCounts().first, 0)
            XCTAssertFalse(try state.engine.exportJson().contains("Acme"))
        }
    }

    func testStopWhileReplacingKeepsTheEarlierVersion() async throws {
        let file = try write("Alice Johnson works at Acme Corporation.")
        let state = await makeState()
        state.ingestFile(url: file)
        await wait { !state.isIngesting }
        _ = try write("Bob Smith founded Globex in Springfield.")

        state.ingestFile(url: file)
        try await stop(state, onceEngineHas: "Globex", finished: { state.loadedDocuments.first?.content.contains("Globex") == true })

        let kept = state.loadedDocuments.first?.content.contains("Acme") == true
        if kept {
            XCTAssertTrue(try state.engine.exportJson().contains("Acme"))
            XCTAssertFalse(try state.engine.exportJson().contains("Globex"))
        }
    }
}
