//! MCP stdio server (`--mcp`) and the shared ingestion path for `--ingest`.

use knowledge_mapper::query::{
    definitions, paths_to_place, shortest_path_edges, without_question_verb,
};
use std::collections::{BTreeMap, HashSet};
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};

use knowledge_mapper::graph::{
    load_graph, lock_store, resolve_span, Edge, Graph, GraphData, SourceSpan,
};
use knowledge_mapper::parser::{chunk_text_for_ingestion, extract_graph_data_diagnosed_at};
use serde_json::{json, Value};

const MAX_CITES: usize = 3;
const MAX_LINE_CHARS: usize = 200;

const SYNC_CAVEAT: &str = "Store: ~/.knowledge_mapper/graph.json. The Cognitive Mediator desktop app merges its own documents into this file and keeps the ones added here, though they do not appear in the app. For a doc_id the app has loaded, the app's copy wins.";

const STOP_WORDS: &[&str] = &[
    "a", "about", "an", "and", "any", "are", "as", "at", "be", "been", "but", "by", "can", "could",
    "did", "do", "does", "for", "from", "had", "has", "have", "how", "if", "in", "into", "is",
    "it", "its", "me", "my", "of", "on", "or", "our", "should", "so", "tell", "than", "that",
    "the", "their", "them", "then", "there", "these", "they", "this", "those", "to", "was", "we",
    "were", "what", "when", "where", "which", "who", "whom", "why", "will", "with", "would", "you",
    "your",
];

fn upsert(graph: &mut Graph, doc_id: &str, title: String, content: String) {
    let mut merged = GraphData::default();
    for (range, base_line) in chunk_text_for_ingestion(&content, 3000) {
        let rep = extract_graph_data_diagnosed_at(
            &content[range.clone()],
            doc_id,
            base_line,
            range.start,
        );
        merged.entities.extend(rep.graph_data.entities);
        merged.relationships.extend(rep.graph_data.relationships);
    }
    graph.upsert_document_data(doc_id.to_string(), title, content, merged);
}

fn save(graph: &Graph, path: &Path) -> Result<(), String> {
    graph
        .save_to_file(path)
        .map_err(|e| format!("cannot save {}: {}", path.display(), e))
}

/// The `--ingest` CLI: upserts the JSON object read from stdin.
pub fn ingest_cli(path: &Path, input: &str) -> Result<Value, String> {
    let args: Value =
        serde_json::from_str(input).map_err(|e| format!("input is not valid JSON: {}", e))?;
    let content = required_str(&args, "content")?;
    let doc_id = optional_str(&args, "doc_id")?.map_or_else(
        || format!("note-{:016x}", content_hash(content)),
        str::to_string,
    );
    let title = optional_str(&args, "title")?.unwrap_or(&doc_id).to_string();
    let _lock = lock_store(path)?;
    let mut graph = load_graph(path)?;
    upsert(&mut graph, &doc_id, title, content.to_string());
    save(&graph, path)?;
    Ok(
        json!({ "ok": true, "doc_id": doc_id, "nodes": graph.nodes.len(), "edges": graph.edges.len() }),
    )
}

fn required_str<'a>(args: &'a Value, key: &str) -> Result<&'a str, String> {
    match args[key].as_str() {
        Some(s) if !s.trim().is_empty() => Ok(s),
        _ => Err(format!(
            "'{}' is required and must be a non-empty string",
            key
        )),
    }
}

fn optional_str<'a>(args: &'a Value, key: &str) -> Result<Option<&'a str>, String> {
    match &args[key] {
        Value::Null => Ok(None),
        Value::String(s) if !s.trim().is_empty() => Ok(Some(s)),
        _ => Err(format!("'{}' must be a non-empty string", key)),
    }
}

/// FNV-1a: stable across builds, unlike `DefaultHasher`.
fn content_hash(text: &str) -> u64 {
    text.bytes().fold(0xcbf2_9ce4_8422_2325, |h, b| {
        (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3)
    })
}

fn looks_like_path(input: &str) -> bool {
    let s = input.trim();
    if s.contains('\n') {
        return false;
    }
    let has_ext = [".txt", ".md", ".markdown", ".pdf"]
        .iter()
        .any(|e| s.to_lowercase().ends_with(e));
    let rooted =
        s.starts_with('/') || s.starts_with("~/") || s.starts_with("./") || s.starts_with("../");
    (rooted && (has_ext || !s.contains(' '))) || (has_ext && !s.contains(char::is_whitespace))
}

struct Source {
    default_id: String,
    default_title: String,
    content: String,
}

