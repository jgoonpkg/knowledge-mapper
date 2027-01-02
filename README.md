# Cognitive Mediator (Knowledge Mapper)

**Offline-first knowledge graph builder with deterministic evidence trails—and optional local AI as an instrument, not a chatbot.**

Cognitive Mediator is a macOS-native application for ingesting documents, constructing an interactive knowledge graph, and answering queries with verifiable source attributions. Every claim traces directly back to exact lines and pages in your loaded files. Built with Rust, UniFFI, and SwiftUI.

## Modes

| Feature | Deterministic Only | Deterministic + Optional Local AI |
| :--- | :--- | :--- |
| **Setup** | Zero setup, works completely offline | Any OpenAI-compatible local server |
| **Entity & Relation Extraction** | Rule-based Rust parser | Parser + optional LLM triple extraction |
| **Query Output** | Matched graph triples & exact line spans | Grounded synthesis with page citations + graph trace |
| **Hallucination Surface** | None — exact source matches only | Relevance gate blocks off-topic LLM calls |
| **External Data** | Never leaves your Mac | Localhost by default (warns on remote URLs) |

## Download

Get the `.dmg` from the [latest release](https://github.com/jgoonpkg/knowledge-mapper/releases/latest) and drag **CognitiveMediator** into Applications (Apple Silicon, macOS 26+).

The app is not notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

## Quick Start

### Prerequisites

- macOS with Xcode Command Line Tools (`xcode-select --install`)
- Rust toolchain (`cargo` / `rustup`)
- *Optional:* any OpenAI-compatible local AI server (MLX, Ollama, LM Studio, or `llama.cpp`)

### Build & Run

```bash
git clone https://github.com/jgoonpkg/knowledge-mapper.git
cd knowledge-mapper
bash scripts/package_swiftui_app.sh
open target/release/CognitiveMediator.app
```

### Using the App

- **Add documents:** Drop PDFs or text files anywhere on the window, or use **+** to choose files or paste text.
- **Explore the graph:** Scroll to pan, pinch (or turn a mouse wheel) to zoom, and drag dots to move them. Click a dot to see its connections and the passages that mention it. Pick a document in the sidebar to light up its part of the graph. Unconnected items are hidden by default (searching still finds them).
- **Search or ask:** Type in the bar at the bottom and matching dots light up. Press Return for an answer beside the graph with the passages that match best, and the connections it rests on light up. This works without any AI. Each search stands on its own. The menu in the bar limits it to one document; **sparkles** turns local AI on or off.
- **Clear:** **File → Clear Library…** clears only the app's documents, or everything including documents added through MCP.
- **Save & Open:** Libraries autosave locally to `~/Library/Application Support/CognitiveMediator/autosave.json`, and can be exported or reopened with `Cmd+S` / `Cmd+O`.

## Optional Local AI Setup

1. Start any OpenAI-compatible server (for example, MLX, Ollama, LM Studio, or `llama.cpp`).
2. Open **Settings → Local AI** (`Cmd+,`) and set the OpenAI-compatible endpoints (common local servers are detected on first run):
   - **Chat Endpoint:** Main LLM for grounded synthesis (`POST /v1/chat/completions`).
   - **Embedding Endpoint:** Finds passages by meaning as well as by words, with or without **Answer with local AI** (`POST /v1/embeddings`). What counts as off-topic was measured with Qwen3-Embedding 0.6B; with other models, shared words decide.
   - **Router Endpoint *(optional)*:** Lightweight model for soft document-prior routing when titles aren't matched directly (under **Advanced**; leave blank if unused).
3. Click **Test**, then turn on **Answer with local AI** (or click **sparkles** in the search bar).

## Built-in MCP Server

The `knowledge-mapper` binary includes a standalone MCP stdio server with zero external dependencies. Its tools are `query_graph`, `ingest_document`, `list_documents`, `remove_document` and `verify_graph`.

The server and the app share `~/.knowledge_mapper/graph.json`. The app merges its own documents into that file and keeps the ones added through MCP, which you can read under **Claude's Memory** in the sidebar. For a document both have loaded, the app's copy wins.

Open **Settings → Connections** and click **Copy** to copy a ready-to-paste configuration pointing to your detected binary (falling back to `"knowledge-mapper"` if not found in standard paths). Paste it into any MCP client:

```json
{
  "knowledge-mapper": {
    "command": "knowledge-mapper",
    "args": ["--mcp"]
  }
}
```

## License

MIT License — see `LICENSE` for details.
