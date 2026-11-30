# Cognitive Mediator (Knowledge Mapper)

A macOS-native, offline-first application for ingesting documents, building an interactive knowledge graph, and querying it with deterministic evidence trails and optional local AI. Built with Rust, UniFFI, and SwiftUI.

## Prerequisites

- macOS with Xcode Command Line Tools (`xcode-select --install`)
- Rust toolchain (`cargo` / `rustup`)
- Optional: any OpenAI-compatible local AI server (MLX, Ollama, LM Studio, `llama.cpp`, or `Local-ai-tools`)

## Build & Run

    git clone https://github.com/jgoonpkg/knowledge-mapper.git
    cd knowledge-mapper
    bash scripts/package_swiftui_app.sh
    open target/release/CognitiveMediator.app

## Using the App

- **Document Studio:** Drag and drop PDFs or text files (or paste text) to extract entities and relations into the graph.
- **Graph Explorer:** Pan and zoom the canvas, drag nodes, filter entities live, inspect source line attributions, and switch themes (Auto/Light/Dark + accent colors) in Settings.
- **Cognitive Trace:** Ask questions across your loaded documents to view matched graph triples, deterministic evidence spans, and optional AI-synthesized answers (with **Copy Markdown**).
- **Save & Open:** Workspaces autosave locally to `~/Library/Application Support/CognitiveMediator/autosave.json`, and can be exported or reopened via `Cmd+S` / `Cmd+O`.

## Optional Local AI Setup

1. Start any OpenAI-compatible server (for example, Ollama, LM Studio, `llama.cpp`, or `Local-ai-tools`).
2. Open **Settings** (gear icon) in the toolbar and choose a preset (**MLX :8080**, **Ollama :11434**, **LM Studio :1234**, or **llama.cpp :8082**) or configure the three OpenAI-compatible endpoints:
   - **Chat Endpoint:** Main LLM for grounded synthesis (`POST /v1/chat/completions`).
   - **Embedding Endpoint:** Semantic chunk indexing and retrieval (`POST /v1/embeddings`).
   - **Router Endpoint *(optional)*:** Lightweight model for soft document-prior routing when titles aren't matched directly (leave blank if unused).
3. Click **Test Connection** (and **Test Router** if configured) and toggle **AI** on next to **Ask Engine**.
4. *(Optional)* Enable **Run local AI server only while app is open** and set your start/stop commands (for example `~/local-ai/bin/start-ai` and `~/local-ai/bin/stop-ai`) to auto-start on launch if offline and stop on quit when launched by the app.

## Built-in MCP Server (Optional)

The `knowledge-mapper` binary includes a standalone MCP stdio server (`query_graph` and `ingest_document`) with zero external dependencies. In **Settings**, click **Copy MCP Config** (or add the block below to Claude Desktop, Cursor, OpenCode, or any MCP client):

    {
      "knowledge-mapper": {
        "command": "/path/to/knowledge-mapper/target/release/knowledge-mapper",
        "args": ["--mcp"]
      }
    }

## License

MIT License — see `LICENSE` for details.
