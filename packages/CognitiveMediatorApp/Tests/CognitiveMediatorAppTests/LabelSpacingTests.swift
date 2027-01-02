import XCTest

@testable import CognitiveMediatorLogic

final class LabelSpacingTests: XCTestCase {
    private func rect(_ box: LabelBox, _ positions: [String: CGPoint]) throws -> CGRect {
        let p = try XCTUnwrap(positions[box.id])
        return CGRect(x: p.x - box.size.width / 2, y: p.y - box.size.height / 2, width: box.size.width, height: box.size.height)
    }

    func testAManualSizedGraphHasNoOverlaps() throws {
        let boxes = (0..<1600).map { i in
            LabelBox(
                id: "n\(i)", wanted: CGPoint(x: 400 + (i % 7) * 20, y: 300 + (i % 5) * 10),
                size: CGSize(width: 40 + (i % 9) * 14, height: 28))
        }
        let positions = spacedOut(boxes)
        let rects = try boxes.map { try rect($0, positions) }
        var overlaps = 0
        for i in rects.indices {
            for j in (i + 1)..<rects.count where rects[i].intersects(rects[j]) { overlaps += 1 }
        }
        XCTAssertEqual(overlaps, 0)
        XCTAssertEqual(positions.count, 1600)
    }

    func testNodesYouPlacedStayPutAndOthersMoveAside() throws {
        let size = CGSize(width: 80, height: 28)
        let boxes = [LabelBox(id: "mine", wanted: .zero, size: size), LabelBox(id: "new", wanted: CGPoint(x: 100, y: 100), size: size)]
        let positions = spacedOut(boxes, fixed: ["mine": CGPoint(x: 100, y: 100)])
        XCTAssertEqual(positions["mine"], CGPoint(x: 100, y: 100))
        XCTAssertFalse(try rect(boxes[0], positions).intersects(rect(boxes[1], positions)))
    }

