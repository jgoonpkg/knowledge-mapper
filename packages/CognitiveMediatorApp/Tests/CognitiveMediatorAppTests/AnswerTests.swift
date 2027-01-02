import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

/// Stands in for the chat and embedding servers.
private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var chatStatus = 200
    nonisolated(unsafe) static var chatDelay = 0.0
    nonisolated(unsafe) static var chatReply = "stub answer"
    nonisolated(unsafe) static var lastPrompt = ""
    nonisolated(unsafe) static var hasEmbedder = false
    nonisolated(unsafe) static var failingMarker: String?
    /// How many embedding requests mentioning the marker fail before the server recovers.
    nonisolated(unsafe) static var failuresLeft = 0

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func fail() { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)) }

    override func startLoading() {
        guard let url = request.url else { return fail() }
        let path = url.path
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(buffer, count: n) }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        var status = 200
        var reply: [String: Any] = [:]
        var delay = 0.0
        if path.hasSuffix("/models") {
            reply = ["data": Self.hasEmbedder ? [["id": "chat"], ["id": "embed"]] : [["id": "chat"]]]
        } else if path.hasSuffix("/embeddings") {
            let batch = json?["input"] as? [String]
            let inputs = batch ?? [json?["input"] as? String ?? ""]
            if let marker = Self.failingMarker, Self.failuresLeft > 0, inputs.contains(where: { $0.contains(marker) }) {
                Self.failuresLeft -= 1
                status = 500
            } else {
                reply = ["data": (0..<(batch?.count ?? 1)).map { ["index": $0, "embedding": [1.0, 0.0]] }]
            }
        } else {
            Self.lastPrompt = String(decoding: body, as: UTF8.self)
            status = Self.chatStatus
            delay = Self.chatDelay
            reply = status == 200 ? ["choices": [["message": ["content": Self.chatReply]]]] : ["error": "context too long"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply),
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { return fail() }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
}

