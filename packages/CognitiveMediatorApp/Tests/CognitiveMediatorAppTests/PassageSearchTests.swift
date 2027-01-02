import XCTest

@testable import CognitiveMediatorLogic

final class PassageSearchTests: XCTestCase {
    private func library(_ documents: [(id: String, texts: [String])]) -> [DocumentChunk] {
        documents.flatMap { document in
            document.texts.enumerated().map {
                DocumentChunk(id: "\(document.id)#\($0.offset)", docId: document.id, docTitle: document.id, page: nil, text: $0.element)
            }
        }
    }

    private func search(
        _ question: String, _ passages: [DocumentChunk], similarity: [Double?]? = nil, named: Set<String> = [], anyway: Bool = false
    ) -> PassageSearchResult {
        searchPassages(
            question, in: PassageIndex(passages), similarity: similarity ?? passages.map { _ in nil },
            minSimilarity: 0.42, scope: Set(passages.map(\.docId)), named: named, anyway: anyway)
    }

    private let recipes = [
        "Knead the dough for ten minutes, then let it rest under a cloth.", "Roast the peppers until the skins are black.",
        "Store dried beans in a sealed jar away from light.",
    ]

    func testFormsOfAWordMatch() {
        XCTAssertEqual(searchTerms("Recordings"), searchTerms("record"))
        XCTAssertEqual(searchTerms("planned studies"), searchTerms("plan study"))
        XCTAssertEqual(searchTerms("CAFÉS"), searchTerms("cafe"))
        XCTAssertEqual(searchTerms("the glass of a bus"), ["glass", "bus"])
    }

    func testLanguagesWithoutSpacesAreSearchable() {
        let passages = library([("guide", ["東京都庁は新宿にあります。展望室は無料です。", "大阪城は大阪市中央区にあります。入場料が必要です。"])])
        XCTAssertEqual(search("大阪城の入場料", passages).best.first, 1)
    }

    func testWordsAloneFindThePassage() {
        let found = search("how long should I knead dough", library([("recipes", recipes)]))
        XCTAssertEqual(found.best.first, 0)
        XCTAssertTrue(found.isCovered)
    }

    func testAWordTheLibraryLacksDoesNotHideAGoodMatch() {
        for library in [library([("one", [recipes[0]])]), library([("two", [recipes[0], "Shape the dough into a round loaf."])])] {
            XCTAssertTrue(search("how long does kneading the dough take", library).isCovered)
        }
    }

    func testAnOffTopicQuestionIsNotCovered() {
        let passages = library([("recipes", recipes)])
        XCTAssertFalse(search("treaty of versailles terms", passages).isCovered)
        XCTAssertTrue(search("treaty of versailles terms", passages).best.isEmpty)
        // With a model the closest passages are still offered.
        let scored = search("treaty of versailles terms", passages, similarity: [0.1, 0.2, 0.15])
        XCTAssertFalse(scored.isCovered)
        XCTAssertEqual(scored.best.first, 1)
        XCTAssertEqual(scored.topScore, 0.2)
    }

    func testMeaningFindsAPassageThatSharesNoWords() {
        let found = search("keeping legumes fresh", library([("recipes", recipes)]), similarity: [0.2, 0.25, 0.7])
        XCTAssertEqual(found.best.first, 2)
        XCTAssertTrue(found.isCovered)
    }

    func testAModelWithUnknownScoresIsNotRefusedWhenTheWordsMatch() {
        let passages = library([("recipes", recipes)])
        func isCovered(_ question: String, _ model: String) -> Bool {
            let profile = embeddingProfile(for: model)
            return searchPassages(
                question, in: PassageIndex(passages), similarity: [0.1, 0.1, 0.2], minSimilarity: profile.minScore,
                minCoverage: profile.minCoverage, scope: ["recipes"]
            ).isCovered
        }
        XCTAssertTrue(isCovered("storing beans for winter", "some-other-model"))
        XCTAssertFalse(isCovered("treaty of versailles terms", "some-other-model"))
        XCTAssertFalse(isCovered("storing beans for winter", "qwen3-embedding"))
    }

    func testASinglePassageIsFoundByMeaning() {
        XCTAssertEqual(search("keeping legumes fresh", library([("recipes", [recipes[2]])]), similarity: [0.7]).best, [0])
    }