fn read_source(input: &str) -> Result<Source, String> {
    let expanded = match (input.strip_prefix("~/"), std::env::var_os("HOME")) {
        (Some(rest), Some(home)) => PathBuf::from(home).join(rest),
        _ => PathBuf::from(input),
    };
    if expanded.is_dir() {
        return Err(format!(
            "{} is a directory; pass a .txt or .md file",
            expanded.display()
        ));
    }
    if !expanded.is_file() {
        if looks_like_path(input) {
            return Err(format!("file not found: {}", expanded.display()));
        }
        return Ok(Source {
            default_id: format!("note-{:016x}", content_hash(input)),
            default_title: input
                .trim()
                .lines()
                .next()
                .unwrap_or("Note")
                .chars()
                .take(60)
                .collect(),
            content: input.to_string(),
        });
    }
    let ext = expanded
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_lowercase();
    if !["txt", "md", "markdown"].contains(&ext.as_str()) {
        return Err(format!(
            "unsupported file type '{}': only .txt/.md. For PDFs, extract text with local-ai-tools read_pdf and pass the text.",
            expanded.display()
        ));
    }
    let content = std::fs::read_to_string(&expanded)
        .map_err(|e| format!("cannot read {}: {}", expanded.display(), e))?;
    if content.trim().is_empty() {
        return Err(format!("{} is empty", expanded.display()));
    }
    let name = expanded
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("doc");
    Ok(Source {
        default_id: format!("file-{}", name),
        default_title: name.to_string(),
        content,
    })
}

fn entity_count(graph: &Graph, doc_id: &str) -> usize {
    graph
        .nodes
        .iter()
        .filter(|n| n.attributions.iter().any(|a| a.doc_id == doc_id))
        .count()
}

fn ingest_document(path: &Path, args: &Value) -> Result<Value, String> {
    let source = read_source(required_str(args, "path_or_text")?)?;
    let doc_id = optional_str(args, "doc_id")?
        .map(str::to_string)
        .unwrap_or(source.default_id);
    let title = optional_str(args, "title")?.map(str::to_string);
    let replace = args["replace"].as_bool().unwrap_or(false);

    let _lock = lock_store(path)?;
    let mut graph = load_graph(path)?;
    if let Some(existing) = graph.documents.get(&doc_id) {
        if existing.content == source.content {
            return Ok(
                json!({ "ok": true, "doc_id": doc_id, "unchanged": true, "entities": entity_count(&graph, &doc_id) }),
            );
        }
        if !replace {
            return Err(format!(
                "doc_id '{}' already holds different content. Pass replace=true to overwrite it, or choose another doc_id.",
                doc_id
            ));
        }
    }
    upsert(
        &mut graph,
        &doc_id,
        title.unwrap_or(source.default_title),
        source.content,
    );
    save(&graph, path)?;
    Ok(json!({ "ok": true, "doc_id": doc_id, "entities": entity_count(&graph, &doc_id) }))
}

