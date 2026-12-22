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

Get the `.dmg` from the [latest release](https://github.com/jgoonpkg/knowledge-mapper/releases/latest) and drag **CognitiveMediator** into Applications (Apple Silicon, macOS 13+).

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

- **Document Studio:** Drag and drop PDFs or text files (or paste text) to extract entities and relations into the graph.
- **Graph Explorer:** Pan and zoom the canvas, drag nodes, filter entities live, inspect source line attributions, and switch themes (Auto/Light/Dark + accent colors) in Settings.
- **Cognitive Trace:** Run queries across your loaded documents to inspect matched graph triples, deterministic evidence spans, and optional grounded synthesis (with **Copy Markdown**).
- **Clear:** Choose whether to clear only the app's documents, or everything including documents added through MCP.
- **Save & Open:** Workspaces autosave locally to `~/Library/Application Support/CognitiveMediator/autosave.json`, and can be exported or reopened via `Cmd+S` / `Cmd+O`.

## Optional Local AI Setup

1. Start any OpenAI-compatible server (for example, MLX, Ollama, LM Studio, or `llama.cpp`).
2. Open **Settings** (gear icon) in the toolbar and choose a preset (**MLX :8080**, **Ollama :11434**, **LM Studio :1234**, or **llama.cpp :8082**) or configure the three OpenAI-compatible endpoints:
   - **Chat Endpoint:** Main LLM for grounded synthesis (`POST /v1/chat/completions`).
   - **Embedding Endpoint:** Semantic chunk indexing and retrieval (`POST /v1/embeddings`).
   - **Router Endpoint *(optional)*:** Lightweight model for soft document-prior routing when titles aren't matched directly (leave blank if unused).
3. Click **Test Connection** (and **Test Router** if configured), then switch **Query Mode** to **Deterministic + Local AI** (or toggle **AI** in the top bar).
4. *(Optional)* Enable **Run local AI server only while app is open** and enter your own start/stop commands (for example `/path/to/start-server` and `/path/to/stop-server`) to auto-start on launch if offline and stop on quit when launched by the app.

## Built-in MCP Server

The `knowledge-mapper` binary includes a standalone MCP stdio server with zero external dependencies. Its tools are `query_graph`, `ingest_document`, `list_documents`, `remove_document` and `verify_graph`.

The server and the app share `~/.knowledge_mapper/graph.json`. The app merges its own documents into that file and keeps the ones added through MCP, although they do not appear in the app. For a document both have loaded, the app's copy wins.

Open **Settings** and click **Copy MCP Config** to copy a ready-to-paste configuration pointing to your detected binary (falling back to `"knowledge-mapper"` if not found in standard paths). Paste it into Claude Desktop, Cursor, OpenCode, or any MCP client:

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
