import CognitiveMediatorCore
import XCTest

@testable import CognitiveMediatorLogic

final class ContentsPassagesTests: XCTestCase {
    private let leaders = (1...8).map { "Topic \($0) .......... \($0 * 3)" }.joined(separator: "\n")
    private let headings = (1...8).map { "3.\($0) Recording Clips" }.joined(separator: "\n")
    private let column = "Routing\n3.17 Recording New Clips\n23\n23\n24\n29\n30\n31\n33"

    func testContentsShapesAreRecognised() {
        XCTAssertTrue(isContentsLike(leaders))
        XCTAssertTrue(isContentsLike(headings))
        XCTAssertTrue(isContentsLike(column))
    }

    func testTablesAndProseAreNot() {
        let amps = (1...12).map { "\($0).5 A at 230 V, model PX-\($0)00" }.joined(separator: "\n")
        let units = (1...12).map { "\($0).5 Nm Torque" }.joined(separator: "\n")
        let prices = [40, 12, 95, 7, 63, 21, 88].map { "Seal kit .......... \($0)" }.joined(separator: "\n")
        let columns = ["310", "180", "95", "314", "217", "88", "318", "194"].joined(separator: "\n")
        let rows = (1...12).map { "PX-\($0)00 flow \($0 * 3) head 4 power \($0 * 25)" }.joined(separator: "\n")
        let prose = Array(repeating: "Press the button to record a new clip.", count: 8).joined(separator: "\n")
        for text in [amps, units, prices, columns, rows, prose] {
            XCTAssertFalse(isContentsLike(text), text)
        }
    }

    func testOnlyAMinorityIsDemoted() {
        func chunks(_ texts: [String]) -> [DocumentChunk] {
            texts.enumerated().map {
                DocumentChunk(id: "d#\($0.offset)", docId: "d", docTitle: "d", page: nil, text: $0.element, embedding: nil)
            }
        }
        XCTAssertEqual(demotedPassages(chunks([leaders, "Some prose.", "More prose."])), [0])
        XCTAssertEqual(demotedPassages(chunks([leaders, headings, "Some prose."])), [])
    }
}
