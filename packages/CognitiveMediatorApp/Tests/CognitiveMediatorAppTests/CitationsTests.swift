import XCTest

@testable import CognitiveMediatorLogic

final class CitationsTests: XCTestCase {
    private let given = "Semantic Excerpts:\n[manual · p.1] Live makes music.\n---\n[manual] Press [Ctrl] to record."

    private func check(_ answer: String) -> (text: String, removed: Int) {
        checkedCitations(answer, given: given, titles: ["manual"])
    }

    func testRunawayInventedListIsRemovedWithItsHeading() {
        let invented = (1...5).map { "- [manual · line \($0)]" }.joined(separator: "\n")
        let result = check("Live makes music.\n\nSources:\n- [Graph Triples · line 1]\n\(invented)\n- [manu")
        XCTAssertEqual(result.text, "Live makes music.")
        XCTAssertEqual(result.removed, 7)
    }

    func testRealCitationsStayAndRepeatsCollapse() {
        let result = check("Sources:\n- [manual · p. 1]\n- [manual]\n- [manual · p.1]")
        XCTAssertEqual(result.text, "Sources:\n- [manual · p. 1]\n- [manual]")
        XCTAssertEqual(result.removed, 1)
    }

    func testInlineCitationsAndOtherBracketsAreHandled() {
        let result = check("It records [manual · p.9]. Press [Ctrl] [manual · p.1; manual · line 4].")
        XCTAssertEqual(result.text, "It records. Press [Ctrl] [manual · p.1].")
        XCTAssertEqual(result.removed, 2)
    }

    func testAnUntouchedAnswerIsUnchanged() {
        let answer = "# Title\n\n- one [manual · p.1]\n- two\n\n    code"
        XCTAssertEqual(check(answer).text, answer)
        XCTAssertEqual(check(answer).removed, 0)
    }
}
