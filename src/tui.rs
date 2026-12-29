use std::io;
use std::path::Path;
use std::process::Command;
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::Duration;

use crossterm::event::{self, Event, KeyCode, KeyEventKind};
use crossterm::execute;
use crossterm::terminal::{
    disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen,
};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, List, ListItem, ListState, Paragraph, Wrap};
use ratatui::Terminal;

use knowledge_mapper::graph::{load_graph, normalize_text, resolve_span, Graph};
use knowledge_mapper::parser::{chunk_text_for_ingestion, extract_graph_data_diagnosed_at};
use knowledge_mapper::query::{query_knowledge_graph, QueryTrace};

#[derive(PartialEq, Eq)]
enum InputMode {
    Normal,
    Search,
    Ask,
    Ingest,
    Endpoint,
}

#[derive(PartialEq, Eq, Clone, Copy)]
enum RightPane {
    EntityDetails,
    GraphRagTrace,
}

struct AiResult {
    question: String,
    response: Result<String, String>,
}

pub fn run_tui() -> Result<(), Box<dyn std::error::Error>> {
    let path = Graph::default_storage_path();
    // Refuse to start on an unreadable store rather than showing it as empty.
    let mut graph = load_graph(&path)?;

    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let res = tui_loop(&mut terminal, &mut graph, &path);

    disable_raw_mode()?;
    execute!(terminal.backend_mut(), LeaveAlternateScreen)?;
    terminal.show_cursor()?;
    res
}

fn filtered_indices(graph: &Graph, query: &str) -> Vec<usize> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return (0..graph.nodes.len()).collect();
    }
    let terms: Vec<&str> = q.split_whitespace().collect();
    let mut scored: Vec<(usize, usize)> = graph
        .nodes
        .iter()
        .enumerate()
        .filter_map(|(i, n)| {
            let hay = format!(
                "{} {} {}",
                n.label,
                n.aliases.join(" "),
                n.kind.as_deref().unwrap_or("")
            )
            .to_lowercase();
            let hits = terms.iter().filter(|t| hay.contains(**t)).count();
            if hits > 0 {
                Some((hits, i))
            } else {
                None
            }
        })
        .collect();
    scored.sort_by_key(|a| std::cmp::Reverse(a.0));
    scored.into_iter().map(|(_, i)| i).collect()
}

fn left_out(unverified: usize) -> String {
    format!("{unverified} citation(s) left out: they no longer match the stored document.")
}

fn build_graphrag_context(graph: &Graph, trace: &QueryTrace) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "Deterministic Graph Summary:\n{}\n\n",
        trace.answer
    ));

    if !trace.matched_triples.is_empty() {
        out.push_str("Matched Graph Triples:\n");
        for t in trace.matched_triples.iter().take(12) {
            out.push_str(&format!(
                "- {} --[{}]--> {}\n",
                t.source, t.relation, t.target
            ));
        }
        out.push('\n');
    }

    if !trace.trace_path.is_empty() {
        out.push_str("Verified Source Evidence:\n");
        let mut unverified = 0;
        for sp in trace.trace_path.iter().take(6) {
            let title = graph
                .documents
                .get(&sp.doc_id)
                .map_or(sp.doc_id.as_str(), |d| d.title.as_str());
            if let Ok(r) = resolve_span(graph, sp, 1) {
                let snippet = format!("{}{}{}", r.before, r.matched, r.after)
                    .replace('\n', " ")
                    .trim()
                    .to_string();
                out.push_str(&format!("- [{} L{}] {}\n", title, r.line, snippet));
            } else {
                unverified += 1;
            }
        }
        if unverified > 0 {
            out.push_str(&format!("({})\n", left_out(unverified)));
        }
    }
    out
}

