import CognitiveMediatorCore
import XCTest

@testable import CognitiveMediatorApp
@testable import CognitiveMediatorLogic

final class PresentationTests: XCTestCase {
    private var states: [AppState] = []

    override func tearDown() async throws {
        // A graph.json write still queued would land in a deleted folder.
        await MainActor.run {
            states.forEach { $0.flushGraphExport() }
            states = []
        }
    }

    func testMarkdownBlocksDropListAndHeadingMarks() {
        XCTAssertEqual(
            markdownBlocks("## Title\n\nSome **bold** text.\n\n* one\n  - two\n3. three"),
            [
                .heading(level: 2, text: "Title"),
                .paragraph("Some **bold** text."),
                .item(marker: "•", depth: 0, text: "one"),
                .item(marker: "•", depth: 1, text: "two"),
                .item(marker: "3.", depth: 0, text: "three"),
            ])
    }

    func testUnpairedBoldMarkIsDroppedButCodeIsLeftAlone() {
        XCTAssertEqual(markdownBlocks("Cut off **here"), [.paragraph("Cut off here")])
        XCTAssertEqual(markdownBlocks("```\na ** b\n```"), [.code("a ** b")])
    }

    private func context(_ content: String, _ term: String, line: Int = 1) -> SourceContext? {
        let start = content.range(of: term).map { content.utf8.distance(from: content.startIndex, to: $0.lowerBound) } ?? -1
        return sourceContext(in: content, start: start, end: start + term.utf8.count, line: line, excerpt: term)
    }

    func testSourceContextIsTheSentenceAroundTheSpan() {
        let text = "[Page 4]\nFirst one. Café owner Alice works\nat Acme. Last one."
        XCTAssertEqual(context(text, "Alice"), SourceContext(sentence: "Café owner Alice works at Acme.", page: 4))
    }

    func testSpanEndingInAFullStopStopsThere() {
        XCTAssertEqual(context("Bob manages Acme. Atlas uses Rust.", "manages Acme.")?.sentence, "Bob manages Acme.")
    }

    func testSourceContextFallsBackToTheLine() {
        let found = sourceContext(in: "Intro\nAlice leads the team\n- next", start: 900, end: 905, line: 2, excerpt: "Alice")
        XCTAssertEqual(found?.sentence, "Intro Alice leads the team")
        XCTAssertNil(sourceContext(in: "Short", start: 900, end: 905, line: 9, excerpt: "Alice"))
    }

    func testLongSourceContextIsTrimmedAroundTheSpan() throws {
        let filler = String(repeating: "word ", count: 200)
        let sentence = try XCTUnwrap(context(filler + "Alice " + filler, "Alice")).sentence
        XCTAssertLessThan(sentence.count, 340)
        XCTAssertTrue(sentence.hasPrefix("…") && sentence.hasSuffix("…") && sentence.contains("Alice"))
    }

    func testOnlyRoutineNoticesExpire() {
        XCTAssertEqual(statusLifetime("Semantic index ready (12 chunks)."), 0)
        XCTAssertEqual(statusLifetime("Removed document."), 5)
        XCTAssertNil(statusLifetime("Indexed 16/32 chunks for semantic search..."))
        XCTAssertNil(statusLifetime("Indexing stopped at 0 of 3 chunks"))
        XCTAssertNil(statusLifetime("Ingested 'a': 1 entities · Semantic search is off: no embedding model"))
    }

    func testServerSummaryAndGraphCount() {
        XCTAssertEqual(serverSummary(chat: .ready, embedding: .ready).text, "AI Ready")
        XCTAssertTrue(serverSummary(chat: .ready, embedding: .offline).needsAttention)
        XCTAssertFalse(serverSummary(chat: .unknown, embedding: .ready).needsAttention)
        XCTAssertEqual(
            graphCountText(shown: 300, total: 5963, edges: 671, locale: Locale(identifier: "en_US")),
            "300 / 5,963 · 671 edges")
    }

