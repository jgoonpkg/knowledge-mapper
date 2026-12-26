import SwiftUI
import CognitiveMediatorLogic

/// The one control always on screen: ask, choose what to ask, and whether local AI helps.
struct AskBar: View {
    @ObservedObject var state: AppState
    @FocusState private var isFocused: Bool

    private var scopeTitle: String? {
        state.loadedDocuments.first { $0.id == state.selectedDocId }?.title
    }

    private var canAsk: Bool {
        !state.currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 12) {
            scopeMenu
            TextField(state.chatMessages.isEmpty ? "Ask your documents" : "Ask a follow-up", text: $state.currentQuery)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isFocused)
                .onSubmit { state.executeQuery() }
            aiButton
            askButton
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: Capsule())
        .frame(maxWidth: 620)
        .onChange(of: state.askFocusRequests) { isFocused = true }
    }

    private var scopeMenu: some View {
        Menu {
            Picker("Ask About", selection: $state.selectedDocId) {
                Text("All Documents").tag(String?.none)
                ForEach(state.loadedDocuments) { Text($0.title).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: scopeTitle == nil ? "square.stack" : "doc.text.fill")
                if let scopeTitle {
                    Text(scopeTitle).font(.callout).lineLimit(1).truncationMode(.middle).frame(maxWidth: 130)
                }
            }
            .foregroundStyle(scopeTitle == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose which documents to ask")
        .accessibilityLabel("Asking \(scopeTitle ?? "all documents")")
    }

    private var aiButton: some View {
        Button(action: { state.useAIExtract.toggle() }) {
            Image(systemName: "sparkles")
                .foregroundStyle(state.useAIExtract ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(state.useAIExtract ? "Local AI is on. Click to answer from the graph only." : "Local AI is off. Click to let it write answers.")
        .accessibilityLabel("Local AI")
        .accessibilityValue(state.useAIExtract ? "On" : "Off")
    }

    private var askButton: some View {
        Button(action: { state.executeQuery() }) {
            Group {
                if state.isQuerying {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(canAsk ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary))
                }
            }
            .frame(width: 32, height: 32)
            .background(canAsk && !state.isQuerying ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canAsk || state.isQuerying)
        .help("Ask")
        .accessibilityLabel(state.isQuerying ? "Answering" : "Ask")
    }
}

/// Import progress, errors and warnings, floating above the ask bar while there is something to say.
struct StatusNotice: View {
    @ObservedObject var state: AppState

    private var message: String? {
        guard let message = state.ingestionMessage, state.isIngesting || statusLifetime(message) != 0 else { return nil }
        return message
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.isIngesting || message != nil || state.importWarning != nil { notice }
        }
        // Routine notices clear themselves; warnings and errors wait to be dismissed.
        .task(id: "\(state.isIngesting) \(state.ingestionMessage ?? "")") {
            guard !state.isIngesting, let current = state.ingestionMessage,
                  let lifetime = statusLifetime(current), lifetime > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000))
            if !Task.isCancelled && state.ingestionMessage == current {
                withMotion { state.ingestionMessage = nil }
            }
        }
    }

    private var notice: some View {
        HStack(spacing: 10) {
            if state.isIngesting { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                if let message { Text(message) }
                if let warning = state.importWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .textSelection(.enabled)
            Button(action: {
                if state.isIngesting {
                    state.cancelIngestion()
                } else {
                    withMotion {
                        state.ingestionMessage = nil
                        state.importWarning = nil
                    }
                }
            }) {
                Image(systemName: state.isIngesting ? "stop.fill" : "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(state.isIngesting ? "Stop" : "Dismiss")
            .accessibilityLabel(state.isIngesting ? "Stop importing" : "Dismiss status")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 19))
        .frame(maxWidth: 620)
    }
}
