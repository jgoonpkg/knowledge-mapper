import AppKit
import SwiftUI
import CognitiveMediatorCore

struct GraphCanvasView: View {
    @ObservedObject var state: AppState

    private var connectedNodeIDs: Set<String> {
        guard let selectedID = state.selectedNode?.id else { return [] }
        var ids: Set<String> = [selectedID]
        for edge in state.edges {
            if edge.from == selectedID {
                ids.insert(edge.to)
            } else if edge.to == selectedID {
                ids.insert(edge.from)
            }
        }
        return ids
    }

    var body: some View {
        let selectedID = state.selectedNode?.id
        let neighbors = connectedNodeIDs

        GeometryReader { geo in
            ZStack {
                // Background material (pinned)
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RadialGradient(
                            colors: [Color.blue.opacity(0.06), Color.clear],
                            center: .center,
                            startRadius: 50,
                            endRadius: 500
                        )
                    )
                    .onTapGesture {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            state.selectedNode = nil
                            state.selectedDocId = nil
                            state.showInspector = false
                        }
                    }

                // Zoomable & pannable graph layer
                ZStack {
                    // Subtle dot-grid background
                    Canvas { context, size in
                        let spacing: CGFloat = 28
                        let cols = Int(size.width / spacing) + 40
                        let rows = Int(size.height / spacing) + 40
                        let startX = -spacing * 20
                        let startY = -spacing * 20
                        for c in 0..<cols {
                            for r in 0..<rows {
                                let pt = CGPoint(x: startX + CGFloat(c) * spacing, y: startY + CGFloat(r) * spacing)
                                let rect = CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)
                                context.fill(Path(ellipseIn: rect), with: .color(Color.secondary.opacity(0.18)))
                            }
                        }
                    }
                    .allowsHitTesting(false)

                    Canvas { context, size in
                        for edge in state.edges {
                            guard let pFrom = state.nodePositions[edge.from], let pTo = state.nodePositions[edge.to] else { continue }

                            let path = Path { p in
                                p.move(to: pFrom)
                                let midX = (pFrom.x + pTo.x) / 2
                                let midY = (pFrom.y + pTo.y) / 2 - 20
                                p.addQuadCurve(to: pTo, control: CGPoint(x: midX, y: midY))
                            }

                            let isTraceHighlighted = state.latestTrace?.matchedTriples.contains(where: {
                                $0.source.lowercased() == edge.from.lowercased() || $0.target.lowercased() == edge.to.lowercased()
                            }) ?? false
                            let isSelectedEdge = selectedID != nil && (edge.from == selectedID || edge.to == selectedID)

                            let strokeColor: Color
                            let lineWidth: CGFloat
                            if selectedID != nil {
                                strokeColor = isSelectedEdge ? Color.blue.opacity(0.9) : Color.secondary.opacity(0.12)
                                lineWidth = isSelectedEdge ? 2.6 : 0.8
                            } else {
                                strokeColor = isTraceHighlighted ? Color.cyan : Color.secondary.opacity(0.35)
                                lineWidth = isTraceHighlighted ? 2.5 : 1.2
                            }

                            context.stroke(path, with: .color(strokeColor), lineWidth: lineWidth)

                        if (selectedID != nil && isSelectedEdge) || (selectedID == nil && isTraceHighlighted) {
                            let labelPos = CGPoint(x: (pFrom.x + pTo.x) / 2, y: (pFrom.y + pTo.y) / 2 - 12)
                            let text = Text(edge.relation)
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundColor(selectedID != nil ? .blue : .cyan)
                            context.draw(text, at: labelPos, anchor: .center)
                        }
                        }
                    }
                    .drawingGroup()
                    .allowsHitTesting(false)

                    ForEach(state.nodes, id: \.id) { node in
                        if let pos = state.nodePositions[node.id] {
                            let isSelected = selectedID == node.id
                            let isNeighbor = selectedID != nil && !isSelected && neighbors.contains(node.id)
                            let isDimmed = selectedID != nil && !neighbors.contains(node.id)

                            NodePillView(
                                node: node,
                                isSelected: isSelected,
                                isNeighbor: isNeighbor,
                                isDimmed: isDimmed,
                                isMatched: state.latestTrace?.matchedNodes.contains(node.id) ?? false
                            )
                            .position(pos)
                            .onTapGesture {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                                    state.selectedNode = node
                                    state.showInspector = true
                                }
                            }
                            .gesture(
                                DragGesture()
                                    .onChanged { val in
                                        state.isDraggingNode = true
                                        if state.dragStartPositions[node.id] == nil {
                                            state.dragStartPositions[node.id] = pos
                                        }
                                        if let start = state.dragStartPositions[node.id] {
                                            let scale = max(state.canvasScale, 0.1)
                                            state.nodePositions[node.id] = CGPoint(
                                                x: start.x + val.translation.width / scale,
                                                y: start.y + val.translation.height / scale
                                            )
                                        }
                                    }
                                    .onEnded { _ in
                                        state.isDraggingNode = false
                                        state.dragStartPositions.removeValue(forKey: node.id)
                                        state.autoSave()
                                    }
                            )
                        }
                    }
                }
                .scaleEffect(state.canvasScale)
                .offset(state.canvasOffset)

                if state.nodes.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("Knowledge Graph is Empty")
                            .font(.headline)
                        Text("Drop a .txt or .md file anywhere here, or switch to Document Studio to ingest text.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                // Floating HUD Controls (pinned at bottom)
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Button(action: { state.canvasSize = geo.size; arrangeNodes(in: geo.size) }) {
                            Label("Auto Layout", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue.opacity(0.8))

                        Button(action: {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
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

                        Text("\(state.nodes.count) nodes • \(state.edges.count) edges")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                    .padding(.bottom, 20)
                }
            }
            .clipped()
            .onHover { hovering in
                state.isHoveringCanvas = hovering
            }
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
                        guard state.isHoveringCanvas, state.selectedTab == .graph else { return event }
                        let dy = event.scrollingDeltaY
                        if dy != 0 {
                            let factor = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
                            let next = max(0.3, min(3.5, state.canvasScale * (1.0 + dy * factor)))
                            DispatchQueue.main.async {
                                state.canvasScale = next
                                state.lastScale = next
                            }
                        }
                        return nil
                    }
                }
                if state.panMonitor == nil {
                    state.panMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
                        switch event.type {
                        case .leftMouseDown:
                            if state.isHoveringCanvas && state.selectedTab == .graph && event.locationInWindow.y > 80 {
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
                                    state.canvasOffset = CGSize(
                                        width: state.lastPanOffset.width + dx,
                                        height: state.lastPanOffset.height - dy
                                    )
                                }
                            }
                        case .leftMouseUp:
                            if state.panDragOrigin != nil && !state.isDraggingNode {
                                state.lastPanOffset = state.canvasOffset
                            }
                            state.panDragOrigin = nil
                        default:
                            break
                        }
                        return event
                    }
                }
                arrangeNodes(in: geo.size)
            }
            .onChange(of: state.nodes.count) { _ in
                arrangeNodes(in: geo.size)
            }
            .gesture(
                MagnificationGesture()
                    .onChanged { val in
                        state.canvasScale = max(0.3, min(3.5, state.lastScale * val))
                    }
                    .onEnded { _ in
                        state.lastScale = state.canvasScale
                    }
            )

        }
    }

    private func arrangeNodes(in size: CGSize) {
        let count = state.nodes.count
        guard count > 0, size.width > 40, size.height > 40 else { return }

        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let padX: CGFloat = 90
        let padY: CGFloat = 70
        let usableW = max(size.width - padX * 2, 120)
        let usableH = max(size.height - padY * 2, 120)

        // Seed initial positions in a small spiral so layout is deterministic
        var pos: [String: CGPoint] = [:]
        let initRadius = min(usableW, usableH) * 0.32
        for (idx, node) in state.nodes.enumerated() {
            let angle = (Double(idx) / Double(count)) * 2 * .pi
            let r = initRadius * (0.55 + 0.45 * Double((idx % 3) + 1) / 3.0)
            pos[node.id] = CGPoint(
                x: center.x + CGFloat(cos(angle) * r),
                y: center.y + CGFloat(sin(angle) * r)
            )
        }

        // Force-directed spring simulation (repulsion + edge attraction + gentle centering)
        let area = usableW * usableH
        let k = max(85.0, sqrt(area / CGFloat(count)) * 0.85)
        let iterations = count > 200 ? 15 : (count > 80 ? 35 : 70)
        let ids = state.nodes.map(\.id)

        for iter in 0..<iterations {
            var disp: [String: CGPoint] = Dictionary(uniqueKeysWithValues: ids.map { ($0, .zero) })
            let stepLimit = max(4.0, (min(usableW, usableH) * 0.14) * (1.0 - CGFloat(iter) / CGFloat(iterations)))

            // Pairwise repulsion
            for i in 0..<ids.count {
                let idA = ids[i]
                guard let pA = pos[idA] else { continue }
                for j in (i + 1)..<ids.count {
                    let idB = ids[j]
                    guard let pB = pos[idB] else { continue }
                    let dx = pA.x - pB.x
                    let dy = pA.y - pB.y
                    let dist = max(sqrt(dx * dx + dy * dy), 1.0)
                    let force = (k * k) / dist
                    let fx = (dx / dist) * force
                    let fy = (dy / dist) * force
                    disp[idA]!.x += fx
                    disp[idA]!.y += fy
                    disp[idB]!.x -= fx
                    disp[idB]!.y -= fy
                }
            }

            // Edge spring attraction
            for edge in state.edges {
                guard let pA = pos[edge.from], let pB = pos[edge.to], edge.from != edge.to else { continue }
                let dx = pA.x - pB.x
                let dy = pA.y - pB.y
                let dist = max(sqrt(dx * dx + dy * dy), 1.0)
                let force = (dist * dist) / (k * 1.15)
                let fx = (dx / dist) * force
                let fy = (dy / dist) * force
                disp[edge.from]!.x -= fx
                disp[edge.from]!.y -= fy
                disp[edge.to]!.x += fx
                disp[edge.to]!.y += fy
            }

            // Gentle gravity toward center + clamp within viewport
            for id in ids {
                guard var p = pos[id], var d = disp[id] else { continue }
                d.x += (center.x - p.x) * 0.06
                d.y += (center.y - p.y) * 0.06
                let mag = max(sqrt(d.x * d.x + d.y * d.y), 1.0)
                let clamped = min(mag, stepLimit)
                p.x = min(max(p.x + (d.x / mag) * clamped, padX), size.width - padX)
                p.y = min(max(p.y + (d.y / mag) * clamped, padY), size.height - padY)
                pos[id] = p
            }
        }

        withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) {
            state.nodePositions = pos
        }
    }
}

