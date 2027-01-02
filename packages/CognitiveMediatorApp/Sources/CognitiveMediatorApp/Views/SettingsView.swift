import SwiftUI

struct SettingsView: View {
    @ObservedObject var state: AppState

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { page(general) }
            Tab("Local AI", systemImage: "sparkles") { page(localAI) }
            Tab("Connections", systemImage: "point.3.connected.trianglepath.dotted") { page(connections) }
        }
        .preferredColorScheme(preferredScheme(for: state.appearanceMode))
    }

    /// As tall as what it holds, so nothing scrolls.
    private func page(_ content: some View) -> some View {
        content
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 520)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var general: some View {
        Form {
            Picker("Appearance", selection: $state.appearanceMode) {
                Text("Auto").tag("auto")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            Toggle(isOn: $state.hideUnconnectedNodes) {
                Text("Hide unconnected items")
                Text("Searching still finds them.")
            }
        }
    }

    private var localAI: some View {
        Form {
            Section {
                Toggle(isOn: $state.useAIExtract) {
                    Text("Answer with local AI")
                    Text("When off, you only see the facts and passages that match.")
                }
            }
            Section {
                TextField("Chat", text: $state.aiEndpointURL, prompt: Text("http://127.0.0.1:8080/v1/chat/completions"))
                TextField("Embedding", text: $state.embedEndpointURL, prompt: Text("http://127.0.0.1:8080/v1/embeddings"))
                LabeledContent {
                    Button("Test") { state.testAIConnection() }
                } label: {
                    status
                }
            } header: {
                Text("Servers")
            } footer: {
                if state.hasRemoteEndpoint {
                    Label("A server is not on this Mac, so document excerpts will leave it.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            Section("Advanced") {
                TextField("Chat model", text: $state.aiModelID, prompt: Text("Automatic"))
                TextField("Embedding model", text: $state.embedModelID, prompt: Text("Automatic"))
                TextField("Router", text: $state.routerEndpointURL, prompt: Text("Optional"))
                if !state.routerEndpointURL.isEmpty {
                    LabeledContent("Router server") { Button("Test") { state.testRouterConnection() } }
                }
                Toggle("Save a log of each search", isOn: $state.saveRetrievalTraceLog)
                LabeledContent("Logs") { Button("Show in Finder") { state.openLogsFolder() } }
            }
        }
    }

    private var connections: some View {
        Form {
            Section {
                LabeledContent {
                    Button("Copy") { state.copyMCPConfig() }
                } label: {
                    Text("MCP configuration")
                    Text("Paste it into another AI app to let it use your library.")
                }
                LabeledContent {
                    Button("Sync Now") {
                        state.aiConnectionStatus = "Syncing..."
                        state.exportGraphForMCP { ok in
                            if ok { state.aiConnectionStatus = "Synced ~/.knowledge_mapper/graph.json" }
                        }
                    }
                } label: {
                    Text("Shared graph")
                    Text("Kept up to date on its own.")
                }
            } footer: {
                if !state.aiConnectionStatus.isEmpty { status }
            }
        }
    }

    private var status: some View {
        Text(state.aiConnectionStatus.isEmpty ? "Not tested" : state.aiConnectionStatus)
            .foregroundStyle(state.aiConnectionStatus.hasPrefix("Connected") ? .green : .secondary)
            .lineLimit(2)
            .opacity(state.aiConnectionStatus.isEmpty ? 0 : 1)
    }
}
