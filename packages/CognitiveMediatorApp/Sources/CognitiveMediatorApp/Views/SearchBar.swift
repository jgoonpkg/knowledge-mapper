import CognitiveMediatorLogic
import SwiftUI

extension Glass {
    /// Frosted enough that names in the graph do not show through the text on it.
    static var readable: Glass { .regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.35)) }
}

extension View {
    /// Keeps the edge visible where frosted glass sits on a plain background.
    fileprivate func glassEdge(_ shape: some InsettableShape) -> some View {
        overlay { shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5).allowsHitTesting(false) }
    }
}

/// The one control always on screen. Typing lights up what matches; Return answers beside the graph.
struct SearchBar: View {
    @ObservedObject var state: AppState
    @FocusState private var isFocused: Bool

    private var scopeTitle: String? {
        state.loadedDocuments.first { $0.id == state.selectedDocId }?.title
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if state.isQuerying {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching")
                } else {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .frame(width: 20)
            TextField("Search or ask anything", text: $state.currentQuery)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onSubmit { state.executeQuery() }
                .onExitCommand {
                    if state.currentQuery.isEmpty { isFocused = false } else { state.currentQuery = "" }
                }
            if !state.currentQuery.isEmpty {
                Button(action: { state.currentQuery = "" }) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Clear search")
            }
            scopeMenu
            aiButton
        }
        .font(.title3)
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .frame(height: 48)
        .glassEffect(.readable.interactive(), in: Capsule())
        .glassEdge(Capsule())
        .frame(maxWidth: 620)
        .onChange(of: state.searchFocusRequests) { isFocused = true }
    }

    private var scopeMenu: some View {
        Menu {
            Picker("Search In", selection: $state.selectedDocId) {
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
        .help("Choose which documents to search")
        .accessibilityLabel("Searching \(scopeTitle ?? "all documents")")
    }

    private var aiButton: some View {
        Button(action: { state.useAIExtract.toggle() }) {
            Image(systemName: "sparkles")
                .foregroundStyle(state.useAIExtract ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
            state.useAIExtract
                ? "Local AI is on. Click to only show facts and passages that match." : "Local AI is off. Click to let it write answers."
        )
        .accessibilityLabel("Local AI")
        .accessibilityValue(state.useAIExtract ? "On" : "Off")
    }
}

/// Import progress, errors and warnings, floating above the search bar while there is something to say.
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
                let lifetime = statusLifetime(current), lifetime > 0
            else { return }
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
        .glassEffect(.readable, in: RoundedRectangle(cornerRadius: 19))
        .glassEdge(RoundedRectangle(cornerRadius: 19))
        .frame(maxWidth: 620)
    }
}
