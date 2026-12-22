import AppKit
import SwiftUI
import CognitiveMediatorCore
import CognitiveMediatorLogic

struct GraphCanvasView: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var dragState = NodeDragTracker()

    private func withMotion(_ animation: Animation, _ action: () -> Void) {
        if reduceMotion {
            action()
        } else {
            withAnimation(animation, action)
        }
    }

    private func nodeAccessibilityValue(for node: NodeBridge) -> String {
        let connectionCount = state.graphIndex.links(node.id)
        let connectionsText = connectionCount == 1 ? "1 connection" : "\(connectionCount) connections"
        if let kind = node.kind, !kind.isEmpty {
            return "\(kind), \(connectionsText)"
        }
        return connectionsText
    }

    private final class NodeDragTracker: ObservableObject {
        var activeNodeID: String? = nil
        var startPos: CGPoint = .zero
    }

    /// Far enough out to see a graph of a few thousand nodes at once.
    private let minScale: CGFloat = 0.06

    /// Three levels that stay distinct at any zoom: size in the graph, smallest size on screen, colour.
    private func nodeLevel(links: Int, kind: String) -> (size: CGFloat, onScreen: CGFloat, color: Color) {
        if links >= 3 { return (13, 7, .pink) }
        if links == 2 { return (9, 4.5, .orange) }
        return (5, 2, nodeColor(for: kind))
    }

    private func nodeColor(for kind: String) -> Color {
        switch kind {
        case "Person": return .blue
        case "Organization": return .purple
        case "Technology": return .teal
        case "Date": return .orange
        case "Location": return .green
        case "Artifact": return .indigo
        default: return Color(red: 0.60, green: 0.68, blue: 0.82)
        }
    }

    private func connectedNodeIDs(for selectedID: String?) -> Set<String> {
        guard let selectedID else { return [] }
        return Set(state.graphIndex.neighbours[selectedID] ?? []).union([selectedID])
    }

    private func toCanvas(_ pt: CGPoint, in size: CGSize) -> CGPoint {
        let scale = max(state.canvasScale, minScale)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let ux = pt.x - state.canvasOffset.width
        let uy = pt.y - state.canvasOffset.height
        return CGPoint(
            x: center.x + (ux - center.x) / scale,
            y: center.y + (uy - center.y) / scale
        )
    }

    private func shownNodes() -> [NodeBridge] {
        guard state.hideUnconnectedNodes else { return state.nodes }
        // What the user is after, most specific first, so it survives the limit.
        var focus: [String] = []
        if let id = state.selectedNode?.id { focus.append(id) }
        focus += state.latestTrace?.matchedNodes ?? []
        let filter = state.nodeFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !filter.isEmpty {
            focus += state.nodes.filter {
                $0.label.lowercased().contains(filter) || ($0.kind?.lowercased().contains(filter) ?? false)
            }.map(\.id)
        }
        let ids = shownNodeIDs(state.graphIndex, hideUnconnected: true, focus: focus)
        return state.nodes.filter { ids.contains($0.id) }
    }

    private func nearestNode(in shown: [NodeBridge], to pt: CGPoint, maxDist: CGFloat) -> NodeBridge? {
        var best: NodeBridge? = nil
        var bestD2 = maxDist * maxDist
        for node in shown {
            guard let pos = state.nodePositions[node.id] else { continue }
            let dx = pos.x - pt.x
            let dy = pos.y - pt.y
            let d2 = dx * dx + dy * dy
            if d2 <= bestD2 {
                bestD2 = d2
                best = node
            }
        }
        return best
    }

    var body: some View {
        let selectedID = state.selectedNode?.id
        let neighbors = connectedNodeIDs(for: selectedID)
        let matchedSet = Set(state.latestTrace?.matchedNodes ?? [])
        let filterText = state.nodeFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Below this zoom the text is too small to read.
        let showAllLabels = state.canvasScale > 0.3 || !filterText.isEmpty

        let shown = shownNodes()
        let shownIDs = Set(shown.map(\.id))
        let kinds = Dictionary(state.nodes.map { ($0.id, $0.kind ?? "") }, uniquingKeysWith: { first, _ in first })

        GeometryReader { geo in
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RadialGradient(
                            colors: [Color.accentColor.opacity(0.08), Color.clear],
                            center: .center,
                            startRadius: 50,
                            endRadius: 500
                        )
                    )

                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let scale = max(state.canvasScale, minScale)
                    let offset = state.canvasOffset
                    context.translateBy(x: center.x + offset.width, y: center.y + offset.height)
                    context.scaleBy(x: scale, y: scale)
                    context.translateBy(x: -center.x, y: -center.y)

                    let view = CGRect(
                        x: center.x - (center.x + offset.width) / scale,
                        y: center.y - (center.y + offset.height) / scale,
                        width: size.width / scale, height: size.height / scale
                    )
                    // Dots keep the same size on screen at any zoom.
                    let dot = 1 / scale
                    var grid = Path()
                    for pt in dotGrid(in: view, scale: scale) {
                        grid.addEllipse(in: CGRect(x: pt.x - dot, y: pt.y - dot, width: dot * 2, height: dot * 2))
                    }
                    context.fill(grid, with: .color(Color.secondary.opacity(0.16)))

                    for edge in state.edges {
                        guard shownIDs.contains(edge.from), shownIDs.contains(edge.to),
                              let pFrom = state.nodePositions[edge.from], let pTo = state.nodePositions[edge.to] else { continue }
                        // A gentle arc; longer lines bow further, so they don't pile up on one another.
                        let mid = CGPoint(x: (pFrom.x + pTo.x) / 2, y: (pFrom.y + pTo.y) / 2)
                        let bow = CGSize(width: -(pTo.y - pFrom.y) * 0.12, height: (pTo.x - pFrom.x) * 0.12)
                        let path = Path { p in
                            p.move(to: pFrom)
                            p.addQuadCurve(to: pTo, control: CGPoint(x: mid.x + bow.width, y: mid.y + bow.height))
                        }
                        let isTrace = state.latestTrace?.matchedTriples.contains(where: {
                            $0.source.lowercased() == edge.from.lowercased() || $0.target.lowercased() == edge.to.lowercased()
                        }) ?? false
                        let isSelEdge = selectedID != nil && (edge.from == selectedID || edge.to == selectedID)

                        // Plain lines fade from one node's colour to the other's.
                        let shading: GraphicsContext.Shading
                        if selectedID != nil {
                            shading = .color(isSelEdge ? .blue.opacity(0.9) : .secondary.opacity(0.10))
                        } else if isTrace {
                            shading = .color(.cyan)
                        } else {
                            let ends = [edge.from, edge.to].map { nodeColor(for: kinds[$0] ?? "").opacity(0.32) }
                            shading = .linearGradient(Gradient(colors: ends), startPoint: pFrom, endPoint: pTo)
                        }
                        let lineWidth: CGFloat = selectedID != nil ? (isSelEdge ? 2.4 : 0.8) : (isTrace ? 2.2 : 1.1)
                        context.stroke(path, with: shading, style: StrokeStyle(lineWidth: max(lineWidth, 0.5 / scale), lineCap: .round))

                        if (selectedID != nil && isSelEdge) || (selectedID == nil && isTrace) {
                            let labelPos = CGPoint(x: mid.x + bow.width / 2, y: mid.y + bow.height / 2 - 8)
                            let text = Text(edge.relation).font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundColor(selectedID != nil ? .blue : .cyan)
                            context.draw(text, at: labelPos, anchor: .center)
                        }
                    }

                    // Only draw what is on screen; a large manual has thousands of nodes.
                    let visible = view.insetBy(dx: -200, dy: -40)

                    for node in shown {
                        guard let pos = state.nodePositions[node.id], visible.contains(pos) else { continue }
                        let isSelected = selectedID == node.id
                        let isNeighbor = selectedID != nil && !isSelected && neighbors.contains(node.id)
                        let isMatched = matchedSet.contains(node.id)
                        let matchesFilter = filterText.isEmpty || node.label.lowercased().contains(filterText) || (node.kind?.lowercased().contains(filterText.lowercased()) ?? false)
                        let isDimmed = !matchesFilter || (selectedID != nil && !neighbors.contains(node.id))

                        // Better-connected nodes are bigger and coloured differently, even zoomed far out.
                        let links = state.graphIndex.links(node.id)
                        let level = nodeLevel(links: links, kind: node.kind ?? "")
                        let sized = max(level.size, level.onScreen / scale)
                        let radius: CGFloat = isSelected || isMatched || isNeighbor ? max(sized, 9) : sized
                        let color = level.color.opacity(isDimmed ? 0.18 : 0.92)
                        let dotRect = CGRect(x: pos.x - radius, y: pos.y - radius, width: radius * 2, height: radius * 2)
                        // A flat translucent disc as a glow: far cheaper than a blur or shadow.
                        if links > 1 && !isDimmed {
                            context.fill(Path(ellipseIn: dotRect.insetBy(dx: -radius * 0.8, dy: -radius * 0.8)), with: .color(color.opacity(0.16)))
                        }
                        context.fill(Path(ellipseIn: dotRect), with: .color(color))

                        if isSelected || isMatched {
                            let ringColor: Color = isSelected ? .blue : .cyan
                            context.stroke(Path(ellipseIn: dotRect.insetBy(dx: -2.5, dy: -2.5)), with: .color(ringColor), lineWidth: 2)
                        }

                        let mustShowLabel = (!filterText.isEmpty && matchesFilter) || isSelected || isNeighbor || isMatched
                        if mustShowLabel || (showAllLabels && !isDimmed) {
                            let labelPos = CGPoint(x: pos.x, y: pos.y + radius + 8)
                            let labelText = Text(node.label)
                                .font(.system(size: isSelected ? 12 : 10, weight: isSelected ? .bold : .medium, design: .rounded))
                                .foregroundColor(isDimmed ? .secondary.opacity(0.3) : .primary)
                            context.draw(labelText, at: labelPos, anchor: .center)
                        }
                    }

                    // Zoomed out, the other names are hidden; still name the hubs, at a readable size.
                    if !showAllLabels && selectedID == nil {
                        var used: [CGRect] = []
                        let hubs = shown.filter { state.graphIndex.links($0.id) >= 3 }
                            .sorted { state.graphIndex.rank[$0.id, default: .max] < state.graphIndex.rank[$1.id, default: .max] }
                            .prefix(20)
                        for node in hubs {
                            guard let pos = state.nodePositions[node.id], visible.contains(pos) else { continue }
                            let at = CGPoint(x: pos.x, y: pos.y + 16 / scale)
                            let width = CGFloat(node.label.count) * 7 / scale
                            let box = CGRect(x: at.x - width / 2, y: at.y - 7 / scale, width: width, height: 14 / scale)
                            if used.contains(where: { $0.intersects(box) }) { continue }
                            used.append(box)
                            context.draw(Text(node.label).font(.system(size: 11 / scale, weight: .bold, design: .rounded)).foregroundColor(.primary), at: at, anchor: .center)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let hitRadius = 20.0 / max(state.canvasScale, minScale)
                            if dragState.activeNodeID == nil,
                               abs(val.translation.width) < 4, abs(val.translation.height) < 4,
                               let hit = nearestNode(in: shown, to: toCanvas(val.startLocation, in: geo.size), maxDist: hitRadius),
                               let pos = state.nodePositions[hit.id] {
                                dragState.activeNodeID = hit.id
                                dragState.startPos = pos
                                state.isDraggingNode = true
                            }
                            if let id = dragState.activeNodeID {
                                let scale = max(state.canvasScale, minScale)
                                state.nodePositions[id] = CGPoint(
                                    x: dragState.startPos.x + val.translation.width / scale,
                                    y: dragState.startPos.y + val.translation.height / scale
                                )
                            }
                        }
                        .onEnded { val in
                            let moved = hypot(val.translation.width, val.translation.height)
                            if moved < 5 {
                                let hitRadius = 22.0 / max(state.canvasScale, minScale)
                                if let hit = nearestNode(in: shown, to: toCanvas(val.location, in: geo.size), maxDist: hitRadius) {
                                    withMotion(.spring(response: 0.3, dampingFraction: 0.8)) {
                                        state.selectedNode = hit
                                        state.showInspector = true
                                    }
                                } else {
                                    withMotion(.spring(response: 0.3, dampingFraction: 0.8)) {
                                        state.selectedNode = nil
                                        state.showInspector = false
                                    }
                                }
                            } else if dragState.activeNodeID != nil {
                                state.autoSave()
                            }
                            dragState.activeNodeID = nil
                            state.isDraggingNode = false
                        }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Knowledge graph canvas")
                .accessibilityValue("\(shown.count) nodes, \(state.edges.count) edges")
                .accessibilityChildren {
                    let visibleNodes = shown.filter { node in
                        guard state.nodePositions[node.id] != nil else { return false }
                        if filterText.isEmpty { return true }
                        return node.label.lowercased().contains(filterText)
                            || (node.kind?.lowercased().contains(filterText) ?? false)
                    }
                    // A button for every one of thousands of nodes would stall the window.
                    ForEach(visibleNodes.prefix(300), id: \.id) { node in
                        Button(node.label) {
                            withMotion(.spring(response: 0.3, dampingFraction: 0.8)) {
                                state.selectedNode = node
                                state.showInspector = true
                            }
                        }
                        .accessibilityLabel(node.label)
                        .accessibilityValue(nodeAccessibilityValue(for: node))
                        .accessibilityAddTraits(selectedID == node.id ? .isSelected : [])
                    }
                }

                if state.nodes.isEmpty && state.isBuildingGraph {
                    ProgressView("Building the graph…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if state.nodes.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus").font(.system(size: 36)).foregroundStyle(.secondary)
                        Text("Knowledge Graph is Empty").font(.headline)
                        Text("Drop a PDF, .txt or .md file anywhere here, or switch to Document Studio to ingest text.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if shown.isEmpty && !state.nodes.isEmpty {
                    Text("No connected nodes. Turn off “Hide unconnected nodes” in Settings to see all \(state.nodes.count).")
                        .font(.caption)
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if !shown.isEmpty {
                    HStack(spacing: 10) {
                        ForEach([1, 2, 3], id: \.self) { links in
                            let level = nodeLevel(links: links, kind: "")
                            HStack(spacing: 4) {
                                Circle().fill(level.color).frame(width: level.onScreen * 2, height: level.onScreen * 2)
                                Text(links == 1 ? "1 connection" : links == 2 ? "2" : "3 or more")
                            }
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
                }

                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Button(action: { state.canvasSize = geo.size; arrangeNodes(in: geo.size, keepPlaced: false) }) {
                            Label("Auto Layout", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue.opacity(0.8))

                        Button(action: {
                            withMotion(.spring(response: 0.35, dampingFraction: 0.8)) {
                                state.canvasScale = 1.0
                                state.canvasOffset = .zero
                                state.lastScale = 1.0
                                state.lastPanOffset = .zero
                            }
                        }) {
                            Label("Reset View", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)

                        TextField("Filter nodes...", text: $state.nodeFilter)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)

                        Text(shown.count == state.nodes.count
                             ? "\(shown.count) nodes • \(state.edges.count) edges"
                             : "\(shown.count) of \(state.nodes.count) nodes • \(state.edges.count) edges")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                    .padding(.bottom, 20)
                }
            }
            .clipped()
            .onHover { hovering in state.isHoveringCanvas = hovering }
            .onDisappear {
                if let monitor = state.scrollMonitor { NSEvent.removeMonitor(monitor); state.scrollMonitor = nil }
                if let pan = state.panMonitor { NSEvent.removeMonitor(pan); state.panMonitor = nil }
            }
            .onAppear {
                if state.scrollMonitor == nil {
                    state.scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                        guard state.selectedTab == .graph, !state.showSettings, let win = event.window else { return event }
                        let loc = event.locationInWindow
                        let inGraphArea = loc.x > 220 && loc.x < (state.showInspector ? win.frame.width - 320 : win.frame.width) && loc.y > 75 && loc.y < win.frame.height - 95
                        guard inGraphArea else { return event }
                        let dy = event.scrollingDeltaY
                        if dy != 0 {
                            let factor = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
                            let next = max(minScale, min(3.5, state.canvasScale * (1.0 + dy * factor)))
                            DispatchQueue.main.async { state.canvasScale = next; state.lastScale = next }
                        }
                        return nil
                    }
                }
                if state.panMonitor == nil {
                    state.panMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
                        switch event.type {
                        case .leftMouseDown:
                            if state.selectedTab == .graph && !state.showSettings,
                               let win = event.window,
                               event.locationInWindow.x > 220,
                               event.locationInWindow.x < (state.showInspector ? win.frame.width - 320 : win.frame.width),
                               event.locationInWindow.y > 80,
                               event.locationInWindow.y < win.frame.height - 95 {
                                state.panDragOrigin = event.locationInWindow
                                state.lastPanOffset = state.canvasOffset
                            } else {
                                state.panDragOrigin = nil
                            }
                        case .leftMouseDragged:
                            guard let origin = state.panDragOrigin, !state.isDraggingNode else { return event }
                            let dx = event.locationInWindow.x - origin.x
                            let dy = event.locationInWindow.y - origin.y
                            if abs(dx) > 3 || abs(dy) > 3 {
                                DispatchQueue.main.async {
                                    state.canvasOffset = CGSize(width: state.lastPanOffset.width + dx, height: state.lastPanOffset.height - dy)
                                }
                            }
                        case .leftMouseUp:
                            if state.panDragOrigin != nil && !state.isDraggingNode { state.lastPanOffset = state.canvasOffset }
                            state.panDragOrigin = nil
                        default: break
                        }
                        return event
                    }
                }
                arrangeNodes(in: geo.size)
            }
            .onChange(of: state.nodes.count) { _ in arrangeNodes(in: geo.size) }
            // Hidden nodes are never placed, so place any that come into view.
            .onChange(of: shownIDs) { _ in arrangeNodes(in: geo.size) }
            .onChange(of: geo.size) { newSize in
                state.canvasSize = newSize
                if state.nodePositions.isEmpty {
                    arrangeNodes(in: newSize)
                }
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { val in state.canvasScale = max(minScale, min(3.5, state.lastScale * val)) }
                    .onEnded { _ in state.lastScale = state.canvasScale }
            )
        }
    }

    private func arrangeNodes(in size: CGSize, keepPlaced: Bool = true) {
        let nodes = shownNodes()
        let count = nodes.count
        guard count > 0, size.width > 40, size.height > 40 else { return }
        if keepPlaced && nodes.allSatisfy({ state.nodePositions[$0.id] != nil }) { return }
        // Best-connected first, so they sit in the middle of the spiral and get first pick of room.
        let graph = state.graphIndex
        let ordered = nodes.sorted { graph.rank[$0.id, default: .max] < graph.rank[$1.id, default: .max] }
        let seeds = spreadSeeds(count: count, around: CGPoint(x: size.width / 2, y: size.height / 2))
        // No pulling linked nodes together: that would break up the spiral.
        var pos = Dictionary(zip(ordered.map(\.id), seeds), uniquingKeysWith: { first, _ in first })
        // A node that has just come into view starts beside a placed neighbour, not out on the spiral.
        if keepPlaced {
            for node in ordered where state.nodePositions[node.id] == nil {
                if let near = graph.neighbours[node.id]?.lazy.compactMap({ state.nodePositions[$0] }).first {
                    pos[node.id] = near
                }
            }
        }
        // Give every dot and its label room of their own.
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        // A box is centred a little below its dot, where the label is drawn.
        let drop: CGFloat = 8
        let boxes = ordered.compactMap { node -> LabelBox? in
            guard let p = pos[node.id] else { return nil }
            let width = (node.label as NSString).size(withAttributes: [.font: font]).width
            return LabelBox(id: node.id, wanted: CGPoint(x: p.x, y: p.y + drop), size: CGSize(width: max(width, 14) + 12, height: 30))
        }
        let ids = Set(nodes.map(\.id))
        let fixed = keepPlaced ? state.nodePositions.filter { ids.contains($0.key) }.mapValues { CGPoint(x: $0.x, y: $0.y + drop) } : [:]
        let spaced = spacedOut(boxes, fixed: fixed).mapValues { CGPoint(x: $0.x, y: $0.y - drop) }
        withMotion(.spring(response: 0.5, dampingFraction: 0.78)) { state.nodePositions = spaced }
    }
}
