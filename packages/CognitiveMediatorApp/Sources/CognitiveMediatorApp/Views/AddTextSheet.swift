import SwiftUI

struct AddTextSheet: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isWriting: Bool

    private var isEmpty: Bool {
        state.ingestedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Title", text: $state.ingestedTitle)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
            TextEditor(text: $state.ingestedContent)
                .font(.body)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.hidden)
                .focused($isWriting)
                // The editor insets its text; line it up with the title.
                .padding(.leading, -5)
                .overlay(alignment: .topLeading) {
                    if state.ingestedContent.isEmpty {
                        Text("Paste or write something").foregroundStyle(.tertiary).allowsHitTesting(false)
                    }
                }
        }
        .padding(24)
        .frame(width: 560, height: 420)
        .onAppear { isWriting = true }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    state.ingestDefaultDocument()
                    dismiss()
                }
                .disabled(isEmpty)
            }
        }
    }
}