fn resolve_local_ai_model(endpoint: &str) -> Result<String, String> {
    let trimmed = endpoint.trim_end_matches('/');
    let models_url = if let Some(base) = trimmed.strip_suffix("/chat/completions") {
        format!("{base}/models")
    } else if trimmed.ends_with("/v1") {
        format!("{trimmed}/models")
    } else {
        return Err(format!(
            "cannot derive /models URL from '{endpoint}' — set KNOWLEDGE_MAPPER_AI_MODEL"
        ));
    };
    let output = Command::new("curl")
        .args(["-sS", "--max-time", "10", "--", &models_url])
        .output()
        .map_err(|e| format!("failed to query {models_url}: {e}"))?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "GET {models_url} failed ({}) — set KNOWLEDGE_MAPPER_AI_MODEL",
            err.trim()
        ));
    }
    let raw = String::from_utf8_lossy(&output.stdout);
    let parsed: serde_json::Value = serde_json::from_str(&raw).map_err(|e| {
        let preview: String = raw.chars().take(120).collect();
        format!("invalid JSON from {models_url} ({e}): {preview}")
    })?;
    let list = parsed["data"].as_array().ok_or_else(|| {
        let preview: String = raw.chars().take(120).collect();
        format!("no 'data' array from {models_url}: {preview}")
    })?;
    let non_embed = list.iter().find(|entry| {
        entry["id"]
            .as_str()
            .is_some_and(|id| !id.to_lowercase().contains("embed"))
    });
    non_embed
        .or_else(|| list.first())
        .and_then(|entry| entry["id"].as_str())
        .filter(|id| !id.trim().is_empty())
        .map(ToOwned::to_owned)
        .ok_or_else(|| {
            format!("no model id returned by {models_url} — set KNOWLEDGE_MAPPER_AI_MODEL")
        })
}

fn call_local_ai_chat(
    endpoint: &str,
    model: &str,
    question: &str,
    context: &str,
) -> Result<String, String> {
    if !endpoint.starts_with("http://") && !endpoint.starts_with("https://") {
        return Err("Invalid AI endpoint URL (must start with http:// or https://)".to_string());
    }
    let effective_model = if model.trim().is_empty() || model == "default" {
        resolve_local_ai_model(endpoint)?
    } else {
        model.to_string()
    };
    let payload = serde_json::json!({
        "model": effective_model,
        "messages": [
            {
                "role": "system",
                "content": "You are a concise, grounded knowledge-graph assistant. Answer ONLY using the provided GraphRAG triples and verified source evidence. Cite document titles and line numbers when available."
            },
            {
                "role": "user",
                "content": format!("Context:\n{}\nQuestion: {}", context, question)
            }
        ],
        "temperature": 0.2,
        "max_tokens": 1024
    });

    let body = serde_json::to_string(&payload).map_err(|e| format!("JSON encode error: {}", e))?;
    let output = Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "60",
            "-H",
            "Content-Type: application/json",
            "-d",
            &body,
            "--",
            endpoint,
        ])
        .output()
        .map_err(|e| format!("Failed to launch curl: {}", e))?;

    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Local AI unreachable ({})", err.trim()));
    }

    let raw = String::from_utf8_lossy(&output.stdout);
    let parsed: serde_json::Value =
        serde_json::from_str(&raw).map_err(|e| format!("Invalid AI JSON response: {}", e))?;

    if let Some(err_msg) = parsed["error"]["message"]
        .as_str()
        .or_else(|| parsed["detail"].as_str())
    {
        return Err(format!("AI server error: {}", err_msg));
    }

    let msg = &parsed["choices"][0]["message"];
    let content = msg["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let reasoning = msg["reasoning_content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    content.or(reasoning).map(ToOwned::to_owned).ok_or_else(|| {
        let finish = parsed["choices"][0]["finish_reason"]
            .as_str()
            .unwrap_or("unknown");
        format!("Empty response from local AI server (finish_reason: {finish})")
    })
}

