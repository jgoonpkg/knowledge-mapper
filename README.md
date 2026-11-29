# Cognitive Mediator (Knowledge Mapper)

A macOS‑native, offline‑first application for ingesting documents, building a knowledge graph, and querying it with natural language.

## Quick Start

1. **Launch the app**
   ```bash
   open target/release/CognitiveMediator.app
   ```
   or double‑click the app bundle in Finder.

2. **Import documents**
   * Drag‑and‑drop PDFs, DOCX, or plain‑text files onto the **Ingest** tab, or use the **+** button in the left sidebar.
   * The app extracts entities, relationships, and (optionally) runs an offline Ollama LLM if you enable it in **Settings**.

3. **Run a query**
   * Switch to the **Query** tab, type a question like:
     ```
     Which fruits are mentioned and what animals like them?
     ```
   * Press **Enter** – the answer appears below the input, with a clickable `trace_path` that highlights the relevant nodes on the graph canvas.

4. **Export**
   * In the **Export** tab you can copy the graph as **Mermaid**, **Markdown**, or **CSV** for use in documentation, notebooks, or spreadsheets.

5. **Undo**
   * Click the ⟲ button on the top toolbar or press **⌘ Z** to revert the last action (up to 20 steps).

## Optional Ollama Integration

* Install Ollama (https://ollama.com) and start the server:
  ```bash
  ollama serve &
  ```
* Open **Settings** inside the app and enable **“Use Ollama for extraction (offline LLM)”**. When enabled, new documents are enriched with LLM‑generated concepts.

## Building & Packaging (for developers)

```bash
# Build a release binary
cargo build --release

# Package into a macOS .app bundle (already provided)
bash scripts/package_macos.sh
```

## Code Signing & Notarization (required for distribution)

1. **Obtain a Developer ID certificate** from the Apple Developer portal and install it in your macOS keychain.
2. **Sign the bundle** (replace `TEAMID` and `Your Name`):
   ```bash
   codesign --deep --force --verify --verbose \
     --options runtime \
     --sign "Developer ID Application: Your Name (TEAMID)" \
     target/release/CognitiveMediator.app
   ```
3. **Create a zip for notarization**:
   ```bash
   cd target/release
   zip -r CognitiveMediator.zip CognitiveMediator.app
   ```
4. **Submit for notarization** (you need an Apple ID with App Store Connect access):
   ```bash
   xcrun altool --notarize-app \
     --primary-bundle-id com.yourcompany.cognitivemediator \
     --username "YOUR_APPLE_ID@example.com" \
     --password "@keychain:AC_PASSWORD" \
     --file CognitiveMediator.zip
   ```
   *The command prints a UUID; wait for the email notification or poll with `altool --notarization-info <UUID>`.*
5. **Staple the notarization ticket**:
   ```bash
   xcrun stapler staple target/release/CognitiveMediator.app
   ```
6. **Verify**:
   ```bash
   codesign --verify --deep --strict target/release/CognitiveMediator.app
   spctl -a -t exec -vv target/release/CognitiveMediator.app
   ```

## Creating a DMG (optional distribution format)

```bash
# Ensure the signed app is present
bash scripts/package_macos.sh

# Create a compressed DMG
hdiutil create -volname "Cognitive Mediator" \
  -srcfolder target/release/CognitiveMediator.app \
  -ov -format UDZO CognitiveMediator.dmg
```

Distribute `CognitiveMediator.dmg` – users simply double‑click to mount and drag the app to their **Applications** folder.

## License

MIT License – see `LICENSE` for details.

---

*For any issues, open a GitHub issue or contact the maintainer.*