    func testLaterReplyToAQuestionReplacesTheEarlierOne() {
        func message(_ text: String, user: Bool) -> ChatMessage {
            ChatMessage(id: UUID(), isUser: user, text: text, note: nil, scopeTitle: nil)
        }
        let turns = queryTurns([
            message("q1", user: true), message("a1", user: false),
            message("q2", user: true), message("blocked", user: false), message("a2", user: false),
        ])
        XCTAssertEqual(turns.map(\.question.text), ["q1", "q2"])
        XCTAssertEqual(turns.map { $0.answer?.text }, ["a1", "a2"])
    }

    func testFramingPutsEveryPointInView() throws {
        let size = CGSize(width: 600, height: 500)
        let points = [CGPoint(x: -900, y: 100), CGPoint(x: 700, y: 400), CGPoint(x: 0, y: 1200)]
        let view = try XCTUnwrap(framing(points, in: size, current: 1))
        for point in points {
            let x = size.width / 2 + view.offset.width + (point.x - size.width / 2) * view.scale
            let y = size.height / 2 + view.offset.height + (point.y - size.height / 2) * view.scale
            XCTAssertTrue((0...size.width).contains(x) && (0...size.height).contains(y), "\(x), \(y)")
        }
        XCTAssertEqual(framing([.zero], in: size, current: 0.1)?.scale, 0.8)
    }

    @MainActor
    func testReopenedQueryKeepsItsSources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cm-src-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(
            paths: WorkspacePaths(
                autosaveURL: directory.appendingPathComponent("support/a.json"),
                mcpGraphURL: directory.appendingPathComponent("store/graph.json")),
            startServices: false)
        states.append(state)
        try await Task.sleep(nanoseconds: 100_000_000)
        var sources = QuerySources(trace: QueryTraceBridge(answer: "a", tracePath: [], matchedNodes: ["n"], matchedTriples: []))
        sources.excerpts = [SemanticExcerpt(id: "1", docTitle: "Doc", page: 2, text: "passage")]
        let answer = ChatMessage(id: UUID(), isUser: false, text: "a", note: nil, scopeTitle: nil, sources: sources)
        let question = ChatMessage(id: UUID(), isUser: true, text: "q", note: nil, scopeTitle: nil)
        let saved = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode([question, answer]))
        let session = ChatSession(id: UUID(), title: "q", createdAt: Date(), updatedAt: Date(), messages: saved)
        state.chatSessions = [session]

        state.selectChat(id: session.id)
        XCTAssertTrue(state.traceMarkdown().contains("### Source Excerpts\n- [Doc · p. 2] passage"))
        XCTAssertEqual(state.latestSemanticExcerpts.map(\.text), ["passage"])
        XCTAssertEqual(state.latestTrace?.matchedNodes, ["n"])

        // Clicking the entry already on screen changes nothing.
        state.latestSemanticExcerpts = []
        state.selectChat(id: session.id)
        XCTAssertTrue(state.latestSemanticExcerpts.isEmpty)
    }

    func testWordsMatchWhetherOrNotTheyEndInS() {
        XCTAssertEqual(sharedWords("The Harbor Server stores readings.", with: "What does the Harbor Server store?"), 3)
        XCTAssertEqual(readableRelation("LOCATED_IN"), "located in")
    }

    func testOnlyWholeNamesCountAsMentioned() {
        let names = [(id: "e", name: "Elena Ortiz"), (id: "p", name: "Pipe"), (id: "d", name: "Data Pipeline")]
        XCTAssertEqual(namesMentioned(in: "Elena Ortiz built the data pipeline.", among: names), ["e", "d"])
    }

    func testPassagesThatFitTheQuestionComeFirst() {
        let texts = ["The Data Pipeline validates packets.", "It rained.", "Elena Ortiz built the Data Pipeline."]
        XCTAssertEqual(bestFirst(texts, for: "Who built the Data Pipeline?", text: { $0 }), [texts[2], texts[0], texts[1]])
        XCTAssertEqual(bestFirst(texts, for: "", text: { $0 }), texts)
    }
}
