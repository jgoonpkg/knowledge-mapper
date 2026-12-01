use std::io;
use std::path::Path;
use std::time::Duration;

use crossterm::event::{self, Event, KeyCode, KeyEventKind};
use crossterm::execute;
use crossterm::terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, List, ListItem, ListState, Paragraph, Wrap};
use ratatui::Terminal;

use knowledge_mapper::graph::{normalize_text, resolve_span, Graph};
use knowledge_mapper::parser::{chunk_text_for_ingestion, extract_graph_data_diagnosed_at};

#[derive(PartialEq, Eq)]
enum InputMode {
    Normal,
    Search,
    Ingest,
}

pub fn run_tui() -> Result<(), Box<dyn std::error::Error>> {
    let path = Graph::default_storage_path();
    let mut graph = Graph::load_from_file(&path).unwrap_or_else(|_| Graph::new());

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
            let hay = format!("{} {} {}", n.label, n.aliases.join(" "), n.kind.as_deref().unwrap_or("")).to_lowercase();
            let hits = terms.iter().filter(|t| hay.contains(**t)).count();
            if hits > 0 { Some((hits, i)) } else { None }
        })
        .collect();
    scored.sort_by(|a, b| b.0.cmp(&a.0));
    scored.into_iter().map(|(_, i)| i).collect()
}

fn tui_loop(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    graph: &mut Graph,
    graph_path: &Path,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut mode = InputMode::Normal;
    let mut query = String::new();
    let mut ingest_buf = String::new();
    let mut status = format!("Loaded {} docs, {} entities, {} edges", graph.documents.len(), graph.nodes.len(), graph.edges.len());
    let mut list_state = ListState::default();
    let mut indices = filtered_indices(graph, &query);
    if !indices.is_empty() {
        list_state.select(Some(0));
    }

    loop {
        terminal.draw(|f| {
            let root = Layout::default()
                .direction(Direction::Vertical)
                .constraints([Constraint::Min(3), Constraint::Length(3)])
                .split(f.area());

            let panes = Layout::default()
                .direction(Direction::Horizontal)
                .constraints([Constraint::Percentage(36), Constraint::Percentage(64)])
                .split(root[0]);

            let items: Vec<ListItem> = if indices.is_empty() {
                vec![ListItem::new("No matching entities (press i to ingest, / to search)")]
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
                .block(Block::default().borders(Borders::ALL).title(format!(" Entities ({}/{}) ", indices.len(), graph.nodes.len())))
                .highlight_style(Style::default().fg(Color::Black).bg(Color::Cyan).add_modifier(Modifier::BOLD));
            f.render_stateful_widget(list, panes[0], &mut list_state);

            let mut detail_lines: Vec<Line> = Vec::new();
            if let Some(sel) = list_state.selected().and_then(|s| indices.get(s)).copied() {
                let node = &graph.nodes[sel];
                detail_lines.push(Line::from(vec![
                    Span::styled(&node.label, Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)),
                    Span::raw(format!("  ({})", node.kind.as_deref().unwrap_or("Entity"))),
                ]));
                detail_lines.push(Line::from(""));

                let rels: Vec<_> = graph.incident_edges(&node.id).into_iter().take(8).collect();
                if !rels.is_empty() {
                    detail_lines.push(Line::from(Span::styled("Relations:", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD))));
                    for e in rels {
                        detail_lines.push(Line::from(format!("  {} --[{}]--> {}", e.from, e.relation, e.to)));
                    }
                    detail_lines.push(Line::from(""));
                }

                detail_lines.push(Line::from(Span::styled("Source Context (2-line window):", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD))));
                for span in node.attributions.iter().take(4) {
                    let title = graph.documents.get(&span.doc_id).map_or(span.doc_id.as_str(), |d| d.title.as_str());
                    match resolve_span(graph, span, 2) {
                        Ok(r) => {
                            detail_lines.push(Line::from(Span::styled(format!("  [{title} : line {}]", r.line), Style::default().fg(Color::DarkGray))));
                            for l in format!("{}{}{}", r.before, r.matched, r.after).lines() {
                                detail_lines.push(Line::from(format!("    {l}")));
                            }
                        }
                        Err(e) => {
                            detail_lines.push(Line::from(format!("  [{title}] span error: {:?} ({})", e, span.excerpt)));
                        }
                    }
                }
            } else {
                detail_lines.push(Line::from("Select an entity on the left, or press / to search or i to ingest a .txt/.md file."));
            }

            let detail = Paragraph::new(detail_lines)
                .block(Block::default().borders(Borders::ALL).title(" Details & Verified Context "))
                .wrap(Wrap { trim: false });
            f.render_widget(detail, panes[1]);

            let bar_text = match mode {
                InputMode::Normal => format!(" {}  |  [/] Search  [i] Ingest file  [j/k] Move  [q] Quit ", status),
                InputMode::Search => format!(" Search: {}_  (Enter to apply, Esc to cancel) ", query),
                InputMode::Ingest => format!(" Ingest .txt/.md path: {}_  (Enter to ingest, Esc to cancel) ", ingest_buf),
            };
            let bar = Paragraph::new(bar_text)
                .block(Block::default().borders(Borders::ALL).title(" Controls "));
            f.render_widget(bar, root[1]);
        })?;

        if event::poll(Duration::from_millis(200))? {
            if let Event::Key(key) = event::read()? {
                if key.kind != KeyEventKind::Press {
                    continue;
                }
                match mode {
                    InputMode::Normal => match key.code {
                        KeyCode::Char('q') => break,
                        KeyCode::Char('/') => mode = InputMode::Search,
                        KeyCode::Char('i') => {
                            ingest_buf.clear();
                            mode = InputMode::Ingest;
                        }
                        KeyCode::Down | KeyCode::Char('j') => {
                            if !indices.is_empty() {
                                let next = list_state.selected().map_or(0, |i| (i + 1).min(indices.len() - 1));
                                list_state.select(Some(next));
                            }
                        }
                        KeyCode::Up | KeyCode::Char('k') => {
                            if !indices.is_empty() {
                                let prev = list_state.selected().map_or(0, |i| i.saturating_sub(1));
                                list_state.select(Some(prev));
                            }
                        }
                        _ => {}
                    },
                    InputMode::Search => match key.code {
                        KeyCode::Esc | KeyCode::Enter => mode = InputMode::Normal,
                        KeyCode::Backspace => {
                            query.pop();
                            indices = filtered_indices(graph, &query);
                            list_state.select(if indices.is_empty() { None } else { Some(0) });
                        }
                        KeyCode::Char(c) => {
                            query.push(c);
                            indices = filtered_indices(graph, &query);
                            list_state.select(if indices.is_empty() { None } else { Some(0) });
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
                                        let fname = p.file_name().and_then(|s| s.to_str()).unwrap_or("doc").to_string();
                                        let doc_id = format!("file-{}", fname);
                                        let mut merged = knowledge_mapper::graph::GraphData::default();
                                        for (range, base_line) in chunk_text_for_ingestion(&content, 3000) {
                                            let rep = extract_graph_data_diagnosed_at(&content[range.clone()], &doc_id, base_line, range.start);
                                            merged.entities.extend(rep.graph_data.entities);
                                            merged.relationships.extend(rep.graph_data.relationships);
                                        }
                                        graph.upsert_document_data(doc_id, fname.clone(), content, merged);
                                        let _ = graph.save_to_file(graph_path);
                                        indices = filtered_indices(graph, &query);
                                        list_state.select(if indices.is_empty() { None } else { Some(0) });
                                        status = format!("Ingested {} ({} entities)", fname, graph.nodes.len());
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
