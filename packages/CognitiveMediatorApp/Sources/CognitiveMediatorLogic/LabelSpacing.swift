import CoreGraphics
import Foundation

/// Pulls linked nodes together and pushes the rest apart, so what belongs together sits together.
/// The spots in `pinned` stay exactly where they are. Too many nodes to do quickly keep their seeds.
public func clustered(_ seeds: [CGPoint], links: [(Int, Int)], pinned: Set<Int> = [], around center: CGPoint) -> [CGPoint] {
    guard seeds.count > 1, seeds.count <= 500 else { return seeds }
    let ideal: CGFloat = 70
    let rounds = 220
    var points = seeds
    let isPinned = seeds.indices.map(pinned.contains)
    for round in 0..<rounds {
        var push = [CGSize](repeating: .zero, count: points.count)
        for i in points.indices {
            // Placed nodes do not move, so what they do to each other does not matter.
            for j in (i + 1)..<points.count where !(isPinned[i] && isPinned[j]) {
                var dx = points[i].x - points[j].x
                var dy = points[i].y - points[j].y
                // Two in one spot part along a direction of their own.
                if dx == 0 && dy == 0 { (dx, dy) = (CGFloat(i % 7) - 3.5, CGFloat(j % 5) - 2.5) }
                let force = ideal * ideal / (dx * dx + dy * dy)
                push[i].width += dx * force
                push[i].height += dy * force
                push[j].width -= dx * force
                push[j].height -= dy * force
            }
        }
        for (a, b) in links {
            let dx = points[a].x - points[b].x
            let dy = points[a].y - points[b].y
            let force = hypot(dx, dy) / ideal
            push[a].width -= dx * force
            push[a].height -= dy * force
            push[b].width += dx * force
            push[b].height += dy * force
        }
        // Moves shrink as it settles.
        let reach = ideal * CGFloat(rounds - round) / CGFloat(rounds)
        for i in points.indices where !isPinned[i] {
            // A pull to the middle keeps separate groups near one another. Weaker sideways, as windows are wide.
            let dx = push[i].width + (center.x - points[i].x) * 1.1
            let dy = push[i].height + (center.y - points[i].y) * 1.6
            let length = max(hypot(dx, dy), 0.01)
            points[i].x += dx / length * min(length, reach)
            points[i].y += dy / length * min(length, reach)
        }
    }
    return points
}

/// A name cut to a length that reads at a glance; the details pane has all of it.
public func shortName(_ name: String, limit: Int = 26) -> String {
    name.count <= limit ? name : name.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
}

/// A node to place: where it would like to be and the room its dot and label need.
public struct LabelBox {
    public let id: String
    public let wanted: CGPoint
    public let size: CGSize

    public init(id: String, wanted: CGPoint, size: CGSize) {
        self.id = id
        self.wanted = wanted
        self.size = size
    }
}

/// Moves each box to the free spot nearest to where it wants to be, so that no two overlap.
/// Ids in `fixed` stay exactly where they are, and the others go around them.
public func spacedOut(_ boxes: [LabelBox], fixed: [String: CGPoint] = [:]) -> [String: CGPoint] {
    let cell: CGFloat = 120
    var taken: [Int: [CGRect]] = [:]
    func rect(_ box: LabelBox, at point: CGPoint) -> CGRect {
        CGRect(x: point.x - box.size.width / 2, y: point.y - box.size.height / 2, width: box.size.width, height: box.size.height)
    }
    func cells(_ r: CGRect) -> [Int] {
        var keys: [Int] = []
        for x in Int((r.minX / cell).rounded(.down))...Int((r.maxX / cell).rounded(.down)) {
            for y in Int((r.minY / cell).rounded(.down))...Int((r.maxY / cell).rounded(.down)) {
                keys.append(x &* 100_003 &+ y)
            }
        }
        return keys
    }
    func isFree(_ r: CGRect) -> Bool {
        !cells(r).contains { taken[$0]?.contains { $0.intersects(r) } ?? false }
    }
    func take(_ r: CGRect) {
        for key in cells(r) { taken[key, default: []].append(r) }
    }

    var result: [String: CGPoint] = [:]
    for box in boxes {
        if let point = fixed[box.id] {
            result[box.id] = point
            take(rect(box, at: point))
        }
    }
    // Rows are a label apart; searching outwards ring by ring finds the closest free slot.
    let step = CGSize(width: 26, height: 15)
    // Boxes that want the same area skip the rings their predecessors already filled.
    var reached: [Int: Int] = [:]
    for box in boxes where fixed[box.id] == nil {
        let area = Int((box.wanted.x / cell).rounded(.down)) &* 100_003 &+ Int((box.wanted.y / cell).rounded(.down))
        var ring = max(0, (reached[area] ?? 0) - 2)
        var placed: CGPoint?
        while placed == nil {
            var best = CGFloat.infinity
            func consider(_ dx: Int, _ dy: Int) {
                let offX = CGFloat(dx) * step.width
                let offY = CGFloat(dy) * step.height
                let distance = offX * offX + offY * offY
                guard distance < best else { return }
                let point = CGPoint(x: box.wanted.x + offX, y: box.wanted.y + offY)
                if isFree(rect(box, at: point)) {
                    best = distance
                    placed = point
                }
            }
            // Only the edge of the ring: its inside was covered by the smaller rings.
            for d in -ring...ring {
                consider(d, -ring)
                consider(d, ring)
                consider(-ring, d)
                consider(ring, d)
            }
            if placed == nil { ring += 1 }
        }
        reached[area] = ring
        if let placed {
            result[box.id] = placed
            take(rect(box, at: placed))
        }
    }
    return result
}

