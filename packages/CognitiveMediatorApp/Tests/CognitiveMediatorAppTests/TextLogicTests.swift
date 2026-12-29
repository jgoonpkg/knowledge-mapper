import XCTest

@testable import CognitiveMediatorLogic

final class TextLogicTests: XCTestCase {
    // MARK: - buildChunks

    func testBuildChunksReadsAndStripsPageHeaders() {
        let content = "[Page 3]\nThe warping engine stretches audio in real time."
        let chunks = buildChunks(docId: "d", docTitle: "Doc", content: content)

        XCTAssertEqual(chunks.map(\.page), [3])
        XCTAssertEqual(chunks.map(\.text), ["The warping engine stretches audio in real time."])
        XCTAssertEqual(chunks.map(\.id), ["d#0"])
    }

    func testBuildChunksKeepsPageOfFlushedText() {
        let content =
            "[Page 3]\nThe warping engine stretches audio in real time.\n\n[Page 4]\nClips can be launched from the session view grid."
        let chunks = buildChunks(docId: "d", docTitle: "Doc", content: content, targetSize: 60, overlap: 10)

        XCTAssertEqual(chunks.first?.text, "The warping engine stretches audio in real time.")
        XCTAssertEqual(chunks.map(\.page), [3, 4])
    }

    func testBuildChunksLabelsMergedPagesWithTheFirst() {
        let content = "[Page 3]\nThe warping engine stretches audio.\n\n[Page 4]\nClips launch from the grid."
        let chunks = buildChunks(docId: "d", docTitle: "Doc", content: content)

        XCTAssertEqual(chunks.map(\.page), [3])
    }

    func testBuildChunksKeepsPageAcrossSplitsOfALongPage() {
        let long = (0..<120).map { "word\($0)" }.joined(separator: " ")
        let content = "[Page 1]\nA short opening page about the mixer.\n\n[Page 2]\n\(long)\n\n[Page 3]\n\(long)"
        let chunks = buildChunks(docId: "d", docTitle: "Doc", content: content, targetSize: 200, overlap: 40)

        let pages = chunks.compactMap(\.page)
        XCTAssertEqual(pages.count, chunks.count)
        XCTAssertEqual(pages.first, 1)
        XCTAssertEqual(pages, pages.sorted())
        XCTAssertGreaterThan(pages.filter { $0 == 2 }.count, 1)
        XCTAssertGreaterThan(pages.filter { $0 == 3 }.count, 1)
        // The chunk that finishes page 2 must not take page 3 from the header that follows.
        XCTAssertEqual(chunks.first { $0.text.hasSuffix("word119") }?.page, 2)
    }

