import AppKit
import CognitiveMediatorCore
import CognitiveMediatorLogic
import SwiftUI

struct GraphCanvasView: View {
    @ObservedObject var state: AppState
    @StateObject private var dragState = NodeDragTracker()
    @State private var regions = CanvasRegions()
    @State private var hoveredID: String?

    private func nodeAccessibilityValue(for node: NodeBridge) -> String {
        let connectionCount = state.graphIndex.links(node.id)
        let connectionsText = connectionCount == 1 ? "1 connection" : "\(connectionCount) connections"
        if let kind = node.kind, !kind.isEmpty {
            return "\(kind), \(connectionsText)"
        }
        return connectionsText
    }

    /// Where the canvas is uncovered and where the controls sit, for the scroll and pan monitors.
    private final class CanvasRegions {
        let visible = NSView()
        let searchBar = NSView()
        let buttons = NSView()

        func isOnCanvas(_ event: NSEvent) -> Bool {
            func holds(_ view: NSView) -> Bool {
                event.window === view.window && view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
            return holds(visible) && !holds(searchBar) && !holds(buttons)
        }
    }

    private struct Probe: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private final class NodeDragTracker: ObservableObject {
        var activeNodeID: String? = nil
        var startPos: CGPoint = .zero
    }

    private func toCanvas(_ pt: CGPoint, in size: CGSize) -> CGPoint {
        let scale = max(state.canvasScale, minCanvasScale)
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
        focus += state.answerNodeIDs
        focus += matches(filterText).map(\.id)
        if let scoped = state.scopedNodeIDs { focus += state.graphIndex.ranked.filter(scoped.contains) }
        var ids = shownNodeIDs(state.graphIndex, hideUnconnected: true, focus: focus)
        // Every direct neighbour of the selection, even past the limit around it.
        if let id = state.selectedNode?.id { ids.formUnion(state.graphIndex.neighbours[id] ?? []) }
        return state.nodes.filter { ids.contains($0.id) }
    }

    /// What is being typed, once it is long enough to mean something.
    private var filterText: String {
        let typed = state.currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return typed.count < 2 ? "" : typed
    }

    /// The nodes named by what is being typed. A whole question usually names none, and changes nothing.
    private func matches(_ filter: String) -> [NodeBridge] {
        guard !filter.isEmpty else { return [] }
        return state.nodes.filter {
            $0.label.lowercased().contains(filter) || ($0.kind?.lowercased().contains(filter) ?? false)
        }
    }

