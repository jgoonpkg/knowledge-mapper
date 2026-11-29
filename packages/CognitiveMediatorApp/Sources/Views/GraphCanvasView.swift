import SwiftUI
import CognitiveMediatorCore

struct GraphCanvasView: View {
    @ObservedObject var state: AppState
    
    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Background material with subtle gradient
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
                
                // 120Hz Interactive Canvas
                Canvas { context, size in
                    // Draw edges
                    for edge in state.edges {
                        guard let pFrom = state.nodePositions[edge.from], let pTo = state.nodePositions[edge.to] else { continue }
                        
                        let path = Path { p in
                            p.move(to: pFrom)
                            // Bezier curve
                            let midX = (pFrom.x + pTo.x) / 2
                            let midY = (pFrom.y + pTo.y) / 2 - 20
                            p.addQuadCurve(to: pTo, control: CGPoint(x: midX, y: midY))
                        }
                        
                        let isHighlighted = state.latestTrace?.matchedTriples.contains(where: {
                            $0.source.lowercased() == edge.from.lowercased() || $0.target.lowercased() == edge.to.lowercased()
                        }) ?? false
                        
                        let strokeColor = isHighlighted ? Color.cyan : Color.secondary.opacity(0.35)
                        let lineWidth: CGFloat = isHighlighted ? 2.5 : 1.2
                        
                        context.stroke(path, with: .color(strokeColor), lineWidth: lineWidth)
                    }
                }
                .drawingGroup()
                
                // Draw Interactive Node Pills
                ForEach(state.nodes, id: \.id) { node in
                    if let pos = state.nodePositions[node.id] {
                        NodePillView(
                            node: node,
                            isSelected: state.selectedNode?.id == node.id,
                            isMatched: state.latestTrace?.matchedNodes.contains(node.id) ?? false
                        )
                        .position(pos)
                        .onTapGesture {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                                state.selectedNode = node
                                state.showInspector = true
                            }
                        }
                    }
                }
                
                // Floating HUD Controls
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Button(action: { arrangeNodes(in: geo.size) }) {
                            Label("Auto Layout", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue.opacity(0.8))
                        
                        Button(action: { state.canvasScale = 1.0; state.canvasOffset = .zero }) {
                            Label("Reset View", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        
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
            .onAppear {
                arrangeNodes(in: geo.size)
            }
            .onChange(of: state.nodes.count) { _ in
                arrangeNodes(in: geo.size)
            }
            .scaleEffect(state.canvasScale)
            .offset(state.canvasOffset)
            .gesture(
                MagnificationGesture()
                    .onChanged { val in state.canvasScale = val }
            )
            .gesture(
                DragGesture()
                    .onChanged { val in state.canvasOffset = val.translation }
            )
        }
    }
    
    private func arrangeNodes(in size: CGSize) {
        let count = state.nodes.count
        guard count > 0 else { return }
        
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) * 0.38
        
        var newPositions: [String: CGPoint] = [:]
        for (idx, node) in state.nodes.enumerated() {
            let angle = (Double(idx) / Double(count)) * 2 * .pi
            let x = center.x + CGFloat(cos(angle)) * radius
            let y = center.y + CGFloat(sin(angle)) * radius
            newPositions[node.id] = CGPoint(x: x, y: y)
        }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.75)) {
            state.nodePositions = newPositions
        }
    }
}

struct NodePillView: View {
    let node: NodeBridge
    let isSelected: Bool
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
                .stroke(isSelected ? Color.blue : (isMatched ? Color.cyan : Color.white.opacity(0.15)), lineWidth: isSelected || isMatched ? 2 : 0.8)
        )
        .shadow(color: isMatched ? Color.cyan.opacity(0.35) : Color.black.opacity(0.12), radius: isMatched ? 12 : 6, y: 3)
    }
}