fn tokens(text: &str) -> Vec<String> {
    text.to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn is_stop(word: &str) -> bool {
    STOP_WORDS.contains(&word)
}

/// Whole-label matches outrank whole-word hits, which outrank shared prefixes.
fn score_name(name: &str, question: &[String], terms: &[String]) -> u32 {
    let label = tokens(name);
    if label.iter().all(|t| is_stop(t)) {
        return 0;
    }
    let content: Vec<&String> = label.iter().filter(|t| !is_stop(t)).collect();
    if content.len() == terms.len() && content.iter().zip(terms).all(|(a, b)| *a == b) {
        return 1000;
    }
    if question.windows(label.len()).any(|w| w == label.as_slice()) {
        return 500 + 10 * content.len() as u32;
    }
    terms
        .iter()
        .map(|term| {
            if label.contains(term) {
                10
            } else if content.iter().any(|w| {
                let (a, b) = (w.chars().count(), term.chars().count());
                // Close lengths only: "coldwater" is not a form of "cold".
                a.min(b) >= 4
                    && a.abs_diff(b) <= 3
                    && (w.starts_with(term.as_str()) || term.starts_with(w.as_str()))
            }) {
                1
            } else {
                0
            }
        })
        .sum()
}

/// The source line around a verified span, windowed to `MAX_LINE_CHARS`.
fn line_at(content: &str, span: &SourceSpan) -> String {
    let start = content[..span.start].rfind('\n').map_or(0, |i| i + 1);
    let end = content[span.end..]
        .find('\n')
        .map_or(content.len(), |i| span.end + i);
    let line = &content[start..end];
    let total = line.chars().count();
    if total <= MAX_LINE_CHARS {
        return line.trim().to_string();
    }
    let lead = content[start..span.start]
        .chars()
        .count()
        .saturating_sub(MAX_LINE_CHARS / 4);
    let window: String = line.chars().skip(lead).take(MAX_LINE_CHARS).collect();
    format!(
        "{}{}{}",
        if lead > 0 { "…" } else { "" },
        window.trim(),
        if lead + MAX_LINE_CHARS < total {
            "…"
        } else {
            ""
        }
    )
}

#[derive(Default)]
struct Evidence {
    lines: BTreeMap<String, String>,
    unverified: HashSet<(String, usize, usize)>,
}

impl Evidence {
    /// Adds to `item` up to `MAX_CITES` "doc_id:line" keys for byte-verified spans, one from each
    /// document before a second from any, and how many more lines there are.
    fn cite(
        &mut self,
        mut item: Value,
        graph: &Graph,
        spans: &[SourceSpan],
        doc_filter: Option<&str>,
    ) -> Value {
        let mut keys: Vec<String> = Vec::new();
        let mut lines: HashSet<(&str, usize)> = HashSet::new();
        let mut per_doc: BTreeMap<&str, usize> = BTreeMap::new();
        let mut ranked: Vec<(usize, &SourceSpan)> = Vec::new();
        for span in spans
            .iter()
            .filter(|s| doc_filter.is_none_or(|d| s.doc_id == d))
        {
            if lines.insert((&span.doc_id, span.line)) {
                let nth = per_doc.entry(&span.doc_id).or_default();
                ranked.push((*nth, span));
                *nth += 1;
            }
        }
        ranked.sort_by_key(|(nth, _)| *nth);
        let mut tried = 0;
        for (_, span) in &ranked {
            let span = *span;
            if keys.len() == MAX_CITES {
                break;
            }
            tried += 1;
            match resolve_span(graph, span, 0) {
                Ok(resolved) => {
                    let key = format!("{}:{}", span.doc_id, resolved.line);
                    if !keys.contains(&key) {
                        let content = &graph.documents[&span.doc_id].content;
                        self.lines
                            .entry(key.clone())
                            .or_insert_with(|| line_at(content, span));
                        keys.push(key);
                    }
                }
                Err(_) => {
                    self.unverified
                        .insert((span.doc_id.clone(), span.start, span.end));
                }
            }
        }
        item["cite"] = json!(keys);
        if tried < ranked.len() {
            item["more_cites"] = json!(ranked.len() - tried);
        }
        item
    }
}

fn query_graph(path: &Path, args: &Value) -> Result<Value, String> {
    let question = tokens(&without_question_verb(
        &required_str(args, "question")?.to_ascii_lowercase(),
    ));
    let max_paths = match &args["max_paths"] {
        Value::Null => 3,
        v => v
            .as_u64()
            .filter(|n| (1..=20).contains(n))
            .ok_or("'max_paths' must be an integer from 1 to 20")? as usize,
    };
    let doc_filter = optional_str(args, "doc_id")?;
    let terms: Vec<String> = question.iter().filter(|t| !is_stop(t)).cloned().collect();
    if terms.is_empty() {
        return Err("question has no searchable words (only punctuation or stop-words)".into());
    }
    let graph = load_graph(path)?;
    if let Some(d) = doc_filter {
        if !graph.documents.contains_key(d) {
            return Err(format!("unknown doc_id '{}'; call list_documents", d));
        }
    }

    let mut hits: Vec<_> = graph
        .nodes
        .iter()
        .filter(|n| doc_filter.is_none_or(|d| n.attributions.iter().any(|a| a.doc_id == d)))
        .filter_map(|n| {
            let names = std::iter::once(&n.label).chain(n.aliases.iter());
            let mut score = names
                .map(|name| score_name(name, &question, &terms))
                .max()
                .unwrap_or(0);
            if n.kind
                .as_deref()
                .is_some_and(|k| terms.contains(&k.to_lowercase()))
            {
                score += 3;
            }
            (score > 0).then_some((score, n))
        })
        .collect();
    hits.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.label.cmp(&b.1.label)));
    // Once something matches by whole word or better, drop prefix-only noise.
    if hits.first().is_some_and(|h| h.0 >= 10) {
        hits.retain(|h| h.0 >= 10);
    }
    // Two entities the question names in full (500+) are asking how they connect.
    let named: Vec<&str> = hits
        .iter()
        .filter(|h| h.0 >= 500)
        .take(2)
        .map(|h| h.1.id.as_str())
        .collect();
    let in_scope =
        |e: &Edge| doc_filter.is_none_or(|d| e.attributions.iter().any(|a| a.doc_id == d));
    let matches_omitted = hits.len().saturating_sub(max_paths);
    hits.truncate(max_paths);
    let path_edges = match named[..] {
        [from, to] => shortest_path_edges(&graph, from, to, 6, in_scope).unwrap_or_default(),
        // One name or none: a place question still has to walk the chain to the place.
        _ => {
            let seeds: Vec<&str> = hits.iter().map(|(_, n)| n.id.as_str()).collect();
            let mut edges: Vec<&Edge> = Vec::new();
            let question = required_str(args, "question")?;
            for edge in paths_to_place(&graph, question, &seeds, in_scope)
                .into_iter()
                .flatten()
            {
                if !edges.iter().any(|e| std::ptr::eq(*e, edge)) {
                    edges.push(edge);
                }
            }
            edges
        }
    };

    let matched: HashSet<&str> = hits.iter().map(|(_, n)| n.id.as_str()).collect();
    let mut evidence = Evidence::default();
    let matches: Vec<Value> = hits
        .iter()
        .map(|(_, n)| {
            evidence.cite(
                json!({ "label": n.label, "kind": n.kind }),
                &graph,
                &n.attributions,
                doc_filter,
            )
        })
        .collect();
    let label = |id: &str| {
        graph
            .nodes
            .iter()
            .find(|n| n.id == id)
            .map_or(id.to_string(), |n| n.label.clone())
    };
    let direct = graph
        .edges
        .iter()
        .filter(|e| matched.contains(e.from.as_str()) || matched.contains(e.to.as_str()))
        .filter(|e| in_scope(e) && !path_edges.iter().any(|p| std::ptr::eq(*p, *e)));
    let related: Vec<&Edge> = path_edges.iter().copied().chain(direct).collect();
    let edges: Vec<Value> = related
        .iter()
        .take(max_paths * 4)
        .map(|e| {
            evidence.cite(
                json!({ "from": label(&e.from), "rel": e.relation, "to": label(&e.to) }),
                &graph,
                &e.attributions,
                doc_filter,
            )
        })
        .collect();

    let mut out = json!({ "matches": matches, "edges": edges, "evidence": evidence.lines });
    let defined: Vec<Value> = definitions(&graph, required_str(args, "question")?, doc_filter)
        .iter()
        .map(|s| {
            let text = s.excerpt.split_whitespace().collect::<Vec<_>>().join(" ");
            json!({ "cite": format!("{}:{}", s.doc_id, s.line), "text": text })
        })
        .collect();
    if !defined.is_empty() {
        out["definition"] = json!(defined);
    }
    if !evidence.unverified.is_empty() {
        out["unverified_spans_omitted"] = json!(evidence.unverified.len());
    }
    if related.len() > max_paths * 4 {
        out["edges_omitted"] = json!(related.len() - max_paths * 4);
    }
    if matches_omitted > 0 {
        out["matches_omitted"] = json!(matches_omitted);
    }
    if matched.is_empty() {
        out["hint"] = json!("no entity matched; try the entity's exact name, or list_documents");
    }
    Ok(out)
}