    func testBuildChunksOverlapsWithoutCuttingWords() {
        let words = (0..<400).map { "word\($0)" }
        let chunks = buildChunks(docId: "d", docTitle: "Doc", content: words.joined(separator: " "), targetSize: 200, overlap: 40)

        XCTAssertGreaterThan(chunks.count, 1)
        let known = Set(words)
        for chunk in chunks {
            for token in chunk.text.split(whereSeparator: \.isWhitespace) {
                XCTAssertTrue(known.contains(String(token)), "cut word: \(token)")
            }
        }
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let first = String(next.text.split(separator: " ")[0])
            XCTAssertTrue(previous.text.split(separator: " ").map(String.init).contains(first), "no overlap before \(next.id)")
        }
        XCTAssertEqual(Set(chunks.flatMap { $0.text.split(separator: " ").map(String.init) }), known)
    }

    func testEveryStatementIsGivenUnderItsOwnPage() {
        // Pages of uneven length, so passages end early, late and across several pages.
        let pages = (1...30).map { page in
            "[Page \(page)]\n" + (0..<(page * 7 % 23 + 1)).map { "Fact \($0) stands onpage\(page)." }.joined(separator: " ")
        }
        for (size, overlap) in [(1000, 150), (200, 40), (90, 20)] {
            let content = pages.joined(separator: "\n\n")
            let chunks = buildChunks(docId: "d", docTitle: "Doc", content: content, targetSize: size, overlap: overlap)
            var seen: Set<String> = []
            for part in chunks.flatMap({ labelled($0).components(separatedBy: "[Doc · p.") }) where !part.isEmpty {
                let page = String(part.prefix { $0 != "]" })
                for word in part.split(whereSeparator: \.isWhitespace) where word.hasPrefix("onpage") {
                    XCTAssertEqual(word.dropFirst(6).dropLast(), page[...], "size \(size): \(part)")
                    seen.insert(page)
                }
            }
            XCTAssertGreaterThan(seen.count, 25)
        }
    }

    func testBuildChunksDropsShortFragments() {
        XCTAssertTrue(buildChunks(docId: "d", docTitle: "Doc", content: "Too short.").isEmpty)
        XCTAssertTrue(buildChunks(docId: "d", docTitle: "Doc", content: "").isEmpty)
    }

    // MARK: - evidence labels

    private let paged = StoredDocument(id: "file-a.pdf", title: "a", content: "Preface\n\n[Page 1]\nfirst\n\n[Page 7]\nseventh")

    func testPageNumberFollowsTheLastHeaderAtOrBeforeTheLine() {
        XCTAssertNil(pageNumber(atLine: 1, in: paged.content))
        XCTAssertEqual(pageNumber(atLine: 3, in: paged.content), 1)
        XCTAssertEqual(pageNumber(atLine: 4, in: paged.content), 1)
        XCTAssertEqual(pageNumber(atLine: 7, in: paged.content), 7)
        XCTAssertEqual(pageNumber(atLine: 999, in: paged.content), 7)
        XCTAssertNil(pageNumber(atLine: 0, in: paged.content))
    }

    func testEvidenceLabelUsesPageWhenKnownAndLineOtherwise() {
        let plain = StoredDocument(id: "n", title: "notes", content: "one\ntwo")
        XCTAssertEqual(evidenceLabel(docId: "file-a.pdf", line: 7, docs: [paged, plain]), "[a · p.7]")
        XCTAssertEqual(evidenceLabel(docId: "n", line: 2, docs: [paged, plain]), "[notes · line 2]")
        XCTAssertEqual(evidenceLabel(docId: "gone", line: 5, docs: [paged]), "[gone · line 5]")
    }

    // MARK: - stripTOCLines

    func testStripTOCLinesSkipsContentsPage() {
        let page = "Contents\nIntroduction ........ 1\nSetup … 4\nRecording audio 12\nMixing 30"
        XCTAssertNil(stripTOCLines(page))
    }

    func testStripTOCLinesRemovesStrayEntriesFromProse() {
        let page = "  The mixer has two sections.\nSee also .... 9\n\nEach track has a fader.\nSends feed the return tracks."
        XCTAssertEqual(
            stripTOCLines(page),
            "The mixer has two sections.\nEach track has a fader.\nSends feed the return tracks."
        )
    }

    func testStripTOCLinesKeepsProseEndingInANumber() {
        let page =
            "Ableton Reference Manual Version 9\nDrag the field to set the tempo to 120\nThe mixer has two sections.\nLoading…\nEach track has a fader.\nSends feed the return tracks.\nReturns have their own effects.\nThe master sums every track."
        XCTAssertEqual(stripTOCLines(page), page)
    }

    func testStripTOCLinesRemovesSpacedDotLeaders() {
        let page = "The mixer has two sections.\nRouting . . . . 14\nEach track has a fader."
        XCTAssertEqual(stripTOCLines(page), "The mixer has two sections.\nEach track has a fader.")
    }

    // MARK: - groundedTriples

    func testGroundedTriplesKeepsThoseMentionedInTheText() {
        let triples = ["Live Set -contains-> Scenes", "Push -part-of-> Studio", "Max -runs-> Devices", "not a triple"]
        XCTAssertEqual(
            groundedTriples(triples, in: "Open the live set in your studio."),
            ["Live Set -contains-> Scenes", "Push -part-of-> Studio"]
        )
    }

    func testStripTOCLinesReturnsNilForBlankInput() {
        XCTAssertNil(stripTOCLines(""))
        XCTAssertNil(stripTOCLines("  \n\n "))
    }

    // MARK: - matchDocumentTitles

    func testMatchDocumentTitlesIsCaseInsensitive() {
        let docs = [
            StoredDocument(id: "a", title: "Ableton_Live-Manual", content: ""),
            StoredDocument(id: "b", title: "Serum Guide", content: ""),
        ]
        XCTAssertEqual(matchDocumentTitles(question: "How does ABLETON warp clips?", docs: docs), ["a"])
    }

    func testMatchDocumentTitlesIgnoresShortAndGenericTokens() {
        let docs = [StoredDocument(id: "a", title: "The DJ Manual English", content: "")]
        XCTAssertTrue(matchDocumentTitles(question: "Is the dj manual in english?", docs: docs).isEmpty)
    }

    func testMatchDocumentTitlesReturnsEmptyWithoutMatch() {
        let docs = [StoredDocument(id: "a", title: "Serum Guide", content: "")]
        XCTAssertTrue(matchDocumentTitles(question: "What is a compressor?", docs: docs).isEmpty)
    }

    // MARK: - cosineSimFloat

    func testCosineSimFloatDirections() {
        XCTAssertEqual(cosineSimFloat([1, 2, 3], [1, 2, 3]), 1, accuracy: 1e-6)
        XCTAssertEqual(cosineSimFloat([1, 0], [0, 1]), 0, accuracy: 1e-6)
        XCTAssertEqual(cosineSimFloat([1, 1], [-1, -1]), -1, accuracy: 1e-6)
    }

    func testCosineSimFloatInvalidInputsReturnMinusOne() {
        XCTAssertEqual(cosineSimFloat([], []), -1)
        XCTAssertEqual(cosineSimFloat([1, 2], [1]), -1)
        XCTAssertEqual(cosineSimFloat([0, 0], [1, 1]), -1)
    }
}
