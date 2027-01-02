import CognitiveMediatorLogic
import SwiftUI

/// Documents choose what the graph shows; recent searches bring back their answers.
struct LibrarySidebar: View {
    @ObservedObject var state: AppState

    private enum Item: Hashable {
        case everything
        case memory
        case document(String)
        case search(UUID)
    }

    private var selection: Binding<Item?> {
        Binding(
            get: {
                if state.showsMemory { return .memory }
                if let id = state.activeChatId { return .search(id) }
                return state.selectedDocId.map(Item.document) ?? .everything
            },
            set: { item in
                switch item {
                case .everything: state.showDocument(nil)
                case .memory: state.showMemory()
                case .document(let id): state.showDocument(id)
                case .search(let id): state.selectChat(id: id)
                case nil: break
                }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            Label("All Documents", systemImage: "square.stack")
                .tag(Item.everything)
            Label("Claude's Memory", systemImage: "brain")
                .tag(Item.memory)

            if !state.loadedDocuments.isEmpty {
                Section("Documents") {
                    ForEach(state.loadedDocuments) { doc in
                        row(doc.title, icon: "doc.text", delete: "Remove") { state.removeDocument(docId: doc.id) }
                            .tag(Item.document(doc.id))
                    }
                }
            }

            if !state.chatSessions.isEmpty {
                Section("Recent Searches") {
                    ForEach(state.chatSessions) { session in
                        // The pane shows a thread's latest search, so name it by that.
                        row(session.messages.last(where: \.isUser)?.text ?? session.title, icon: "clock", delete: "Delete") {
                            state.deleteChat(id: session.id)
                        }
                        .tag(Item.search(session.id))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaBar(edge: .bottom) {
            if state.useAIExtract { AIStatusRow(chat: state.chatHealth, embedding: state.embedHealth) }
        }
    }

    private func row(_ title: String, icon: String, delete: String, action: @escaping () -> Void) -> some View {
        Label(title, systemImage: icon)
            .lineLimit(1)
            .help(title)
            .contextMenu { Button(delete, role: .destructive, action: action) }
            .swipeActions { Button(delete, role: .destructive, action: action) }
    }
}

/// Whether local AI can answer. Opens Settings, where the servers are set up.
private struct AIStatusRow: View {
    let chat: ServerHealth
    let embedding: ServerHealth
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let summary = serverSummary(chat: chat, embedding: embedding)
        SettingsLink {
            HStack(spacing: 8) {
                Circle().fill(summary.level.color).frame(width: 7, height: 7)
                Text(summary.text).foregroundStyle(.secondary)
                Spacer()
            }
            .font(.callout)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(appearsActive ? 1 : 0.5)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .help("Local AI settings")
    }
}

extension ServerSummary.Level {
    var color: Color {
        switch self {
        case .ready: return .green
        case .checking: return .gray
        case .warning: return .orange
        case .error: return .red
        }
    }
}