fn list_documents(path: &Path) -> Result<Value, String> {
    let graph = load_graph(path)?;
    let mut docs: Vec<_> = graph.documents.values().collect();
    docs.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(json!({ "documents": docs.iter().map(|d| json!({
        "id": d.id, "title": d.title, "chars": d.content.chars().count(), "entities": entity_count(&graph, &d.id)
    })).collect::<Vec<_>>() }))
}

fn remove_document(path: &Path, args: &Value) -> Result<Value, String> {
    let doc_id = required_str(args, "doc_id")?;
    let _lock = lock_store(path)?;
    let mut graph = load_graph(path)?;
    if !graph.remove_document(doc_id) {
        return Err(format!("unknown doc_id '{}'; call list_documents", doc_id));
    }
    save(&graph, path)?;
    Ok(
        json!({ "ok": true, "removed": doc_id, "nodes": graph.nodes.len(), "edges": graph.edges.len() }),
    )
}

fn verify_graph(path: &Path) -> Result<Value, String> {
    let (checked, errors) = load_graph(path)?.verify();
    let mut out =
        json!({ "ok": errors.is_empty(), "spans_checked": checked, "errors": errors.len() });
    if !errors.is_empty() {
        out["first_errors"] = json!(errors.iter().take(10).collect::<Vec<_>>());
    }
    Ok(out)
}

fn call_tool(path: &Path, name: &str, args: &Value) -> Result<Value, String> {
    match name {
        "query_graph" => query_graph(path, args),
        "ingest_document" => ingest_document(path, args),
        "list_documents" => list_documents(path),
        "remove_document" => remove_document(path, args),
        "verify_graph" => verify_graph(path),
        _ => Err(format!("unknown tool: {}", name)),
    }
}