@MainActor
final class AnswerTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-ans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        URLProtocol.registerClass(StubServer.self)
        StubServer.chatStatus = 200
        StubServer.chatDelay = 0
        StubServer.chatReply = "stub answer"
        StubServer.lastPrompt = ""
        StubServer.hasEmbedder = false
        StubServer.failingMarker = nil
        StubServer.failuresLeft = 0
    }

    private var states: [AppState] = []

    override func tearDown() async throws {
        // A graph.json write still queued would land in a deleted folder.
        await MainActor.run {
            states.forEach { $0.flushGraphExport() }
            states = []
        }
        URLProtocol.unregisterClass(StubServer.self)
        try? FileManager.default.removeItem(at: directory)
    }

    fileprivate func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    fileprivate func wait(for condition: () -> Bool) async { for _ in 0..<300 where !condition() { await pause(0.02) } }

    fileprivate func makeState(_ documents: [String: String]) async throws -> AppState {
        let state = AppState(
            paths: WorkspacePaths(
                autosaveURL: directory.appendingPathComponent("support/autosave.json"),
                mcpGraphURL: directory.appendingPathComponent("store/graph.json")
            ), startServices: false)
        states.append(state)
        state.aiEndpointURL = "http://stub.test/v1/chat/completions"
        state.embedEndpointURL = "http://stub.test/v1/embeddings"
        state.routerEndpointURL = ""
        state.useAIExtract = false
        await pause(0.1)
        for (name, text) in documents.sorted(by: { $0.key < $1.key }) {
            let url = directory.appendingPathComponent("\(name).txt")
            try text.write(to: url, atomically: true, encoding: .utf8)
            state.ingestFile(url: url)
            await wait { !state.isIngesting }
            await pause(0.2)
        }
        state.useAIExtract = true
        return state
    }

    private func ask(_ question: String, _ state: AppState) {
        state.currentQuery = question
        state.executeQuery()
    }

    private let alice = "Alice Johnson works at Acme Corporation."

    // MARK: - The model's import sentences

    private let invented = "Alice Johnson founded Zorblax Industries."
    private let filed = "[Page 7]\nAlice Johnson works at Acme Corporation."

    /// A document imported while the model adds its own sentence.
    private func importWithAI() async throws -> AppState {
        let state = try await makeState([:])
        StubServer.chatReply = invented
        let url = directory.appendingPathComponent("alice.txt")
        try filed.write(to: url, atomically: true, encoding: .utf8)
        state.ingestFile(url: url)
        await wait { !state.isIngesting && !state.nodes.isEmpty }
        await pause(0.2)
        StubServer.chatReply = "stub answer"
        return state
    }

    private func zorblax(_ state: AppState) throws -> [Passage] {
        let node = try XCTUnwrap(state.nodes.first { $0.label.contains("Zorblax") }, "not in the graph")
        return passages(node.attributions, in: state.loadedDocuments)
    }

    func testTheModelGetsWholeSentencesWithTheBestFirst() async throws {
        let pages = [
            "[Page 3]\nAlice Johnson was late.", "[Page 4]\nAlice Johnson was early.",
            "[Page 9]\nAlice Johnson repaired the old clock tower.",
        ]
        let state = try await makeState(["alice": pages.joined(separator: "\n\n")])
        let node = try XCTUnwrap(state.nodes.first { $0.label == "Alice Johnson" })

        let spans = state.evidenceSpans(node.attributions, for: "Who repaired the clock tower, Alice Johnson?")

        XCTAssertEqual(spans.first, "[alice · p.9] Alice Johnson repaired the old clock tower.")
        XCTAssertEqual(spans.count, 3)
    }

    func testModelSentencesFeedTheGraphButNotTheDocument() async throws {
        let state = try await importWithAI()

        let document = try XCTUnwrap(state.loadedDocuments.first)
        XCTAssertEqual(document.content, filed)
        let labelled = try zorblax(state)
        XCTAssertFalse(labelled.isEmpty)
        XCTAssertTrue(labelled.allSatisfy { $0.source == "alice · AI summary, not document text" }, "\(labelled)")
        // The file's own passages keep their page.
        let acme = try XCTUnwrap(state.nodes.first { $0.label.contains("Acme") })
        XCTAssertEqual(passages(acme.attributions, in: state.loadedDocuments).map(\.source), ["alice · p. 7"])
    }

    func testModelSentencesAreNeverSentBackAsEvidence() async throws {
        let state = try await importWithAI()

        ask("Where does Alice Johnson work?", state)
        await wait { !state.isQuerying }

        XCTAssertTrue(StubServer.lastPrompt.contains("Acme"), StubServer.lastPrompt)
        XCTAssertFalse(StubServer.lastPrompt.contains("Zorblax"), StubServer.lastPrompt)
        XCTAssertTrue(state.latestSemanticExcerpts.allSatisfy { !$0.text.contains("Zorblax") })
    }

    func testDeterministicAnswerSaysWhenItRestsOnTheSummary() async throws {
        let state = try await importWithAI()
        state.useAIExtract = false

        ask("Who founded Zorblax Industries?", state)

        XCTAssertEqual(state.chatMessages.last?.note, "Deterministic Graph · includes AI summary")
    }

    func testRebuiltLibraryKeepsTheLabel() async throws {
        let state = try await importWithAI()
        state.autoSave()
        let reopened = try await makeState([:])
        reopened.loadAutoSave()
        await wait { !reopened.isBuildingGraph && !reopened.nodes.isEmpty }

        XCTAssertEqual(reopened.loadedDocuments.first?.content, filed)
        XCTAssertEqual(try zorblax(reopened).first?.source, "alice · AI summary, not document text")
    }

    func testLibrarySavedBeforeStillLoads() throws {
        let old = #"{"documents":[{"id":"a","title":"a","content":"text"}],"positions":{}}"#
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: Data(old.utf8))
        XCTAssertEqual(saved.documents.first?.content, "text")
    }

    func testServerErrorIsShown() async throws {
        let state = try await makeState(["alice": alice])
        StubServer.chatStatus = 500
        ask("Where does Alice Johnson work?", state)
        await wait { !state.isQuerying }

        XCTAssertTrue(state.chatMessages.last?.text.contains("500") == true, state.chatMessages.last?.text ?? "nothing")
    }

    func testAnswerStaysWithTheChatThatAsked() async throws {
        let state = try await makeState(["alice": alice])
        StubServer.chatDelay = 0.5
        ask("Where does Alice Johnson work?", state)
        let asked = try XCTUnwrap(state.activeChatId)
        state.clearChat()
        await wait { !state.isQuerying }

        XCTAssertTrue(state.chatMessages.isEmpty)
        XCTAssertEqual(state.chatSessions.first { $0.id == asked }?.messages.last?.text, "stub answer")
    }

    func testSecondQueryWaitsForTheFirst() async throws {
        let state = try await makeState(["alice": alice])
        StubServer.chatDelay = 0.3
        ask("Where does Alice Johnson work?", state)
        ask("Who is Alice Johnson?", state)

        XCTAssertEqual(state.chatMessages.filter(\.isUser).count, 1)
        XCTAssertEqual(state.currentQuery, "Who is Alice Johnson?")
        await wait { !state.isQuerying }
    }

    func testDocumentNotYetIndexedIsStillSearched() async throws {
        StubServer.hasEmbedder = true
        StubServer.failingMarker = "Globex"
        StubServer.failuresLeft = 2
        let state = try await makeState(["alice": alice, "bob": "Bob Smith founded Globex in Springfield."])
        XCTAssertTrue(state.ingestionMessage?.contains("Indexing stopped") == true, state.ingestionMessage ?? "nil")
        ask("Who founded Globex?", state)
        await wait { !state.isQuerying }
        await pause(0.1)

        XCTAssertTrue(state.latestSemanticExcerpts.contains { $0.text.contains("Globex") })
    }

    func testPassagesAreFoundWithoutAnyAI() async throws {
        let state = try await makeState(["garden": "Water the seedlings every morning before the sun is high."])
        state.useAIExtract = false
        ask("when should seedlings get water", state)
        await wait { !state.latestSemanticExcerpts.isEmpty }

        XCTAssertEqual(state.latestSemanticExcerpts.first?.docTitle, "garden")
        XCTAssertFalse(state.isQuerying)
        XCTAssertEqual(state.chatMessages.last?.sources?.excerpts.count, 1)
        XCTAssertEqual(state.chatMessages.last?.text, "Water the seedlings every morning before the sun is high.")
    }

    func testTheGraphAnswersWhatOnlyItCanConnect() async throws {
        let state = try await makeState(["a": alice, "b": "Acme Corporation acquired Globex Industries."])
        state.useAIExtract = false
        ask("How is Alice Johnson connected to Globex Industries?", state)
        await wait { !state.latestSemanticExcerpts.isEmpty }

        let answer = state.chatMessages.last?.text ?? ""
        XCTAssertTrue(answer.contains("Alice Johnson") && answer.contains("Globex Industries"), answer)
    }

    func testAnOffTopicQuestionWithoutAIShowsNothing() async throws {
        let state = try await makeState(["garden": "Water the seedlings every morning before the sun is high."])
        state.useAIExtract = false
        ask("treaty of versailles terms", state)
        await wait { !state.isQuerying }

        XCTAssertEqual(state.chatMessages.last?.text, "Nothing in your documents matches that.")
        XCTAssertTrue(state.latestSemanticExcerpts.isEmpty)
    }

    func testAIGetsPassagesWithoutAnEmbeddingServer() async throws {
        let state = try await makeState(["garden": "Water the seedlings every morning before the sun is high."])
        ask("when should seedlings get water", state)
        await wait { !state.isQuerying }

        XCTAssertTrue(StubServer.lastPrompt.contains("every morning"), StubServer.lastPrompt)
        XCTAssertEqual(state.latestSemanticExcerpts.count, 1)
    }

    func testTraceReportsTheThresholdActuallyUsed() async throws {
        StubServer.hasEmbedder = true
        let state = try await makeState(["alice": alice])
        ask("Where does Alice Johnson work?", state)
        await wait { state.latestRetrievalTrace != nil }

        XCTAssertEqual(state.latestRetrievalTrace?.gateThreshold, relevanceMinScore)
    }

}

extension AnswerTests {
    func testIndexingResumesWhenTheEmbedderComesBack() async throws {
        StubServer.hasEmbedder = true
        StubServer.failingMarker = "Globex"
        StubServer.failuresLeft = 2
        let state = try await makeState(["bob": "Bob Smith founded Globex in Springfield."])
        XCTAssertTrue(state.ingestionMessage?.contains("Indexing stopped") == true, state.ingestionMessage ?? "nil")

        await state.refreshServerStatus()
        await wait { state.ingestionMessage?.contains("Semantic index ready") == true }

        XCTAssertEqual(state.embedHealth, .ready)
        XCTAssertTrue(state.ingestionMessage?.contains("Semantic index ready") == true, state.ingestionMessage ?? "nil")
    }
}
