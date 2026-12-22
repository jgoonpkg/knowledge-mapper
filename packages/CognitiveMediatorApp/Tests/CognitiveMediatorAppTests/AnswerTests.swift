import XCTest
@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

/// Stands in for the chat and embedding servers.
private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var chatStatus = 200
    nonisolated(unsafe) static var chatDelay = 0.0
    nonisolated(unsafe) static var hasEmbedder = false
    nonisolated(unsafe) static var failingMarker: String?
    /// How many embedding requests mentioning the marker fail before the server recovers.
    nonisolated(unsafe) static var failuresLeft = 0

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url!.path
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
            status = Self.chatStatus
            delay = Self.chatDelay
            reply = status == 200 ? ["choices": [["message": ["content": "stub answer"]]]] : ["error": "context too long"]
        }
        let data = try! JSONSerialization.data(withJSONObject: reply)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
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
        StubServer.hasEmbedder = false
        StubServer.failingMarker = nil
        StubServer.failuresLeft = 0
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(StubServer.self)
        try? FileManager.default.removeItem(at: directory)
    }

    fileprivate func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    fileprivate func wait(for condition: () -> Bool) async { for _ in 0..<300 where !condition() { await pause(0.02) } }

    fileprivate func makeState(_ documents: [String: String]) async throws -> AppState {
        let state = AppState(paths: WorkspacePaths(
            autosaveURL: directory.appendingPathComponent("support/autosave.json"),
            mcpGraphURL: directory.appendingPathComponent("store/graph.json")
        ), startServices: false)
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