struct NodePillView: View {
    let node: NodeBridge
    let isSelected: Bool
    let isNeighbor: Bool
    let isDimmed: Bool
    let isMatched: Bool

    var kindColor: Color {
        switch node.kind {
        case "Person": return Color.blue
        case "Organization": return Color.purple
        case "Technology": return Color.teal
        case "Date": return Color.orange
        case "Location": return Color.green
        case "Artifact": return Color.indigo
        default: return Color.gray
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(kindColor)
                .frame(width: 8, height: 8)

            Text(node.label)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let kind = node.kind {
                Text(kind.uppercased())
                    .font(.system(size: 8, weight: .bold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(kindColor.opacity(0.18))
                    .foregroundStyle(kindColor)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.ultraThickMaterial))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isSelected ? Color.blue : (isNeighbor ? Color.blue.opacity(0.55) : (isMatched ? Color.cyan : Color.white.opacity(0.15))),
                    lineWidth: (isSelected || isNeighbor || isMatched) ? 2 : 0.8
                )
        )
        .shadow(color: (isSelected || isMatched) ? Color.cyan.opacity(0.35) : Color.black.opacity(0.12), radius: (isSelected || isMatched) ? 12 : 6, y: 3)
        .opacity(isDimmed ? 0.28 : 1.0)
    }
}