fn tool_specs() -> Value {
    let tool = |name: &str, description: String, properties: Value, required: &[&str]| {
        json!({ "name": name, "description": description,
                "inputSchema": { "type": "object", "properties": properties, "required": required } })
    };
    json!([
        tool("query_graph",
            format!("Find named entities and their relationships in ingested documents, with byte-verified 'doc_id:line' citations. 'definition' holds the sentences that say what the thing asked about is. 'more_cites', 'edges_omitted' and 'matches_omitted' count what was left out: raise max_paths or set doc_id to see more. For saved notes or preferences use local-ai-tools search_memory. {}", SYNC_CAVEAT),
            json!({
                "question": { "type": "string", "description": "Entity names or a question naming them" },
                "max_paths": { "type": "integer", "minimum": 1, "maximum": 20, "description": "Max matched entities (default 3)" },
                "doc_id": { "type": "string", "description": "Limit to one document" }
            }), &["question"]),
        tool("ingest_document",
            format!("Add a .txt/.md file or raw prose to the document graph. Extract PDFs first with local-ai-tools read_pdf; for short notes use save_memory. {}", SYNC_CAVEAT),
            json!({
                "path_or_text": { "type": "string", "description": "Path to a .txt/.md file, or the raw text" },
                "title": { "type": "string" },
                "doc_id": { "type": "string", "description": "Default: file-<name>, or a content hash for raw text" },
                "replace": { "type": "boolean", "description": "Overwrite an existing doc_id whose content differs" }
            }), &["path_or_text"]),
        tool("list_documents",
            "List ingested documents with id, title, size and entity count.".to_string(),
            json!({}), &[]),
        tool("remove_document",
            "Permanently remove one document and the entities and edges supported only by it. The desktop app restores a document it still has loaded on its next save.".to_string(),
            json!({ "doc_id": { "type": "string" } }), &["doc_id"]),
        tool("verify_graph",
            "Check every citation span against the stored document text.".to_string(),
            json!({}), &[]),
    ])
}

/// Handles one JSON-RPC line. `None` means no reply is due (blank line or notification).
fn handle_line(path: &Path, line: &str) -> Option<Value> {
    let line = line.trim();
    if line.is_empty() {
        return None;
    }
    let error = |id: Value, code: i32, message: &str| {
        Some(json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } }))
    };
    let Ok(req) = serde_json::from_str::<Value>(line) else {
        return error(Value::Null, -32700, "parse error");
    };
    if !req.is_object() {
        return error(Value::Null, -32600, "send one JSON-RPC object per line");
    }
    let id = req.get("id").cloned()?;
    let result = match req["method"].as_str().unwrap_or("") {
        "initialize" => json!({
            "protocolVersion": "2024-11-05",
            "capabilities": { "tools": {} },
            "serverInfo": { "name": "knowledge-mapper", "version": env!("CARGO_PKG_VERSION") }
        }),
        "ping" => json!({}),
        "tools/list" => json!({ "tools": tool_specs() }),
        "tools/call" => {
            let name = req["params"]["name"].as_str().unwrap_or("");
            let (text, is_error) = match call_tool(path, name, &req["params"]["arguments"]) {
                Ok(value) => (value.to_string(), false),
                Err(message) => (message, true),
            };
            json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
        }
        _ => return error(id, -32601, "method not found"),
    };
    Some(json!({ "jsonrpc": "2.0", "id": id, "result": result }))
}

pub fn run_mcp_stdio() {
    serve(
        &Graph::default_storage_path(),
        std::io::stdin().lock(),
        std::io::stdout(),
    );
}