    /// What is in focus, most specific first: what is being typed, the selection, the open answer, the chosen document.
    private func focus() -> (lit: Set<String>?, named: [String]) {
        let found = matches(filterText).map(\.id)
        if !found.isEmpty {
            return (Set(found), Array(found.prefix(60)))
        }
        if let id = state.selectedNode?.id {
            let around = [id] + (state.graphIndex.neighbours[id] ?? [])
            return (Set(around), around)
        }
        if !state.answerNodeIDs.isEmpty { return (Set(state.answerNodeIDs), state.answerNodeIDs) }
        return (state.scopedNodeIDs, [])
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
        let isTyping = !matches(filterText).isEmpty
        let shown = shownNodes()
        let shownIDs = Set(shown.map(\.id))
        let focus = self.focus()
        let hovered = hoveredID.flatMap { focus.named.contains($0) ? nil : $0 }
        let path =
            selectedID == nil && !isTyping
            ? state.latestTrace.map { Set($0.matchedTriples.map { "\($0.source)\n\($0.target)" }) } : nil

        GeometryReader { geo in
            ZStack {
                GeometryReader { full in
                    // The uncovered area's corner, in the edge-to-edge canvas.
                    let origin = CGPoint(
                        x: geo.frame(in: .global).minX - full.frame(in: .global).minX,
                        y: geo.frame(in: .global).minY - full.frame(in: .global).minY)
                    GraphDrawing(
                        nodes: shown, edges: state.edges, positions: state.nodePositions, index: state.graphIndex,
                        scale: state.canvasScale, offset: state.canvasOffset, origin: origin, viewSize: geo.size,
                        selectedID: selectedID, hoveredID: hoveredID, lit: focus.lit,
                        named: focus.named + (hovered.map { [$0] } ?? []), path: path
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                let hitRadius = 20.0 / max(state.canvasScale, minCanvasScale)
                                if dragState.activeNodeID == nil,
                                    abs(val.translation.width) < 4, abs(val.translation.height) < 4,
                                    let hit = nearestNode(
                                        in: shown,
                                        to: toCanvas(
                                            CGPoint(x: val.startLocation.x - origin.x, y: val.startLocation.y - origin.y), in: geo.size),
                                        maxDist: hitRadius),
                                    let pos = state.nodePositions[hit.id]
                                {
                                    dragState.activeNodeID = hit.id
                                    dragState.startPos = pos
                                    state.isDraggingNode = true
                                }
                                if let id = dragState.activeNodeID {
                                    let scale = max(state.canvasScale, minCanvasScale)
                                    state.nodePositions[id] = CGPoint(
                                        x: dragState.startPos.x + val.translation.width / scale,
                                        y: dragState.startPos.y + val.translation.height / scale
                                    )
                                }
                            }
                            .onEnded { val in
                                let moved = hypot(val.translation.width, val.translation.height)
                                if moved < 5 {
                                    let hitRadius = 22.0 / max(state.canvasScale, minCanvasScale)
                                    if let hit = nearestNode(
                                        in: shown,
                                        to: toCanvas(CGPoint(x: val.location.x - origin.x, y: val.location.y - origin.y), in: geo.size),
                                        maxDist: hitRadius)
                                    {
                                        state.jump(to: hit)
                                    } else if selectedID != nil {
                                        state.deselectNode()
                                    }
                                } else if dragState.activeNodeID != nil {
                                    state.autoSave()
                                }
                                dragState.activeNodeID = nil
                                state.isDraggingNode = false
                            }
                    )
                    .onContinuousHover { phase in
                        var found: String?
                        if case .active(let at) = phase, !state.isDraggingNode {
                            let point = toCanvas(CGPoint(x: at.x - origin.x, y: at.y - origin.y), in: geo.size)
                            found = nearestNode(in: shown, to: point, maxDist: 14 / max(state.canvasScale, minCanvasScale))?.id
                        }
                        if hoveredID != found { hoveredID = found }
                    }
                    .pointerStyle(hoveredID == nil ? nil : .link)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Knowledge graph canvas")
                    .accessibilityValue("\(shown.count) nodes, \(state.edges.count) edges")
                    .accessibilityChildren {
                        let visibleNodes = shown.filter { node in
                            guard state.nodePositions[node.id] != nil else { return false }
                            return !isTyping || focus.lit?.contains(node.id) == true
                        }
                        // A button for every one of thousands of nodes would stall the window.
                        ForEach(visibleNodes.prefix(300), id: \.id) { node in
                            Button(node.label) { state.jump(to: node) }
                                .accessibilityLabel(node.label)
                                .accessibilityValue(nodeAccessibilityValue(for: node))
                                .accessibilityAddTraits(selectedID == node.id ? .isSelected : [])
                        }
                    }
                }
                .ignoresSafeArea()

                if state.nodes.isEmpty && state.isBuildingGraph {
                    ProgressView().controlSize(.large).accessibilityLabel("Building the graph")
                } else if state.nodes.isEmpty && state.loadedDocuments.isEmpty {
                    welcome
                } else if state.nodes.isEmpty {
                    ContentUnavailableView(
                        "Nothing to Show", systemImage: "circle.dotted",
                        description: Text("No names or connections were found. You can still ask about the text."))
                } else if shown.isEmpty {
                    ContentUnavailableView {
                        Label("No Connections Yet", systemImage: "circle.dotted")
                    } description: {
                        Text("\(state.nodes.count) items are hidden because nothing connects them.")
                    } actions: {
                        Button("Show Them") { state.hideUnconnectedNodes = false }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 10) {
                        StatusNotice(state: state)
                        if !state.loadedDocuments.isEmpty { SearchBar(state: state) }
                    }
                }
                .background(Probe(view: regions.searchBar))
                // Leaves the corner to the zoom buttons, where there is room for them.
                .padding(.horizontal, hasRoomForButtons(geo.size) ? 72 : 16)
                .padding(.bottom, 20)
            }
            .overlay(alignment: .bottomTrailing) {
                if !shown.isEmpty && hasRoomForButtons(geo.size) {
                    canvasButtons(geo.size)
                        .background(Probe(view: regions.buttons))
                        .padding(20)
                }
            }
            .background(Probe(view: regions.visible))
            .onDisappear {
                if let monitor = state.scrollMonitor {
                    NSEvent.removeMonitor(monitor)
                    state.scrollMonitor = nil
                }
                if let pan = state.panMonitor {
                    NSEvent.removeMonitor(pan)
                    state.panMonitor = nil
                }
            }
            .onAppear {
                if state.scrollMonitor == nil {
                    state.scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                        guard regions.isOnCanvas(event) else { return event }
                        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
                            pan(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
                        } else if event.scrollingDeltaY != 0 {
                            let factor = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
                            let at = regions.visible.convert(event.locationInWindow, from: nil)
                            let bounds = regions.visible.bounds
                            // AppKit counts up from the bottom.
                            zoom(
                                to: state.canvasScale * (1 + event.scrollingDeltaY * factor),
                                about: CGSize(width: at.x - bounds.midX, height: bounds.midY - at.y))
                            state.lastScale = state.canvasScale
                        }
                        return nil
                    }
                }
                if state.panMonitor == nil {
                    state.panMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                        event in
                        switch event.type {
                        case .leftMouseDown:
                            if regions.isOnCanvas(event) {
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
                                    state.framing = .free
                                    state.canvasOffset = CGSize(
                                        width: state.lastPanOffset.width + dx, height: state.lastPanOffset.height - dy)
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
            }
            // Reported by layout itself. `onChange(of: geo.size)` can miss the size the window
            // settles at, which left the graph unplaced and blank.
            .onGeometryChange(for: CGSize.self) {
                $0.size
            } action: { size in
                state.canvasSize = size
                arrangeNodes(in: size)
                state.reframe()
            }
            .onChange(of: state.nodes.count) { arrangeNodes(in: state.canvasSize) }
            // Hidden nodes are never placed, so place any that come into view.
            .onChange(of: shownIDs) { arrangeNodes(in: state.canvasSize) }
            .onReceive(state.canvasCommands) { command in
                switch command {
                case .zoomToFit: state.frame(.everything)
                case .tidyUp: tidyUp(geo.size)
                }
            }
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        zoom(
                            to: state.lastScale * value.magnification,
                            about: CGSize(
                                width: value.startLocation.x - geo.size.width / 2, height: value.startLocation.y - geo.size.height / 2))
                    }
                    .onEnded { _ in state.lastScale = state.canvasScale }
            )
        }
    }