fn tui_loop(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    graph: &mut Graph,
    graph_path: &Path,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut saved = graph.clone();
    let mut mode = InputMode::Normal;
    let mut right_pane = RightPane::EntityDetails;

    let mut search_query = String::new();
    let mut ask_buf = String::new();
    let mut ingest_buf = String::new();
    let mut endpoint_buf = String::new();

    let mut ai_enabled = false;
    let mut ai_endpoint = std::env::var("KNOWLEDGE_MAPPER_AI_URL")
        .unwrap_or_else(|_| "http://localhost:8080/v1/chat/completions".to_string());
    let ai_model =
        std::env::var("KNOWLEDGE_MAPPER_AI_MODEL").unwrap_or_else(|_| "default".to_string());

    let mut last_question: Option<String> = None;
    let mut last_trace: Option<QueryTrace> = None;
    let mut last_ai_answer: Option<Result<String, String>> = None;
    let mut ai_pending = false;
    let mut ai_rx: Option<Receiver<AiResult>> = None;

    let mut status = format!(
        "Loaded {} docs, {} entities, {} edges",
        graph.documents.len(),
        graph.nodes.len(),
        graph.edges.len()
    );

    let mut list_state = ListState::default();
    let mut indices = filtered_indices(graph, &search_query);
    if !indices.is_empty() {
        list_state.select(Some(0));
    }

    loop {
        if let Some(rx) = &ai_rx {
            if let Ok(res) = rx.try_recv() {
                ai_pending = false;
                if last_question.as_deref() == Some(res.question.as_str()) {
                    match &res.response {
                        Ok(_) => status = "GraphRAG + Local AI synthesis complete".to_string(),
                        Err(e) => {
                            status = format!("AI offline ({e}) — showing deterministic GraphRAG")
                        }
                    }
                    last_ai_answer = Some(res.response);
                }
                ai_rx = None;
            }
        }

        terminal.draw(|f| {
            let root = Layout::default()
                .direction(Direction::Vertical)
                .constraints([Constraint::Min(3), Constraint::Length(3)])
                .split(f.area());

            let panes = Layout::default()
                .direction(Direction::Horizontal)
                .constraints([Constraint::Percentage(34), Constraint::Percentage(66)])
                .split(root[0]);

            let items: Vec<ListItem> = if indices.is_empty() {
                vec![ListItem::new(
                    "No matching entities ([i] ingest, [/] search, [a] ask)",
                )]
            } else {
                indices
                    .iter()
                    .take(200)
                    .map(|&idx| {
                        let n = &graph.nodes[idx];
                        let kind = n.kind.as_deref().unwrap_or("Entity");
                        ListItem::new(format!("{} [{}]", n.label, kind))
                    })
                    .collect()
            };

            let list = List::new(items)
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .title(format!(" Entities ({}/{}) ", indices.len(), graph.nodes.len())),
                )
                .highlight_style(
                    Style::default()
                        .fg(Color::Black)
                        .bg(Color::Cyan)
                        .add_modifier(Modifier::BOLD),
                );
            f.render_stateful_widget(list, panes[0], &mut list_state);

            let mut detail_lines: Vec<Line> = Vec::new();
            let pane_title = match right_pane {
                RightPane::EntityDetails => " Entity Details & Verified Context [Tab: GraphRAG] ",
                RightPane::GraphRagTrace => " GraphRAG Query & Trace [Tab: Entity Details] ",
            };

            match right_pane {
                RightPane::EntityDetails => {
                    if let Some(sel) = list_state.selected().and_then(|s| indices.get(s)).copied() {
                        let node = &graph.nodes[sel];
                        detail_lines.push(Line::from(vec![
                            Span::styled(
                                &node.label,
                                Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD),
                            ),
                            Span::raw(format!("  ({})", node.kind.as_deref().unwrap_or("Entity"))),
                        ]));
                        detail_lines.push(Line::from(""));

                        let rels: Vec<_> = graph.incident_edges(&node.id).into_iter().take(8).collect();
                        if !rels.is_empty() {
                            detail_lines.push(Line::from(Span::styled(
                                "Relations:",
                                Style::default()
                                    .fg(Color::Yellow)
                                    .add_modifier(Modifier::BOLD),
                            )));
                            for e in rels {
                                detail_lines.push(Line::from(format!(
                                    "  {} --[{}]--> {}",
                                    e.from, e.relation, e.to
                                )));
                            }
                            detail_lines.push(Line::from(""));
                        }

                        detail_lines.push(Line::from(Span::styled(
                            "Source Context (2-line window):",
                            Style::default()
                                .fg(Color::Green)
                                .add_modifier(Modifier::BOLD),
                        )));
                        for span in node.attributions.iter().take(4) {
                            let title = graph
                                .documents
                                .get(&span.doc_id)
                                .map_or(span.doc_id.as_str(), |d| d.title.as_str());
                            match resolve_span(graph, span, 2) {
                                Ok(r) => {
                                    detail_lines.push(Line::from(Span::styled(
                                        format!("  [{title} : line {}]", r.line),
                                        Style::default().fg(Color::DarkGray),
                                    )));
                                    for l in format!("{}{}{}", r.before, r.matched, r.after).lines() {
                                        detail_lines.push(Line::from(format!("    {l}")));
                                    }
                                }
                                Err(e) => {
                                    detail_lines.push(Line::from(format!(
                                        "  [{title}] span error: {:?} ({})",
                                        e, span.excerpt
                                    )));
                                }
                            }
                        }
                    } else {
                        detail_lines.push(Line::from(
                            "Select an entity on the left, press [a] to ask GraphRAG, [/] to search, or [i] to ingest.",
                        ));
                    }
                }
                RightPane::GraphRagTrace => {
                    if let Some(q) = &last_question {
                        detail_lines.push(Line::from(vec![
                            Span::styled(
                                "Question: ",
                                Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD),
                            ),
                            Span::raw(q),
                        ]));
                        detail_lines.push(Line::from(""));
                    }

                    if ai_pending {
                        detail_lines.push(Line::from(Span::styled(
                            "Local AI: Synthesizing grounded answer...",
                            Style::default()
                                .fg(Color::Magenta)
                                .add_modifier(Modifier::BOLD),
                        )));
                        detail_lines.push(Line::from(""));
                    } else if let Some(ai_res) = &last_ai_answer {
                        match ai_res {
                            Ok(ans) => {
                                detail_lines.push(Line::from(Span::styled(
                                    "Local AI Answer (GraphRAG-grounded):",
                                    Style::default()
                                        .fg(Color::Magenta)
                                        .add_modifier(Modifier::BOLD),
                                )));
                                for l in ans.lines() {
                                    detail_lines.push(Line::from(format!("  {l}")));
                                }
                                detail_lines.push(Line::from(""));
                            }
                            Err(err) => {
                                detail_lines.push(Line::from(Span::styled(
                                    format!("Local AI skipped ({err})"),
                                    Style::default().fg(Color::DarkGray),
                                )));
                                detail_lines.push(Line::from(""));
                            }
                        }
                    }

                    if let Some(trace) = &last_trace {
                        detail_lines.push(Line::from(Span::styled(
                            "Deterministic Graph Answer (Offline):",
                            Style::default()
                                .fg(Color::Cyan)
                                .add_modifier(Modifier::BOLD),
                        )));
                        for l in trace.answer.lines() {
                            detail_lines.push(Line::from(format!("  {l}")));
                        }
                        detail_lines.push(Line::from(""));

                        if !trace.matched_triples.is_empty() {
                            detail_lines.push(Line::from(Span::styled(
                                "Matched Graph Triples:",
                                Style::default()
                                    .fg(Color::Yellow)
                                    .add_modifier(Modifier::BOLD),
                            )));
                            for t in trace.matched_triples.iter().take(8) {
                                detail_lines.push(Line::from(format!(
                                    "  {} --[{}]--> {}",
                                    t.source, t.relation, t.target
                                )));
                            }
                            detail_lines.push(Line::from(""));
                        }

                        if !trace.trace_path.is_empty() {
                            detail_lines.push(Line::from(Span::styled(
                                "Verified Source Evidence:",
                                Style::default()
                                    .fg(Color::Green)
                                    .add_modifier(Modifier::BOLD),
                            )));
                            let mut unverified = 0;
                            for sp in trace.trace_path.iter().take(4) {
                                let title = graph
                                    .documents
                                    .get(&sp.doc_id)
                                    .map_or(sp.doc_id.as_str(), |d| d.title.as_str());
                                match resolve_span(graph, sp, 1) {
                                    Ok(r) => {
                                        detail_lines.push(Line::from(Span::styled(
                                            format!("  [{title} : line {}]", r.line),
                                            Style::default().fg(Color::DarkGray),
                                        )));
                                        for l in format!("{}{}{}", r.before, r.matched, r.after).lines() {
                                            detail_lines.push(Line::from(format!("    {l}")));
                                        }
                                    }
                                    Err(_) => unverified += 1,
                                }
                            }
                            if unverified > 0 {
                                detail_lines.push(Line::from(format!("  {}", left_out(unverified))));
                            }
                        }
                    } else {
                        detail_lines.push(Line::from(
                            "Press [a] or [?] to ask a question using offline GraphRAG (and optional local AI via [t]).",
                        ));
                    }
                }
            }

            let detail = Paragraph::new(detail_lines)
                .block(Block::default().borders(Borders::ALL).title(pane_title))
                .wrap(Wrap { trim: false });
            f.render_widget(detail, panes[1]);

            let ai_badge = if ai_enabled { "AI:ON" } else { "AI:OFF" };
            let bar_text = match mode {
                InputMode::Normal => format!(
                    " {}  |  [a] Ask  [t] {}  [e] Endpoint  [/] Search  [i] Ingest  [Tab] Pane  [q] Quit ",
                    status, ai_badge
                ),
                InputMode::Search => {
                    format!(" Search entities: {}_  (Enter/Esc to finish) ", search_query)
                }
                InputMode::Ask => format!(
                    " Ask GraphRAG ({}): {}_  (Enter to run, Esc to cancel) ",
                    ai_badge, ask_buf
                ),
                InputMode::Ingest => format!(
                    " Ingest .txt/.md path: {}_  (Enter to ingest, Esc to cancel) ",
                    ingest_buf
                ),
                InputMode::Endpoint => format!(
                    " Local AI /v1/chat/completions URL: {}_  (Enter to save, Esc to cancel) ",
                    endpoint_buf
                ),
            };
            let bar = Paragraph::new(bar_text)
                .block(Block::default().borders(Borders::ALL).title(" Controls "));
            f.render_widget(bar, root[1]);
        })?;

        if event::poll(Duration::from_millis(120))? {
            if let Event::Key(key) = event::read()? {
                if key.kind != KeyEventKind::Press {
                    continue;
                }
                match mode {
                    InputMode::Normal => match key.code {
                        KeyCode::Char('q') => break,
                        KeyCode::Tab => {
                            right_pane = match right_pane {
                                RightPane::EntityDetails => RightPane::GraphRagTrace,
                                RightPane::GraphRagTrace => RightPane::EntityDetails,
                            };
                        }
                        KeyCode::Char('/') => mode = InputMode::Search,
                        KeyCode::Char('a') | KeyCode::Char('?') => {
                            ask_buf.clear();
                            mode = InputMode::Ask;
                        }
                        KeyCode::Char('t') => {
                            ai_enabled = !ai_enabled;
                            status = if ai_enabled {
                                format!("Local AI enabled ({})", ai_endpoint)
                            } else {
                                "Local AI disabled (pure offline GraphRAG)".to_string()
                            };
                        }
                        KeyCode::Char('e') => {
                            endpoint_buf = ai_endpoint.clone();
                            mode = InputMode::Endpoint;
                        }
                        KeyCode::Char('i') => {
                            ingest_buf.clear();
                            mode = InputMode::Ingest;
                        }
                        KeyCode::Down | KeyCode::Char('j') => {
                            if !indices.is_empty() {
                                let next = list_state
                                    .selected()
                                    .map_or(0, |i| (i + 1).min(indices.len() - 1));
                                list_state.select(Some(next));
                                right_pane = RightPane::EntityDetails;
                            }
                        }
                        KeyCode::Up | KeyCode::Char('k') if !indices.is_empty() => {
                            let prev = list_state.selected().map_or(0, |i| i.saturating_sub(1));
                            list_state.select(Some(prev));
                            right_pane = RightPane::EntityDetails;
                        }
                        _ => {}
                    },
                    InputMode::Search => match key.code {
                        KeyCode::Esc | KeyCode::Enter => mode = InputMode::Normal,
                        KeyCode::Backspace => {
                            search_query.pop();
                            indices = filtered_indices(graph, &search_query);
                            list_state.select(if indices.is_empty() { None } else { Some(0) });
                        }
                        KeyCode::Char(c) => {
                            search_query.push(c);
                            indices = filtered_indices(graph, &search_query);
                            list_state.select(if indices.is_empty() { None } else { Some(0) });
                        }
                        _ => {}
                    },
                    InputMode::Ask => match key.code {
                        KeyCode::Esc => mode = InputMode::Normal,
                        KeyCode::Backspace => {
                            ask_buf.pop();
                        }
                        KeyCode::Char(c) => ask_buf.push(c),
                        KeyCode::Enter => {
                            let q = ask_buf.trim().to_string();
                            mode = InputMode::Normal;
                            if q.is_empty() {
                                continue;
                            }
                            right_pane = RightPane::GraphRagTrace;
                            last_question = Some(q.clone());
                            last_ai_answer = None;
                            ai_pending = false;
                            ai_rx = None;

                            match query_knowledge_graph(graph, &q) {
                                Ok(trace) => {
                                    status = format!(
                                        "GraphRAG: {} triples, {} spans",
                                        trace.matched_triples.len(),
                                        trace.trace_path.len()
                                    );
                                    if ai_enabled {
                                        let ctx = build_graphrag_context(graph, &trace);
                                        let ep = ai_endpoint.clone();
                                        let mdl = ai_model.clone();
                                        let q_clone = q.clone();
                                        let (tx, rx) = mpsc::channel();
                                        ai_rx = Some(rx);
                                        ai_pending = true;
                                        status = format!(
                                            "GraphRAG ready — querying local AI ({})...",
                                            ep
                                        );
                                        thread::spawn(move || {
                                            let response =
                                                call_local_ai_chat(&ep, &mdl, &q_clone, &ctx);
                                            let _ = tx.send(AiResult {
                                                question: q_clone,
                                                response,
                                            });
                                        });
                                    }
                                    last_trace = Some(trace);
                                }
                                Err(e) => {
                                    last_trace = None;
                                    status = format!("GraphRAG: {}", e);
                                }
                            }
                        }
                        _ => {}
                    },
                    InputMode::Endpoint => match key.code {
                        KeyCode::Esc => mode = InputMode::Normal,
                        KeyCode::Backspace => {
                            endpoint_buf.pop();
                        }
                        KeyCode::Char(c) => endpoint_buf.push(c),
                        KeyCode::Enter => {
                            let trimmed = endpoint_buf.trim();
                            if !trimmed.is_empty() {
                                ai_endpoint = trimmed.to_string();
                                status = format!("Local AI endpoint set to {}", ai_endpoint);
                            }
                            mode = InputMode::Normal;
                        }
                        _ => {}
                    },
                    InputMode::Ingest => match key.code {
                        KeyCode::Esc => mode = InputMode::Normal,
                        KeyCode::Backspace => {
                            ingest_buf.pop();
                        }
                        KeyCode::Char(c) => ingest_buf.push(c),
                        KeyCode::Enter => {
                            let p = Path::new(ingest_buf.trim());
                            if p.is_file() {
                                match std::fs::read_to_string(p) {
                                    Ok(raw) => {
                                        let content = normalize_text(&raw);
                                        let fname = p
                                            .file_name()
                                            .and_then(|s| s.to_str())
                                            .unwrap_or("doc")
                                            .to_string();
                                        let doc_id = format!("file-{}", fname);
                                        if graph
                                            .documents
                                            .get(&doc_id)
                                            .is_some_and(|d| d.content != content)
                                        {
                                            status = format!("'{fname}' is already loaded with different text. Rename the file to add it.");
                                            ingest_buf.clear();
                                            mode = InputMode::Normal;
                                            continue;
                                        }
                                        let mut merged =
                                            knowledge_mapper::graph::GraphData::default();
                                        for (range, base_line) in
                                            chunk_text_for_ingestion(&content, 3000)
                                        {
                                            let rep = extract_graph_data_diagnosed_at(
                                                &content[range.clone()],
                                                &doc_id,
                                                base_line,
                                                range.start,
                                            );
                                            merged.entities.extend(rep.graph_data.entities);
                                            merged
                                                .relationships
                                                .extend(rep.graph_data.relationships);
                                        }
                                        graph.upsert_document_data(
                                            doc_id,
                                            fname.clone(),
                                            content,
                                            merged,
                                        );
                                        let outcome = graph.save_over(graph_path, &mut saved);
                                        indices = filtered_indices(graph, &search_query);
                                        list_state.select(if indices.is_empty() {
                                            None
                                        } else {
                                            Some(0)
                                        });
                                        status = match outcome {
                                            Ok(()) => format!(
                                                "Ingested {} ({} entities)",
                                                fname,
                                                graph.nodes.len()
                                            ),
                                            Err(e) => format!("Not saved: {}", e),
                                        };
                                    }
                                    Err(e) => status = format!("Read error: {}", e),
                                }
                            } else {
                                status = format!("File not found: {}", ingest_buf.trim());
                            }
                            mode = InputMode::Normal;
                        }
                        _ => {}
                    },
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_that_fails_its_check_is_not_called_verified() {
        let text = "Alice Johnson works at Acme Corp.";
        let data = knowledge_mapper::extract_graph_data_diagnosed(text, "d", 1).graph_data;
        let mut graph = Graph::new();
        graph.upsert_document_data("d", "d", text, data);
        let trace = query_knowledge_graph(&graph, "Alice Johnson").unwrap();
        assert!(!build_graphrag_context(&graph, &trace).contains("left out"));

        graph.documents.get_mut("d").unwrap().content = "Something else entirely, now.".into();
        let context = build_graphrag_context(&graph, &trace);
        let evidence = context.split("Verified Source Evidence:").nth(1).unwrap();
        assert!(!evidence.contains("Acme"), "{evidence}");
        assert!(evidence.contains("left out"), "{evidence}");
    }
}
