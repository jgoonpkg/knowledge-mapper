import XCTest

@testable import CognitiveMediatorLogic

final class VersionMatchingTests: XCTestCase {
    private func doc(_ title: String, cover: String = "", body: String = "") -> StoredDocument {
        StoredDocument(id: title, title: title, content: "[Page 1]\n\(cover)\n\n[Page 2]\nCopyright\n\n[Page 3]\n\(body)")
    }

    // Covers and filenames as the real manuals have them.
    private lazy var live8 = doc("ableton_live_8_manual_en", cover: "Ableton Reference Manual Version 8")
    private lazy var live9 = doc(
        "L9Manual_EN.0f97a0bd6041",
        cover: "1 \nAbleton Reference Manual Version 9\nSchönhauser Allee 6-7 | 10119 Berlin",
        body: "Live 9 adds this. In Live 9 you can. New in Live 9."
    )
    private lazy var live12 = doc("live12-manual-en", cover: "Ableton Live 12 Manual\nSchönhauser Allee 6-7")
    private var manuals: [StoredDocument] { [live8, live9, live12] }

    private lazy var phones = [doc("iPhone15_guide"), doc("iphone-14-guide"), doc("router notes", cover: "Office router")]
    private lazy var pythons = [doc("python-3.12-reference"), doc("python-2.7-reference")]

    func testNamedVersionMatchesOnlyThatDocument() {
        XCTAssertEqual(matchVersionedDocuments(question: "tempo in Live 12?", docs: manuals), [live12.id])
        XCTAssertEqual(matchVersionedDocuments(question: "tempo in live8", docs: manuals), [live8.id])
        XCTAssertEqual(matchVersionedDocuments(question: "Ableton version 9 tempo", docs: manuals), [live9.id])
        XCTAssertEqual(matchVersionedDocuments(question: "battery on iPhone 14", docs: phones), ["iphone-14-guide"])
    }

    func testVersionNamedOnlyInTheBodyIsFound() {
        XCTAssertEqual(matchVersionedDocuments(question: "tempo in Live 9", docs: manuals), [live9.id])
    }

    /// Import drops lines ending in a number, so a "Version 9" cover line may be gone.
    func testVersionIsFoundWhenTheCoverLineWasLost() {
        let stripped = doc(
            "L9Manual", cover: "Copyright Ableton AG", body: "Live 9 adds this. In Live\n9 you can. New in Live 9. Unlike Live 8.")
        let docs = [stripped, live12]
        XCTAssertEqual(matchVersionedDocuments(question: "tempo in Live 9", docs: docs), [stripped.id])
        XCTAssertEqual(matchVersionedDocuments(question: "tempo in Ableton 9", docs: docs), [stripped.id])
        XCTAssertTrue(matchVersionedDocuments(question: "tempo in Live 8", docs: docs).isEmpty)
    }

    func testTwoVersionsMatchBoth() {
        XCTAssertEqual(matchVersionedDocuments(question: "compare Live 8 and Live 12", docs: manuals), [live8.id, live12.id])
        XCTAssertEqual(matchVersionedDocuments(question: "compare Live 8 and 12", docs: manuals), [live8.id, live12.id])
    }

    func testMajorAndDottedVersions() {
        XCTAssertEqual(matchVersionedDocuments(question: "match statements in Python 3", docs: pythons), ["python-3.12-reference"])
        XCTAssertEqual(matchVersionedDocuments(question: "print in Python 2.7", docs: pythons), ["python-2.7-reference"])
        XCTAssertTrue(matchVersionedDocuments(question: "new in Python 3.11", docs: pythons).isEmpty)
    }

    func testTheVersionIsLeftOutOfTheSearchOnceItPickedTheDocument() {
        func rest(_ question: String, _ docs: [StoredDocument]) -> String { withoutVersions(question, docs: docs) }
        XCTAssertEqual(rest("how do I set the tempo in Live 12?", manuals), "how do I set the tempo ?")
        XCTAssertEqual(rest("tempo live8", manuals), "tempo")
        XCTAssertEqual(rest("Ableton version 9 tempo", manuals), "tempo")
        XCTAssertEqual(rest("warping in Live 8 and 12", manuals), "warping")
        XCTAssertEqual(rest("print in Python 2.7", pythons), "print")
        // Nothing was picked, or nothing else would be left to look for.
        XCTAssertEqual(rest("set the tempo in a live set to 120", manuals), "set the tempo in a live set to 120")
        XCTAssertEqual(rest("tempo in Live 10", manuals), "tempo in Live 10")
        XCTAssertEqual(rest("Live 12", manuals), "Live 12")
    }

    func testPlainNumbersAndMissingVersionsMatchNothing() {
        for question in ["set tempo to 120", "arm track 8", "set the tempo in a live set", "new in Live 10", "page 9"] {
            XCTAssertTrue(matchVersionedDocuments(question: question, docs: manuals).isEmpty, question)
        }
    }

    func testFamilyNameWithoutNumberPrefersEveryVersionEqually() {
        XCTAssertEqual(matchDocumentTitles(question: "set the tempo in a live set", docs: manuals), Set(manuals.map(\.id)))
        XCTAssertEqual(matchDocumentTitles(question: "new in Live 10", docs: manuals), Set(manuals.map(\.id)))
        XCTAssertEqual(matchDocumentTitles(question: "iPhone camera", docs: phones), ["iPhone15_guide", "iphone-14-guide"])
    }

    func testTitleWordsSharedByDocumentsDoNotCount() {
        let docs = [doc("Serum Guide"), doc("Massive Guide")]
        XCTAssertTrue(matchDocumentTitles(question: "a guide to compression", docs: docs).isEmpty)
        XCTAssertEqual(matchDocumentTitles(question: "serum wavetables", docs: docs), ["Serum Guide"])
    }
}