    private var welcome: some View {
        ContentUnavailableView {
            Label("Drop In a Document", systemImage: "doc.text")
        } description: {
            Text("See how everything in it connects, then ask about it.")
        } actions: {
            Button("Choose Files…") { state.isChoosingFiles = true }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            Button("Add Text…") { state.isAddingText = true }
                .buttonStyle(.link)
        }
    }

    /// In a narrow window the search bar needs the width; both buttons are in the View menu too.
    private func hasRoomForButtons(_ size: CGSize) -> Bool { size.width > 520 }

    private func canvasButtons(_ size: CGSize) -> some View {
        VStack(spacing: 0) {
            canvasButton("Tidy Up", icon: "wand.and.rays") { tidyUp(size) }
            canvasButton("Zoom to Fit", icon: "arrow.up.left.and.arrow.down.right") { state.canvasCommands.send(.zoomToFit) }
        }
        .padding(.vertical, 4)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private func canvasButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func pan(by delta: CGSize) {
        state.framing = .free
        state.canvasOffset.width += delta.width
        state.canvasOffset.height += delta.height
        state.lastPanOffset = state.canvasOffset
    }

    /// Zooms so that the point under the pointer stays where it is. `point` is measured from the middle.
    private func zoom(to scale: CGFloat, about point: CGSize) {
        state.framing = .free
        let next = max(minCanvasScale, min(maxCanvasScale, scale))
        let change = next / max(state.canvasScale, minCanvasScale)
        state.canvasOffset = CGSize(
            width: point.width - (point.width - state.canvasOffset.width) * change,
            height: point.height - (point.height - state.canvasOffset.height) * change)
        state.canvasScale = next
        state.lastPanOffset = state.canvasOffset
    }

    /// Lays everything out afresh and shows all of it.
    private func tidyUp(_ size: CGSize) {
        state.canvasSize = size
        arrangeNodes(in: size, keepPlaced: false)
        state.frame(.everything)
        state.autoSave()
    }

    private func arrangeNodes(in size: CGSize, keepPlaced: Bool = true) {
        let nodes = shownNodes()
        let count = nodes.count
        guard count > 0, size.width > 200, size.height > 200 else { return }
        if keepPlaced && nodes.allSatisfy({ state.nodePositions[$0.id] != nil }) { return }
        // Best-connected first, so they start in the middle and get first pick of room.
        let graph = state.graphIndex
        let ordered = nodes.sorted { graph.rank[$0.id, default: .max] < graph.rank[$1.id, default: .max] }
        let seeds = spreadSeeds(count: count, around: CGPoint(x: size.width / 2, y: size.height / 2))
        var pos = Dictionary(zip(ordered.map(\.id), seeds), uniquingKeysWith: { first, _ in first })
        // A node that has just come into view starts beside a placed neighbour.
        if keepPlaced {
            for node in ordered where state.nodePositions[node.id] == nil {
                if let near = graph.neighbours[node.id]?.lazy.compactMap({ state.nodePositions[$0] }).first {
                    pos[node.id] = near
                }
            }
            for node in ordered { if let placed = state.nodePositions[node.id] { pos[node.id] = placed } }
        }
        let place = Dictionary(ordered.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let links = ordered.flatMap { node in
            (graph.neighbours[node.id] ?? []).compactMap { other -> (Int, Int)? in
                guard let a = place[node.id], let b = place[other], a < b else { return nil }
                return (a, b)
            }
        }
        let pinned = keepPlaced ? Set(ordered.indices.filter { state.nodePositions[ordered[$0].id] != nil }) : []
        let settled = clustered(
            ordered.map { pos[$0.id] ?? .zero }, links: links, pinned: pinned,
            around: CGPoint(x: size.width / 2, y: size.height / 2))
        for (node, point) in zip(ordered, settled) { pos[node.id] = point }
        // Give every dot and its label room of their own.
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        // A box is centred a little below its dot, where the label is drawn.
        let drop: CGFloat = 8
        let boxes = ordered.compactMap { node -> LabelBox? in
            guard let p = pos[node.id] else { return nil }
            let width = (shortName(node.label) as NSString).size(withAttributes: [.font: font]).width
            return LabelBox(id: node.id, wanted: CGPoint(x: p.x, y: p.y + drop), size: CGSize(width: max(width, 14) + 12, height: 30))
        }
        let ids = Set(nodes.map(\.id))
        let fixed = keepPlaced ? state.nodePositions.filter { ids.contains($0.key) }.mapValues { CGPoint(x: $0.x, y: $0.y + drop) } : [:]
        let spaced = spacedOut(boxes, fixed: fixed).mapValues { CGPoint(x: $0.x, y: $0.y - drop) }
        state.nodePositions = spaced
        state.reframe()
    }
}
