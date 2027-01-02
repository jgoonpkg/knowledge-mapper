import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

@MainActor
final class MemoryNotesTests: XCTestCase {
    private var directory: URL!
    private var store: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = directory.appendingPathComponent("graph.json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func save(_ json: String) throws { try json.write(to: store, atomically: true, encoding: .utf8) }

    func testShowsSavedNotesButNotTheAppsOwnDocuments() throws {
        try save(
            """
            {"nodes": [], "edges": [], "documents": {
              "b": {"id": "b", "title": "Tea", "content": "# Tea\\n\\nThe Cup is big.\\n  \\n- Hot\\n"},
              "a": {"id": "a", "title": "apples", "content": "Red"},
              "mine": {"id": "mine", "title": "My File", "content": "Text"}}}
            """)
        XCTAssertEqual(
            try memoryNotes(in: store, excluding: ["mine"]),
            [
                MemoryNote(id: "a", title: "apples", lines: ["Red"]),
                MemoryNote(id: "b", title: "Tea", lines: ["The Cup is big.", "- Hot"]),
            ])
    }

    func testMissingFileIsEmptyButADamagedOneIsAnError() throws {
        XCTAssertEqual(try memoryNotes(in: store, excluding: []), [])
        try save("{\"documents\": ")
        XCTAssertThrowsError(try memoryNotes(in: store, excluding: []))
    }

    func testSubjectOfALine() {
        XCTAssertEqual(memorySubject(of: "The Tea rule is green, and the pot is red."), "The Tea rule")
        XCTAssertNil(memorySubject(of: "- Tea is green."))
        XCTAssertNil(memorySubject(of: "The one two three four five six seven is long."))
    }

    func testOpeningAnythingElseLeavesMemory() {
        let state = AppState(
            paths: WorkspacePaths(autosaveURL: directory.appendingPathComponent("autosave.json"), mcpGraphURL: store), startServices: false)
        state.showMemory()
        XCTAssertTrue(state.showsMemory)
        state.showDocument(nil)
        XCTAssertFalse(state.showsMemory)
        state.showMemory()
        state.startNewQuery()
        XCTAssertFalse(state.showsMemory)
        state.flushGraphExport()
    }
}
