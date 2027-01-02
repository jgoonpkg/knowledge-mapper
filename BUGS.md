# Known bugs

Bugs that exist in the code right now. Newest first. Remove a bug once its fix is confirmed.

<!-- Copy this for each bug:

## Short name of the bug
- Found: YYYY-MM-DD
- What happens:
- How to make it happen:
- Where: file or part of the app
- Likely cause: (say "guess" if not proven)
- Related bugs:

-->

## Big libraries pause the window after each question
- Found: 2027-01-02
- What happens: With five manuals (about 3,800 pages) the window stops for about 1.5 seconds after Return. It was four seconds before the sentence lookup was fixed.
- How to make it happen: Load several large PDFs and ask a question.
- Where: `reframe` and `arrangeNodes` in the Mac app
- Likely cause: the dot map is laid out and redrawn on the main thread for every answer
- Related bugs: none known

## Some PDFs lose "fi" and "fl"
- Found: 2027-01-02
- What happens: "files" becomes "les" and "flexibility" becomes "exibility", so searching for those exact words misses them.
- How to make it happen: Add a PDF whose font draws "fi" and "fl" as one sign, such as the Live 8 manual.
- Where: `readFile` in `AppState.swift`
- Likely cause: PDFKit gives no text for those signs (guess)
- Related bugs: none known

## Only the first of several dropped files is imported
- Found: 2026-12-29
- What happens: The old desktop window imports one file and skips the rest.
- How to make it happen: Drop two .txt files on it together.
- Where: `handle_dropped_files` in `src/main.rs`
- Likely cause: an import already running refuses the next one, and there is no queue
- Related bugs: none known

## A Word or PDF file that cannot be read fails silently
- Found: 2026-12-29
- What happens: Nothing happens and no message appears.
- How to make it happen: Drop a damaged .docx, or a .pdf you cannot open, on the old desktop window.
- Where: `handle_dropped_files` in `src/main.rs`
- Likely cause: the failed branches have no message
- Related bugs: none known

## A failed backup says nothing
- Found: 2026-12-29
- What happens: `graph.json.bak` can be out of date without a warning. The save itself still works or reports its error.
- How to make it happen: Make `graph.json.bak` read-only, then save.
- Where: `save_to_file` in `src/graph.rs`
- Likely cause: the copy's error is ignored; printing it would garble the terminal version
- Related bugs: none known

## A model's repeated mentions are cited once
- Found: 2026-12-29
- What happens: With an MLX or Ollama model, an entity cites only its first mention in each chunk.
- How to make it happen: Import text naming someone twice using a model.
- Where: `parse_structured_json_to_report` in `src/parser.rs`
- Likely cause: it looks each name up once
- Related bugs: none known