    func testAPassageTheModelHasNotReadIsFoundByItsWords() {
        let found = search("storing dried beans", library([("recipes", recipes)]), similarity: [0.3, 0.3, nil])
        XCTAssertEqual(found.best.first, 2)
        XCTAssertTrue(found.isCovered)
    }

    func testAContentsPageComesAfterTheTextItPointsTo() {
        let contents = (1...8).map { "Roasting peppers \($0) .......... \($0 * 3)" }.joined(separator: "\n")
        let found = search("roasting peppers", library([("recipes", [contents] + recipes)]), similarity: [0.7, 0.3, 0.66, 0.3])
        XCTAssertEqual(found.best.first, 2)
    }

    func testOneDocumentDoesNotCrowdOutTheOthers() {
        let many = (1...12).map { "Roast the peppers in tray \($0)." }
        let found = search(
            "roast peppers", library([("big", many), ("small", ["Roast two or three sweet peppers slowly over an open fire."])]))
        XCTAssertEqual(found.best.filter { $0 < 12 }.count, 4)
        XCTAssertTrue(found.best.contains(12))
    }

    func testADocumentTheQuestionNamesComesFirstAmongEquals() {
        let passages = library([("first", [recipes[1]]), ("second", [recipes[1]])])
        XCTAssertEqual(search("roast peppers", passages).best.first, 0)
        XCTAssertEqual(search("roast peppers", passages, named: ["second"]).best.first, 1)
    }

    func testSimilarityIgnoresVectorsOfAnotherSize() {
        let scores = similarities(of: [[2, 0], [0, 1], nil, [1, 0, 0], [0, 0]], to: [1, 0])
        XCTAssertEqual(scores, [1, 0, nil, nil, nil])
    }

    private func pages(_ texts: [String]) -> DocumentChunk {
        DocumentChunk(
            id: "d#0", docId: "d", docTitle: "d", page: 1, text: texts.joined(separator: "\n\n"),
            pages: texts.enumerated().map { PageText(page: $0.offset + 1, text: $0.element) })
    }

    func testAPassageFromAPDFReadsAsParagraphs() {
        let passage = pages([
            "Water the seedlings every morning before the sun is high, or the\nleaves will burn.\n\n12",
            "Garden Guide\n13\n\nFeeding\nUse half a spoon\nof fertilizer.",
        ])
        XCTAssertEqual(
            readableText(passage),
            "Water the seedlings every morning before the sun is high, or the leaves will burn.\nGarden Guide\nFeeding\nUse half a spoon of fertilizer."
        )
    }

    func testOtherFilesKeepTheirLines() {
        let list = "42\napples and a very long description of them that goes on and on\npears"
        XCTAssertEqual(readableText(DocumentChunk(id: "d#0", docId: "d", docTitle: "d", page: nil, text: list)), list)
    }

    func testTheQuoteIsThePartAboutTheQuestion() {
        let text = "of the old shed. Paint the fence in spring. " + String(repeating: "Tools are kept inside. ", count: 20)
        XCTAssertEqual(quote(from: text + "Seedlings need water daily.", for: "watering seedlings"), "Seedlings need water daily.")
        XCTAssertTrue(quote(from: text, for: "legumes").hasPrefix("Paint the fence"))
        XCTAssertEqual(quote(from: "Beds need compost.\nFeeding Seedlings", for: "seedlings"), "Beds need compost.")
        XCTAssertEqual(
            quote(from: "Seedlings need water daily. 2.\n4.1 Feeding the Seedlings", for: "watering seedlings"),
            "Seedlings need water daily.")
        XCTAssertEqual(quote(from: "大阪城は大阪市にあります。", for: "大阪城"), "大阪城は大阪市にあります。")
    }

    func testVectorsSurviveSaving() throws {
        let chunk = DocumentChunk(
            id: "d#0", docId: "d", docTitle: "d", page: 3, text: "text", pages: [PageText(page: 3, text: "text")],
            embedding: [0.5, -0.25, 0.123])
        let read = try JSONDecoder().decode(DocumentChunk.self, from: JSONEncoder().encode(chunk))
        XCTAssertEqual(read.page, 3)
        XCTAssertEqual(read.pages, chunk.pages)
        for (saved, original) in zip(try XCTUnwrap(read.embedding), [0.5, -0.25, 0.123]) {
            XCTAssertEqual(Double(saved), original, accuracy: 0.001)
        }
    }
}
