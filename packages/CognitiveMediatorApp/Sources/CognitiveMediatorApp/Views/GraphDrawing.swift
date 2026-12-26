import SwiftUI
import CognitiveMediatorCore
import CognitiveMediatorLogic

/// Far enough out to see a graph of a few thousand nodes at once.
let minCanvasScale: CGFloat = 0.06
let maxCanvasScale: CGFloat = 3.5

/// Draws the graph. Size and strength say how connected a node is; colour is kept for hubs and focus.
/// `Animatable`, so zooming and panning to something glides there.
struct GraphDrawing: View, Animatable {
    let nodes: [NodeBridge]
    let edges: [EdgeBridge]
    let positions: [String: CGPoint]
    let index: GraphIndex
    var scale: CGFloat
    var offset: CGSize
    /// The uncovered area's corner and size, in the edge-to-edge canvas.
    let origin: CGPoint
    let viewSize: CGSize
    let selectedID: String?
    let hoveredID: String?
    /// The nodes in focus; everything else recedes. Nil when nothing is in focus.
    let lit: Set<String>?
    /// Named at any zoom and on top of everything else, most important first.
    let named: [String]
    /// The answer's connections as "source\ntarget" labels, or nil when no answer is on show.
    let path: Set<String>?
    @Environment(\.colorScheme) private var colorScheme

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(scale, AnimatablePair(offset.width, offset.height)) }
        set {
            scale = newValue.first
            offset = CGSize(width: newValue.second.first, height: newValue.second.second)
        }
    }

    /// Radius in the graph, and the smallest it gets on screen.
    private func radius(level: Int) -> CGFloat {
        let size: (graph: CGFloat, screen: CGFloat) = level == 3 ? (13, 6) : level == 2 ? (8, 3.5) : (4.5, 1.8)
        return max(size.graph, size.screen / scale)
    }

    private func color(level: Int) -> Color {
        if level == 3 { return .accentColor }
        return level == 2 ? .accentColor.opacity(colorScheme == .dark ? 0.75 : 0.55) : .primary.opacity(0.32)
    }

    var body: some View {
        let shownIDs = Set(nodes.map(\.id))
        let labels = Dictionary(nodes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        let onTop = Set(named)
        let ranked = nodes.filter { !onTop.contains($0.id) && lit?.contains($0.id) != false }
            .sorted { index.rank[$0.id, default: .max] < index.rank[$1.id, default: .max] }

        Canvas { context, size in
            // The same colour that sits behind the names, so their boxes do not show.
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .windowBackgroundColor)))
            let scale = max(self.scale, minCanvasScale)
            let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
            context.translateBy(x: origin.x + center.x + offset.width, y: origin.y + center.y + offset.height)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -center.x, y: -center.y)

            let view = CGRect(
                x: center.x - (origin.x + center.x + offset.width) / scale,
                y: center.y - (origin.y + center.y + offset.height) / scale,
                width: size.width / scale, height: size.height / scale
            )
            drawGrid(in: view, context)

            var focused: [(path: Path, middle: CGPoint, relation: String)] = []
            for edge in edges {
                guard shownIDs.contains(edge.from), shownIDs.contains(edge.to),
                    let from = positions[edge.from], let to = positions[edge.to]
                else { continue }
                // A gentle arc; longer lines bow further, so they don't pile up on one another.
                let bow = CGSize(width: -(to.y - from.y) * 0.07, height: (to.x - from.x) * 0.07)
                let middle = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
                let line = Path { p in
                    p.move(to: from)
                    p.addQuadCurve(to: to, control: CGPoint(x: middle.x + bow.width, y: middle.y + bow.height))
                }
                if isFocused(edge, labels) {
                    focused.append((line, CGPoint(x: middle.x + bow.width / 2, y: middle.y + bow.height / 2), edge.relation))
                    continue
                }
                let isHovered = lit == nil && hoveredID != nil && (edge.from == hoveredID || edge.to == hoveredID)
                let isLit = lit.map { $0.contains(edge.from) && $0.contains(edge.to) && selectedID == nil && path == nil } ?? true
                let shade = isHovered ? Color.accentColor.opacity(0.6) : .primary.opacity(isLit ? 0.2 : 0.1)
                context.stroke(line, with: .color(shade), lineWidth: max(1, 0.5 / scale))
            }
            for edge in focused {
                context.stroke(edge.path, with: .color(.accentColor), style: StrokeStyle(lineWidth: max(2, 1.5 / scale), lineCap: .round))
            }

            // Only draw what is on screen; a large manual has thousands of nodes.
            let visible = view.insetBy(dx: -200, dy: -40)
            for node in nodes {
                guard let at = positions[node.id], visible.contains(at) else { continue }
                let level = index.level(node.id)
                let isLit = lit?.contains(node.id) ?? true
                draw(node.id, level: level, at: at, isLit: isLit, context)
            }

            // Names keep off the dots in focus, as well as off each other.
            var used = named.compactMap { id in
                positions[id].map { at in
                    let radius = max(self.radius(level: index.level(id)), 7)
                    return CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2)
                }
            }
            nameFocus(labels, visible, &used, context)
            nameRest(ranked, visible, &used, context)
            if focused.count <= 12 && scale > 0.5 {
                for edge in focused { nameLine(edge.relation, at: edge.middle, &used, context) }
            }
        }
    }

    private func isFocused(_ edge: EdgeBridge, _ labels: [String: String]) -> Bool {
        if let selectedID { return edge.from == selectedID || edge.to == selectedID }
        guard let path, let from = labels[edge.from], let to = labels[edge.to] else { return false }
        return path.contains("\(from)\n\(to)")
    }

    private func drawGrid(in view: CGRect, _ context: GraphicsContext) {
        // Dots keep the same size on screen at any zoom.
        let dot = 0.75 / scale
        var grid = Path()
        for at in dotGrid(in: view, scale: scale) {
            grid.addEllipse(in: CGRect(x: at.x - dot, y: at.y - dot, width: dot * 2, height: dot * 2))
        }
        context.fill(grid, with: .color(.primary.opacity(0.07)))
    }

    private func draw(_ id: String, level: Int, at: CGPoint, isLit: Bool, _ context: GraphicsContext) {
        let isInFocus = lit != nil && isLit
        let radius = isInFocus ? max(self.radius(level: level), 7) : self.radius(level: level)
        let disc = Path(ellipseIn: CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2))
        // Opaque underneath, so lines do not show through.
        context.fill(disc, with: .color(Color(nsColor: .windowBackgroundColor)))
        let shade = isInFocus && (selectedID != nil || path != nil) ? Color.accentColor : color(level: level)
        context.fill(disc, with: .color(shade.opacity(isLit ? 1 : 0.35)))
        if id == selectedID || id == hoveredID {
            let gap = 4 / scale
            let ring = CGRect(x: at.x - radius - gap, y: at.y - radius - gap, width: (radius + gap) * 2, height: (radius + gap) * 2)
            context.stroke(Path(ellipseIn: ring), with: .color(.accentColor), lineWidth: 2 / scale)
        }
    }

    /// Names the nodes in focus, stepping aside where another name already is.
    private func nameFocus(_ labels: [String: String], _ visible: CGRect, _ used: inout [CGRect], _ context: GraphicsContext) {
        for id in named {
            guard let at = positions[id], visible.contains(at), let label = labels[id] else { continue }
            let isMain = id == selectedID
            let points = isMain ? max(13, 13 / scale) : max(10, 11 / scale)
            let text = context.resolve(
                Text(isMain ? label : shortName(label)).font(.system(size: points, weight: isMain ? .semibold : .medium)).foregroundStyle(
                    .primary))
            let size = text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
            let gap = max(radius(level: index.level(id)), 7) + 4 / scale + size.height / 2
            // Below the dot, or above it or further down if another name is there.
            let spots = [gap, -gap, gap + size.height, -gap - size.height].map {
                CGRect(x: at.x - size.width / 2, y: at.y + $0 - size.height / 2, width: size.width, height: size.height)
            }
            let box = spots.first { spot in !used.contains { $0.intersects(spot) } } ?? spots[0]
            used.append(box)
            context.fill(
                Path(roundedRect: box.insetBy(dx: -3 / scale, dy: 0), cornerRadius: 4 / scale),
                with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.85)))
            context.draw(text, at: CGPoint(x: box.midX, y: box.midY), anchor: .center)
        }
    }

    /// Names as many others as fit, best-connected first, at a size that reads at any zoom. Zooming in makes room for more.
    private func nameRest(_ ranked: [NodeBridge], _ visible: CGRect, _ used: inout [CGRect], _ context: GraphicsContext) {
        let points = max(10, 10.5 / scale)
        for node in ranked {
            guard let at = positions[node.id], visible.contains(at) else { continue }
            let level = index.level(node.id)
            let name = shortName(node.label)
            // Close enough to tell whether it fits, and far cheaper than measuring every name.
            let size = CGSize(width: CGFloat(name.count) * points * 0.56, height: points * 1.3)
            // Below the dot, or above it if another name is there.
            let gap = radius(level: level) + 3 / scale
            let spots = [
                CGPoint(x: at.x - size.width / 2, y: at.y + gap), CGPoint(x: at.x - size.width / 2, y: at.y - gap - size.height),
            ].map { CGRect(origin: $0, size: size) }
            guard let box = spots.first(where: { spot in !used.contains { $0.intersects(spot) } }) else { continue }
            used.append(box)
            // Lines pass behind the name, not through it.
            context.fill(
                Path(roundedRect: box, cornerRadius: 4 / scale), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.75)))
            let text = Text(name).font(.system(size: points, weight: level == 1 ? .regular : .medium))
                .foregroundStyle(level == 1 ? .secondary : .primary)
            context.draw(text, at: CGPoint(x: box.midX, y: box.midY), anchor: .center)
        }
    }

    private func nameLine(_ relation: String, at: CGPoint, _ used: inout [CGRect], _ context: GraphicsContext) {
        let text = context.resolve(Text(readableRelation(relation)).font(.system(size: max(9, 10 / scale))).foregroundStyle(.secondary))
        let size = text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
        let box = CGRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height)
        if used.contains(where: { $0.intersects(box) }) { return }
        used.append(box)
        context.fill(
            Path(roundedRect: box.insetBy(dx: -4 / scale, dy: -1 / scale), cornerRadius: 4 / scale),
            with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.9)))
        context.draw(text, at: at, anchor: .center)
    }
}
