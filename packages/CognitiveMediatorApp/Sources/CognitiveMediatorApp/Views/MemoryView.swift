import CognitiveMediatorLogic
import SwiftUI

/// Everything saved through MCP, word for word. Only for reading: Claude keeps it up to date.
struct MemoryView: View {
    @ObservedObject var state: AppState
    @State private var notes: [MemoryNote]?
    @State private var failure: String?

    var body: some View {
        // Not a Group: while that is empty, its task never starts.
        ZStack {
            if let failure {
                ContentUnavailableView(
                    "Memory Can't Be Read", systemImage: "exclamationmark.triangle",
                    description: Text("~/.knowledge_mapper/graph.json: \(failure)"))
            } else if let notes, notes.isEmpty {
                ContentUnavailableView(
                    "Nothing Saved Yet", systemImage: "brain",
                    description: Text("What Claude saves through MCP shows up here. Connect it in Settings → Connections."))
            } else if let notes {
                page(notes)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await follow() }
    }

    private func page(_ notes: [MemoryNote]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 36) {
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(note.title)
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(note.lines.enumerated()), id: \.offset) { _, line in
                            Text(styled(line)).lineSpacing(3)
                        }
                    }
                    .textSelection(.enabled)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private func styled(_ line: String) -> AttributedString {
        var text = AttributedString(line)
        if let subject = memorySubject(of: line), let range = text.range(of: subject) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return text
    }

    /// Reads the file again only when it has changed, for as long as the page is open.
    private func follow() async {
        var seen: Date?
        while !Task.isCancelled {
            let changed = state.memoryChanged
            if notes == nil || changed != seen {
                seen = changed
                do {
                    notes = try state.readMemory()
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