/// Starting spots spread over a wide oval that grows with the node count, so a big graph
/// gets more room instead of being packed into the window. Earlier spots are nearer the middle.
public func spreadSeeds(count: Int, around center: CGPoint, spacing: CGFloat = 75) -> [CGPoint] {
    let goldenAngle = 2.399963229728653
    return (0..<max(count, 0)).map { i in
        let radius = spacing * CGFloat((Double(i) + 0.5).squareRoot())
        let angle = Double(i) * goldenAngle
        return CGPoint(
            x: center.x + CGFloat(cos(angle)) * radius * 1.4,
            y: center.y + CGFloat(sin(angle)) * radius * 0.75)
    }
}

/// Who is connected to whom, worked out once each time the graph changes.
public struct GraphIndex {
    /// Each node's neighbours, best-connected first.
    public private(set) var neighbours: [String: [String]] = [:]
    /// Every id, best-connected first; ties keep the order they came in.
    public private(set) var ranked: [String] = []
    public private(set) var rank: [String: Int] = [:]
    /// Links needed for the middle and top levels, set by how connected this graph is.
    public private(set) var midLinks = 2
    public private(set) var topLinks = 3

    public init(ids: [String] = [], edges: [(from: String, to: String)] = []) {
        let known = Set(ids)
        var links: [String: Set<String>] = [:]
        for edge in edges where edge.from != edge.to && known.contains(edge.from) && known.contains(edge.to) {
            links[edge.from, default: []].insert(edge.to)
            links[edge.to, default: []].insert(edge.from)
        }
        ranked = ids.enumerated().sorted {
            let a = links[$0.element]?.count ?? 0
            let b = links[$1.element]?.count ?? 0
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        rank = Dictionary(ranked.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let order = rank
        neighbours = links.mapValues { $0.sorted { order[$0, default: 0] < order[$1, default: 0] } }
        // Roughly the top quarter and the top twentieth of the connected nodes.
        let counts = links.values.map(\.count).sorted()
        if !counts.isEmpty {
            midLinks = max(2, counts[counts.count * 3 / 4])
            topLinks = max(midLinks + 1, counts[counts.count * 19 / 20])
        }
    }

    public func level(_ id: String) -> Int {
        let count = links(id)
        return count >= topLinks ? 3 : count >= midLinks ? 2 : 1
    }

    public func links(_ id: String) -> Int { neighbours[id]?.count ?? 0 }
}

/// The ids to draw. With `hideUnconnected`: an overview of the best-connected nodes and their
/// neighbours, plus whatever the user is after (`focus`) and up to two steps around it.
public func shownNodeIDs(
    _ graph: GraphIndex, hideUnconnected: Bool, focus: [String] = [],
    overview: Int = 300, around: Int = 100
) -> Set<String> {
    guard hideUnconnected else { return Set(graph.ranked) }
    var shown: Set<String> = []
    for id in graph.ranked {
        guard shown.count < overview, graph.links(id) > 0 else { break }
        shown.insert(id)
        for near in graph.neighbours[id] ?? [] where shown.count < overview { shown.insert(near) }
    }
    var near: Set<String> = []
    var step = focus.filter { graph.rank[$0] != nil }
    for distance in 0...2 {
        var next: [String] = []
        for id in step where near.count < around && !near.contains(id) {
            near.insert(id)
            if distance < 2 { next += graph.neighbours[id] ?? [] }
        }
        step = next
    }
    return shown.union(near)
}

/// Background dots for just the part of the canvas in view, so the grid seems to go on forever.
/// The spacing doubles when zoomed far out, keeping the dot count steady.
public func dotGrid(in visible: CGRect, scale: CGFloat) -> [CGPoint] {
    var spacing: CGFloat = 28
    while spacing * scale < 14 { spacing *= 2 }
    var dots: [CGPoint] = []
    // Multiples of the spacing, so dots stay put while panning.
    for x in stride(from: (visible.minX / spacing).rounded(.down) * spacing, through: visible.maxX + spacing, by: spacing) {
        for y in stride(from: (visible.minY / spacing).rounded(.down) * spacing, through: visible.maxY + spacing, by: spacing) {
            dots.append(CGPoint(x: x, y: y))
        }
    }
    return dots
}