fn serve(path: &Path, input: impl BufRead, mut output: impl Write) {
    // Bytes, not lines(): invalid UTF-8 there is an error that would end the session.
    for line in input.split(b'\n') {
        let Ok(line) = line else { break };
        if let Some(response) = handle_line(path, &String::from_utf8_lossy(&line)) {
            if writeln!(output, "{}", response)
                .and_then(|_| output.flush())
                .is_err()
            {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Store(PathBuf);

    impl Store {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("km-mcp-{}-{}", std::process::id(), name));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Store(dir)
        }
        fn graph(&self) -> PathBuf {
            self.0.join("graph.json")
        }
        fn file(&self, name: &str, bytes: &[u8]) -> String {
            let p = self.0.join(name);
            std::fs::write(&p, bytes).unwrap();
            p.to_string_lossy().into_owned()
        }
        fn call(&self, name: &str, args: Value) -> Result<Value, String> {
            call_tool(&self.graph(), name, &args)
        }
    }

    impl Drop for Store {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn invalid_utf8_does_not_end_the_session() {
        let input = b"\xff\xfe bad\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\r\n";
        let mut output = Vec::new();
        serve(Path::new("unused"), &input[..], &mut output);
        let replies: Vec<Value> = output
            .split(|b| *b == b'\n')
            .filter(|l| !l.is_empty())
            .map(|l| serde_json::from_slice(l).unwrap())
            .collect();
        assert_eq!(replies[0]["error"]["code"], -32700);
        assert_eq!(replies[1]["id"], 2);
    }

    #[test]
    fn cli_ingest_refuses_input_without_content() {
        let store = Store::new("cli");
        let path = store.graph();
        ingest_cli(&path, r#"{"content":"Alice Johnson works at Acme."}"#).unwrap();
        assert!(ingest_cli(&path, r#"{"title":"oops"}"#).is_err());
        assert!(ingest_cli(&path, "not json").is_err());
        // Two unnamed documents must not replace each other.
        ingest_cli(&path, r#"{"content":"Bob Smith founded Globex."}"#).unwrap();
        assert_eq!(load_graph(&path).unwrap().documents.len(), 2);
    }

    const TEXT: &str =
        "Alice Johnson works at Acme Corporation.\nAcme Corporation acquired Beta Labs.\n";

    #[test]
    fn raw_notes_get_distinct_stable_ids() {
        let s = Store::new("ids");
        let a = s
            .call(
                "ingest_document",
                json!({ "path_or_text": "First note about Acme." }),
            )
            .unwrap();
        let b = s
            .call(
                "ingest_document",
                json!({ "path_or_text": "Second note about Beta." }),
            )
            .unwrap();
        let again = s
            .call(
                "ingest_document",
                json!({ "path_or_text": "First note about Acme." }),
            )
            .unwrap();
        assert_ne!(a["doc_id"], b["doc_id"]);
        assert_eq!(again["unchanged"], true);
        assert_eq!(
            s.call("list_documents", json!({})).unwrap()["documents"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
    }

    #[test]
    fn replacing_content_requires_replace_flag() {
        let s = Store::new("replace");
        s.call(
            "ingest_document",
            json!({ "path_or_text": TEXT, "doc_id": "d" }),
        )
        .unwrap();
        let other = json!({ "path_or_text": "Different text.", "doc_id": "d" });
        assert!(s
            .call("ingest_document", other.clone())
            .unwrap_err()
            .contains("replace=true"));
        let mut forced = other;
        forced["replace"] = json!(true);
        assert!(s.call("ingest_document", forced).is_ok());
    }

    #[test]
    fn bad_files_are_errors_and_change_nothing() {
        let s = Store::new("files");
        let good = s.file("a.md", TEXT.as_bytes());
        s.call("ingest_document", json!({ "path_or_text": good }))
            .unwrap();
        let before = std::fs::read(s.graph()).unwrap();
        let bad = [
            s.file("bin.md", &[0xff, 0xfe, 0x00]),
            s.file("empty.txt", b""),
            s.file("x.pdf", b"%PDF"),
            s.0.to_string_lossy().into_owned(),
            "/nonexistent/notes.md".to_string(),
            "missing.txt".to_string(),
        ];
        for path in bad {
            assert!(
                s.call(
                    "ingest_document",
                    json!({ "path_or_text": path, "replace": true })
                )
                .is_err(),
                "{}",
                path
            );
        }
        assert_eq!(std::fs::read(s.graph()).unwrap(), before);
    }

    #[test]
    fn corrupt_store_is_never_overwritten() {
        let s = Store::new("corrupt");
        std::fs::write(s.graph(), "{not json").unwrap();
        for (tool, args) in [
            ("ingest_document", json!({ "path_or_text": TEXT })),
            ("query_graph", json!({ "question": "Acme" })),
        ] {
            assert!(s.call(tool, args).unwrap_err().contains("left untouched"));
        }
        assert_eq!(std::fs::read_to_string(s.graph()).unwrap(), "{not json");
    }

    #[test]
    fn query_ignores_punctuation_and_stop_words() {
        let s = Store::new("query");
        s.call(
            "ingest_document",
            json!({ "path_or_text": TEXT, "doc_id": "d" }),
        )
        .unwrap();
        let out = s
            .call(
                "query_graph",
                json!({ "question": "What is the Acme Corporation?" }),
            )
            .unwrap();
        assert_eq!(out["matches"][0]["label"], "Acme Corporation", "{}", out);
        let cite = out["matches"][0]["cite"][0].as_str().unwrap();
        assert!(out["evidence"][cite]
            .as_str()
            .unwrap()
            .contains("Acme Corporation"));
        assert!(s
            .call("query_graph", json!({ "question": "what is the?" }))
            .is_err());
        assert!(s
            .call(
                "query_graph",
                json!({ "question": "Acme", "doc_id": "nope" })
            )
            .is_err());
        assert!(s
            .call(
                "query_graph",
                json!({ "question": "Acme", "max_paths": "3" })
            )
            .is_err());
    }

    #[test]
    fn exact_labels_outrank_partial_hits() {
        let q = tokens("Acme");
        let exact = score_name("Acme", &q, &q);
        let word = score_name("Acme Corporation", &q, &q);
        let prefix = score_name("Acmeco", &q, &q);
        assert!(exact > word && word > prefix && prefix > 0);
        assert_eq!(score_name("The", &tokens("the acme"), &q), 0);
        let terms = |s: &str| tokens(s);
        assert_eq!(
            score_name("cold storage", &terms("coldwater"), &terms("coldwater")),
            0
        );
        assert!(score_name("owners", &terms("owner"), &terms("owner")) > 0);
    }

    #[test]
    fn remove_and_verify() {
        let s = Store::new("remove");
        s.call(
            "ingest_document",
            json!({ "path_or_text": TEXT, "doc_id": "d" }),
        )
        .unwrap();
        assert_eq!(s.call("verify_graph", json!({})).unwrap()["ok"], true);
        s.call("remove_document", json!({ "doc_id": "d" })).unwrap();
        assert!(s.call("remove_document", json!({ "doc_id": "d" })).is_err());
    }

    #[test]
    fn protocol_errors() {
        let s = Store::new("rpc");
        let rpc = |line: &str| handle_line(&s.graph(), line);
        assert_eq!(rpc("garbage").unwrap()["error"]["code"], -32700);
        assert_eq!(
            rpc(r#"{"id":1,"method":"nope"}"#).unwrap()["error"]["code"],
            -32601
        );
        assert!(rpc(r#"{"method":"notifications/initialized"}"#).is_none());
        let unknown = rpc(r#"{"id":2,"method":"tools/call","params":{"name":"nope"}}"#).unwrap();
        assert_eq!(unknown["result"]["isError"], true);
        let init = rpc(r#"{"id":3,"method":"initialize"}"#).unwrap();
        assert_eq!(
            init["result"]["serverInfo"]["version"],
            env!("CARGO_PKG_VERSION")
        );
    }

    fn links(out: &Value) -> Vec<(String, String)> {
        out["edges"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| {
                (
                    e["from"].as_str().unwrap().to_string(),
                    e["to"].as_str().unwrap().to_string(),
                )
            })
            .collect()
    }

    const CHAIN: &str = "Alice Johnson works at Acme Corporation.\nAcme Corporation acquired Beta Labs.\nBeta Labs built Gamma Engine.\nDelta Group owns Gamma Engine.\n";

    #[test]
    fn two_named_entities_return_the_path_between_them() {
        let s = Store::new("path");
        s.call(
            "ingest_document",
            json!({ "path_or_text": CHAIN, "doc_id": "d" }),
        )
        .unwrap();
        let out = s
            .call(
                "query_graph",
                json!({ "question": "Alice Johnson and Delta Group" }),
            )
            .unwrap();
        let middle = out["edges"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["from"] == "Acme Corporation" && e["to"] == "Beta Labs")
            .unwrap_or_else(|| panic!("{out}"));
        assert_eq!(middle["cite"][0], "d:2");
        let one = s
            .call("query_graph", json!({ "question": "Alice Johnson" }))
            .unwrap();
        assert_eq!(
            links(&one),
            [("Alice Johnson".to_string(), "Acme Corporation".to_string())]
        );
    }

    #[test]
    fn a_scoped_path_never_uses_another_document() {
        let s = Store::new("scoped-path");
        let ends = "Alice Johnson works at Acme Corporation.\nDelta Group owns Gamma Engine.\n";
        let bridge = "Acme Corporation acquired Beta Labs.\nBeta Labs built Gamma Engine.\n";
        s.call(
            "ingest_document",
            json!({ "path_or_text": ends, "doc_id": "ends" }),
        )
        .unwrap();
        s.call(
            "ingest_document",
            json!({ "path_or_text": bridge, "doc_id": "bridge" }),
        )
        .unwrap();
        let ask = json!({ "question": "Alice Johnson and Delta Group", "doc_id": "ends" });
        let out = s.call("query_graph", ask).unwrap();
        assert!(
            links(&out)
                .iter()
                .all(|(from, _)| from != "Beta Labs" && from != "Acme Corporation"),
            "{out}"
        );
    }

    const TOWN: &str = "The Observatory built the Heron Telescope.\nThe Heron Telescope uses the Glasswing Mirror.\nFerrule Workshop manufactured the Glasswing Mirror.\nFerrule Workshop is located in Tovenport.\n";

    #[test]
    fn a_place_question_follows_the_chain_from_one_name() {
        let s = Store::new("place");
        s.call(
            "ingest_document",
            json!({ "path_or_text": TOWN, "doc_id": "d" }),
        )
        .unwrap();
        let ask = |q: &str| {
            s.call("query_graph", json!({ "question": q, "max_paths": 5 }))
                .unwrap()
        };
        let town = ("Ferrule Workshop".to_string(), "Tovenport".to_string());
        let out = ask("Which town made the mirror in the Heron Telescope?");
        assert!(links(&out).contains(&town), "{out}");
        let last = out["edges"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["to"] == "Tovenport")
            .unwrap();
        assert_eq!(last["cite"][0], "d:4");
        assert!(!links(&ask("Heron Telescope")).contains(&town));
    }

    #[test]
    fn a_scoped_place_chain_never_uses_another_document() {
        let s = Store::new("scoped-place");
        let (near, far) = TOWN.split_at(TOWN.find("Ferrule Workshop is").unwrap());
        s.call(
            "ingest_document",
            json!({ "path_or_text": near, "doc_id": "near" }),
        )
        .unwrap();
        s.call(
            "ingest_document",
            json!({ "path_or_text": far, "doc_id": "far" }),
        )
        .unwrap();
        let ask = json!({ "question": "Where was the Heron Telescope mirror made?", "doc_id": "near", "max_paths": 5 });
        let out = s.call("query_graph", ask).unwrap();
        assert!(links(&out).iter().all(|(_, to)| to != "Tovenport"), "{out}");
    }

    #[test]
    fn query_graph_does_not_match_the_questions_own_verb() {
        let s = Store::new("verb");
        s.call(
            "ingest_document",
            json!({ "path_or_text": "The browser contains samples.\nThe display shows decibels." }),
        )
        .unwrap();
        let out = s
            .call(
                "query_graph",
                json!({ "question": "What does the browser display?" }),
            )
            .unwrap();
        let labels: Vec<String> = out["matches"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["label"].as_str().unwrap().to_lowercase())
            .collect();
        assert!(
            labels.iter().any(|l| l.contains("browser")) && !labels.iter().any(|l| l == "display"),
            "{labels:?}"
        );
    }

    #[test]
    fn cites_cover_every_document_first_and_count_the_rest() {
        let s = Store::new("cites");
        s.call("ingest_document", json!({ "doc_id": "a", "path_or_text": "Ines Coldwater manages Harrowgate Cannery.\n".repeat(4) }))
            .unwrap();
        s.call(
            "ingest_document",
            json!({ "doc_id": "b", "path_or_text": "Ines Coldwater leads Brisk Hollow." }),
        )
        .unwrap();
        let out = s
            .call("query_graph", json!({ "question": "Ines Coldwater" }))
            .unwrap();
        assert_eq!(out["matches"][0]["cite"], json!(["a:1", "b:1", "a:2"]));
        assert_eq!(out["matches"][0]["more_cites"], 2);
    }

    #[test]
    fn the_sentence_that_defines_a_thing_is_given_whole() {
        let s = Store::new("define");
        let mentions = "Drag the Warp Marker to the left.\n\n".repeat(5);
        let text = format!("{mentions}Warp Markers let you lock a specific point in a sample to a place in the\ntimeline.\n");
        for (id, text) in [
            ("a", text.as_str()),
            ("b", "Move a Warp Marker with the arrow keys."),
        ] {
            s.call(
                "ingest_document",
                json!({ "doc_id": id, "path_or_text": text }),
            )
            .unwrap();
        }
        let ask = |args: Value| s.call("query_graph", args).unwrap()["definition"].clone();
        let whole = json!([{
            "cite": "a:11",
            "text": "Warp Markers let you lock a specific point in a sample to a place in the timeline."
        }]);
        for question in ["What is a Warp Marker?", "Warp Marker", "\"warp markers\""] {
            assert_eq!(ask(json!({ "question": question })), whole, "{question}");
        }
        assert!(ask(json!({ "question": "Warp Marker", "doc_id": "b" })).is_null());
        assert!(ask(json!({ "question": "Who moved the Warp Marker?" })).is_null());
    }

    #[test]
    fn dropped_edges_are_counted() {
        let s = Store::new("edges");
        let text: String = ('A'..='H')
            .map(|c| format!("Ines Coldwater manages Plant {c}{c}.\n"))
            .collect();
        s.call(
            "ingest_document",
            json!({ "doc_id": "a", "path_or_text": text }),
        )
        .unwrap();
        let out = s
            .call(
                "query_graph",
                json!({ "question": "Ines Coldwater", "max_paths": 1 }),
            )
            .unwrap();
        assert_eq!(out["edges"].as_array().unwrap().len(), 4);
        assert_eq!(out["edges_omitted"], 4);
    }

    #[test]
    fn a_request_that_is_not_an_object_gets_an_error() {
        let reply = handle_line(Path::new("unused"), "[]").unwrap();
        assert_eq!(reply["error"]["code"], -32600);
    }
}