    func testDotsCoverWhateverIsInViewWithoutPilingUp() throws {
        for (view, scale) in [
            (CGRect(x: -9000, y: 4000, width: 1000, height: 700), CGFloat(1)),
            (CGRect(x: -3000, y: -2000, width: 7000, height: 5000), CGFloat(0.15)),
        ] {
            let dots = dotGrid(in: view, scale: scale)
            XCTAssertLessThanOrEqual(try XCTUnwrap(dots.map(\.x).min()), view.minX)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(dots.map(\.x).max()), view.maxX)
            XCTAssertLessThanOrEqual(try XCTUnwrap(dots.map(\.y).min()), view.minY)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(dots.map(\.y).max()), view.maxY)
            XCTAssertLessThan(dots.count, 6000)
        }
    }

    func testLinkedNodesSettleCloserThanUnlinkedOnes() throws {
        // Two groups whose members start scattered among each other.
        let links = [(0, 2), (0, 4), (0, 6), (1, 3), (1, 5), (1, 7)]
        let points = clustered(spreadSeeds(count: 8, around: .zero), links: links, around: .zero)
        func distance(_ a: Int, _ b: Int) -> CGFloat { hypot(points[a].x - points[b].x, points[a].y - points[b].y) }
        let linked = try XCTUnwrap(links.map { distance($0.0, $0.1) }.max())
        let across = [2, 4, 6].flatMap { a in [3, 5, 7].map { distance(a, $0) } }
        XCTAssertLessThan(linked, across.reduce(0, +) / CGFloat(across.count))
        XCTAssertGreaterThan(distance(2, 4), 40)
    }

    func testSettlingLeavesPlacedNodesAlone() {
        let seeds = [CGPoint(x: 900, y: 10), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)]
        let points = clustered(seeds, links: [(0, 1)], pinned: [0], around: .zero)
        XCTAssertEqual(points[0], seeds[0])
        XCTAssertNotEqual(points[1], points[2])
    }

    func testAFreeSpotIsKept() {
        let box = LabelBox(id: "a", wanted: CGPoint(x: 5, y: 7), size: CGSize(width: 50, height: 28))
        XCTAssertEqual(spacedOut([box])["a"], CGPoint(x: 5, y: 7))
    }

    func testSeedsSpreadFurtherAsTheGraphGrows() {
        func width(_ count: Int) -> CGFloat {
            let xs = spreadSeeds(count: count, around: .zero).map(\.x)
            return (xs.max() ?? 0) - (xs.min() ?? 0)
        }
        XCTAssertGreaterThan(width(1600), 6000)
        XCTAssertGreaterThan(width(1600), width(100) * 3)
        XCTAssertTrue(spreadSeeds(count: 0, around: .zero).isEmpty)
    }

    private func index(_ ids: [String], _ pairs: [(String, String)]) -> GraphIndex {
        GraphIndex(ids: ids, edges: pairs.map { (from: $0.0, to: $0.1) })
    }

    func testUnconnectedNodesAreHiddenUnlessWanted() {
        let graph = index(["a", "b", "alone", "self"], [("a", "b"), ("self", "self")])
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: true), ["a", "b"])
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: true, focus: ["alone", "gone"]), ["a", "b", "alone"])
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: false), ["a", "b", "alone", "self"])
    }

    func testTheOverviewStartsWithTheBestConnectedAndTheirLines() {
        let graph = index(["x", "y", "hub", "p", "q", "r"], [("x", "y"), ("hub", "p"), ("hub", "q"), ("hub", "r")])
        XCTAssertEqual(graph.ranked.first, "hub")
        XCTAssertEqual(graph.links("hub"), 3)
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: true, overview: 4), ["hub", "p", "q", "r"])
    }

    func testAFocusShowsTwoStepsAroundItUpToALimit() {
        let ids = ["hub", "h1", "h2", "h3", "a", "b", "c", "d"]
        let graph = index(ids, [("hub", "h1"), ("hub", "h2"), ("hub", "h3"), ("a", "b"), ("b", "c"), ("c", "d")])
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: true, focus: ["a"], overview: 4), ["hub", "h1", "h2", "h3", "a", "b", "c"])
        XCTAssertEqual(shownNodeIDs(graph, hideUnconnected: true, focus: ["a"], overview: 0, around: 2), ["a", "b"])
    }

    /// A star: one hub per entry, with that many leaves of its own.
    private func stars(_ sizes: [Int]) -> GraphIndex {
        var ids: [String] = []
        var pairs: [(String, String)] = []
        for (n, size) in sizes.enumerated() {
            ids.append("hub\(n)")
            for leaf in 0..<size {
                ids.append("leaf\(n)-\(leaf)")
                pairs.append(("hub\(n)", "leaf\(n)-\(leaf)"))
            }
        }
        return index(ids + ["alone"], pairs)
    }

    func testNodeLevelsAreRelativeToTheGraph() {
        // In a sparse graph, two and three links already stand out.
        let sparse = stars([3, 2, 1, 1, 1])
        XCTAssertEqual([sparse.level("alone"), sparse.level("leaf0-0"), sparse.level("hub1"), sparse.level("hub0")], [1, 1, 2, 3])
        // In a dense one they are ordinary: only the best-connected are picked out.
        let ids = (0..<40).map { "n\($0)" }
        var pairs: [(String, String)] = []
        for i in 0..<40 { for step in 1...3 { pairs.append(("n\(i)", "n\((i + step) % 40)")) } }
        for i in 0..<30 { pairs.append(("big", "n\(i)")) }
        for i in 0..<12 { pairs.append(("middle", "n\(i)")) }
        let dense = index(ids + ["big", "middle"], pairs)
        XCTAssertEqual(dense.level("n35"), 1, "six links is the norm here")
        XCTAssertEqual(dense.level("big"), 3)
        XCTAssertGreaterThan(dense.midLinks, 3)
        XCTAssertGreaterThan(dense.topLinks, dense.midLinks)
    }

    func testChoosingFromABigGraphIsQuick() {
        let ids = (0..<10_000).map { "n\($0)" }
        let graph = index(ids, (1..<10_000).map { ("n\($0)", "n\($0 / 7)") })
        let start = Date()
        let shown = shownNodeIDs(graph, hideUnconnected: true, focus: ["n9999"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        XCTAssertLessThanOrEqual(shown.count, 400)
    }
}
