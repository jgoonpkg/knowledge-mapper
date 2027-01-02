import CognitiveMediatorCore
import SwiftUI

/// Beside the graph: the selected node, or else the open answer.
struct DetailsPane: View {
    @ObservedObject var state: AppState

    var body: some View {
        if let node = state.selectedNode {
            ScrollView {
                NodeDetails(state: state, node: node)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(node.id)
            .safeAreaBar(edge: .top) {
                if !state.chatMessages.isEmpty {
                    Button(action: { state.deselectNode() }) { Label("Answer", systemImage: "chevron.backward") }
                        .buttonStyle(.glass)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
            }
        } else if !state.chatMessages.isEmpty || state.queryError != nil {
            AnswerView(state: state)
        } else {
            ContentUnavailableView(
                "Nothing Selected", systemImage: "circle.dotted",
                description: Text("Click a dot, or search."))
        }
    }
}

struct NodeDetails: View {
    @ObservedObject var state: AppState
    let node: NodeBridge

    var body: some View {
        let connections = state.connections(of: node.id)
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(node.label)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                if let kind = node.kind, !kind.isEmpty {
                    Text(kind).foregroundStyle(.secondary)
                }
            }

            if !connections.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Connections")
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(connections) { connection in
                            NodeRow(title: connection.node.label, detail: connection.relations) { state.jump(to: connection.node) }
                        }
                    }
                }
            }

            PassageList(title: "Mentioned In", passages: state.mentions(of: node))
        }
    }
}

/// A node and how it is connected, lit under the pointer.
struct NodeRow: View {
    let title: String
    let detail: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        // Keeps the text in line with the rest of the pane.
        .padding(.horizontal, -8)
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.headline).accessibilityAddTraits(.isHeader)
    }
}

/// Quoted passages, the first few until more are asked for.
struct PassageList: View {
    let title: String
    let passages: [Passage]
    @State private var showsAll = false
    @State private var opened: Set<Passage> = []
    private let few = 4

    var body: some View {
        if !passages.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title)
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(showsAll ? passages : Array(passages.prefix(few))) { passage in
                        VStack(alignment: .leading, spacing: 3) {
                            let isOpen = opened.contains(passage)
                            Text(isOpen ? passage.text : passage.short ?? passage.text).font(.callout).lineSpacing(2)
                            HStack(alignment: .firstTextBaseline) {
                                Text(passage.source).font(.caption).foregroundStyle(.secondary)
                                if passage.short != nil {
                                    Spacer()
                                    Button(isOpen ? "Show Less" : "Show More") {
                                        withMotion { opened.formSymmetricDifference([passage]) }
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
                if passages.count > few && !showsAll {
                    Button("Show All \(passages.count)") { withMotion { showsAll = true } }
                        .buttonStyle(.link)
                }
            }
        }
    }
}
