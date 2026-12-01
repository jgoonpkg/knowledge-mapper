mod tui;
use eframe::egui;
use knowledge_mapper::{
    chunk_text_for_ingestion, dehyphenate_text, extract_with_config, normalize_id, shift_report, query_knowledge_graph, shutdown_sidecar,
    search_graph, test_mlx_model, test_ollama_endpoint, ExtractionReport, ExtractorBackend,
    ExtractorConfig, Graph, Node, QueryTrace, SourceSpan,
};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::Arc;
use std::thread;

#[derive(Clone, Copy, PartialEq, Eq)]
enum RightTab {
    GraphView,
    IngestSource,
    QueryTrace,
    RawJson,
    Settings,
}

#[derive(Clone, PartialEq, Eq)]
enum SelectedGraphItem {
    Node(String),
    Edge {
        from: String,
        relation: String,
        to: String,
    },
}

struct GraphCanvasState {
    positions: HashMap<String, egui::Pos2>,
    pan: egui::Vec2,
    zoom: f32,
    dragging_node: Option<String>,
}

impl Default for GraphCanvasState {
    fn default() -> Self {
        Self {
            positions: HashMap::new(),
            pan: egui::Vec2::ZERO,
            zoom: 1.0,
            dragging_node: None,
        }
    }
}

enum AsyncWorkerMessage {
    ExtractionProgress {
        current_chunk: usize,
        total_chunks: usize,
    },
    ExtractionDone {
        doc_id: String,
        title: String,
        text: String,
        report: ExtractionReport,
    },
    ExtractionCancelled,
    OllamaConnectionTestDone {
        result: Result<Vec<String>, String>,
    },
    MlxTestDone {
        result: Result<String, String>,
    },
}

struct KnowledgeMapperApp {
    doc_title: String,
    ingest_text: String,
    query_text: String,
    search_filter: String,
    type_filter: Option<String>,
    rename_buf: String,
    merge_target_id: String,
    extractor_config: ExtractorConfig,
    workspace_name: String,
    save_path: String,
    graph: Graph,
    undo_stack: Vec<Graph>,
    active_doc_id: Option<String>,
    selected_span: Option<SourceSpan>,
    last_query_response: Option<QueryTrace>,
    selected_item: Option<SelectedGraphItem>,
    right_tab: RightTab,
    canvas: GraphCanvasState,
    focus_query_next_frame: bool,
    status_message: String,
    // Async worker state
    is_extracting: bool,
    extraction_progress: Option<(usize, usize)>,
    cancel_flag: Arc<AtomicBool>,
    is_testing_ollama: bool,
    ollama_test_result: Option<Result<Vec<String>, String>>,
    is_testing_mlx: bool,
    mlx_test_result: Option<Result<String, String>>,
    tx: Sender<AsyncWorkerMessage>,
    rx: Receiver<AsyncWorkerMessage>,
}

impl Default for KnowledgeMapperApp {
    fn default() -> Self {
        let (tx, rx) = channel();
        let default_path = Graph::default_storage_path();
        let save_path = default_path.to_string_lossy().to_string();

        let mut app = Self {
            doc_title: String::new(),
            ingest_text: String::new(),
            query_text: String::new(),
            search_filter: String::new(),
            type_filter: None,
            rename_buf: String::new(),
            merge_target_id: String::new(),
            extractor_config: ExtractorConfig::default(),
            workspace_name: "default".to_string(),
            save_path: save_path.clone(),
            graph: Graph::new(),
            undo_stack: Vec::new(),
            active_doc_id: None,
            selected_span: None,
            last_query_response: None,
            selected_item: None,
            right_tab: RightTab::IngestSource,
            canvas: GraphCanvasState::default(),
            focus_query_next_frame: false,
            status_message: "Ready. Paste text or drop documents to build your knowledge graph.".to_string(),
            is_extracting: false,
            extraction_progress: None,
            cancel_flag: Arc::new(AtomicBool::new(false)),
            is_testing_ollama: false,
            ollama_test_result: None,
            is_testing_mlx: false,
            mlx_test_result: None,
            tx,
            rx,
        };

        if default_path.exists() {
            match Graph::load_from_file(&default_path) {
                Ok(loaded) => {
                    app.graph = loaded;
                    app.active_doc_id = app.graph.documents.keys().next().cloned();
                    if !app.graph.nodes.is_empty() {
                        app.right_tab = RightTab::GraphView;
                    }
                    app.sync_canvas_layout();
                    app.status_message = format!(
                        "Restored persistent store ({} docs, {} entities, {} edges).",
                        app.graph.documents.len(),
                        app.graph.nodes.len(),
                        app.graph.edges.len()
                    );
                    return app;
                }
                Err(e) => {
                    app.status_message = format!("Notice: Could not load store ({}); starting fresh.", e);
                }
            }
        }

        app
    }
}

impl KnowledgeMapperApp {
    fn push_undo(&mut self) {
        if self.undo_stack.len() >= 20 {
            self.undo_stack.remove(0);
        }
        self.undo_stack.push(self.graph.clone());
    }

    fn undo(&mut self) {
        if let Some(prev) = self.undo_stack.pop() {
            self.graph = prev;
            self.active_doc_id = self.graph.documents.keys().next().cloned();
            self.selected_span = None;
            self.selected_item = None;
            self.sync_canvas_layout();
            self.auto_save();
            self.status_message = "Undid last graph change.".to_string();
        }
    }

    fn switch_workspace(&mut self, name: &str) {
        let path = Graph::workspace_path(name);
        self.workspace_name = name.to_string();
        self.save_path = path.to_string_lossy().to_string();
        self.undo_stack.clear();
        if path.exists() {
            match Graph::load_from_file(&path) {
                Ok(loaded) => {
                    self.graph = loaded;
                    self.active_doc_id = self.graph.documents.keys().next().cloned();
                    self.selected_span = None;
                    self.last_query_response = None;
                    self.selected_item = None;
                    self.canvas.positions.clear();
                    self.sync_canvas_layout();
                    self.status_message = format!("Switched to workspace '{}'.", name);
                }
                Err(e) => {
                    self.status_message = format!("Failed to load workspace '{}': {}", name, e);
                }
            }
        } else {
            self.graph = Graph::new();
            self.active_doc_id = None;
            self.selected_span = None;
            self.last_query_response = None;
            self.selected_item = None;
            self.canvas.positions.clear();
            self.auto_save();
            self.status_message = format!("Created workspace '{}'.", name);
        }
    }

    fn handle_dropped_files(&mut self, ctx: &egui::Context) {
        let dropped = ctx.input(|i| i.raw.dropped_files.clone());
        if dropped.is_empty() {
            return;
        }
        for file in dropped {
            let Some(path) = file.path else { continue };
            let ext = path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if ext == "json" {
                match Graph::load_from_file(&path) {
                    Ok(loaded) => {
                        self.push_undo();
                        self.graph = loaded;
                        self.active_doc_id = self.graph.documents.keys().next().cloned();
                        self.canvas.positions.clear();
                        self.sync_canvas_layout();
                        self.auto_save();
                        self.status_message = format!("Loaded graph from '{}'.", path.display());
                    }
                    Err(e) => {
                        self.status_message = format!("Failed to load '{}': {}", path.display(), e);
                    }
                }
            } else if ext == "safetensors" || path.is_dir() {
                // User dropped a model.safetensors or an entire MLX model directory!
                let model_str = path.to_string_lossy().to_string();
                self.extractor_config.mlx_model_path = model_str.clone();
                self.extractor_config.backend = ExtractorBackend::PureMlx;
                self.mlx_test_result = None;
                self.auto_save();
                self.status_message = format!(
                    "Loaded Apple Silicon MLX Model: '{}'. Active backend switched to Pure MLX.",
                    path.file_name().and_then(|f| f.to_str()).unwrap_or(&model_str)
                );
            } else if matches!(ext.as_str(), "txt" | "md" | "markdown" | "log") {
                match std::fs::read_to_string(&path) {
                    Ok(content) => {
                        let title = path
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .unwrap_or("Imported File")
                            .to_string();
                        self.doc_title = title;
                        self.ingest_text = content;
                        self.ingest_current_document();
                    }
                    Err(e) => {
                        self.status_message = format!("Failed to read '{}': {}", path.display(), e);
                    }
                }
            } else if matches!(ext.as_str(), "docx" | "rtf" | "doc" | "html") {
                if let Ok(out) = std::process::Command::new("textutil")
                    .args(["-convert", "txt", "-stdout"])
                    .arg(&path)
                    .output()
                {
                    if out.status.success() {
                        let content = String::from_utf8_lossy(&out.stdout).to_string();
                        let title = path
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .unwrap_or("Imported Document")
                            .to_string();
                        self.doc_title = title;
                        self.ingest_text = content;
                        self.ingest_current_document();
                    }
                }
            } else if ext == "pdf" {
                if let Ok(bytes) = std::fs::read(&path) {
                    let content = extract_pdf_text_lossy(&bytes);
                    if !content.trim().is_empty() {
                        let title = path
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .unwrap_or("Imported PDF")
                            .to_string();
                        self.doc_title = title;
                        self.ingest_text = content;
                        self.ingest_current_document();
                    } else {
                        self.status_message = format!(
                            "Could not extract plain text from '{}'.",
                            path.display()
                        );
                    }
                }
            }
        }
    }

    fn handle_shortcuts(&mut self, ctx: &egui::Context) {
        ctx.input(|i| {
            let cmd = i.modifiers.command;
            if cmd && i.key_pressed(egui::Key::K) {
                self.focus_query_next_frame = true;
            }
            if cmd && i.key_pressed(egui::Key::S) {
                let _ = self.graph.save_to_file(&self.save_path);
                self.status_message = format!("Saved to '{}'.", self.save_path);
            }
            if cmd && i.key_pressed(egui::Key::N) {
                self.doc_title = format!("Document {}", self.graph.documents.len() + 1);
                self.ingest_text.clear();
            }
            if cmd && i.key_pressed(egui::Key::Num1) {
                self.right_tab = RightTab::GraphView;
            }
            if cmd && i.key_pressed(egui::Key::Num2) {
                self.right_tab = RightTab::IngestSource;
            }
            if cmd && i.key_pressed(egui::Key::Num3) {
                self.right_tab = RightTab::QueryTrace;
            }
            if cmd && i.key_pressed(egui::Key::Num4) {
                self.right_tab = RightTab::RawJson;
            }
        });
    }

    fn zoom_to_fit(&mut self, rect_size: egui::Vec2) {
        if self.canvas.positions.is_empty() {
            self.canvas.pan = egui::Vec2::ZERO;
            self.canvas.zoom = 1.0;
            return;
        }
        let mut min_x = f32::INFINITY;
        let mut max_x = f32::NEG_INFINITY;
        let mut min_y = f32::INFINITY;
        let mut max_y = f32::NEG_INFINITY;
        for pos in self.canvas.positions.values() {
            min_x = min_x.min(pos.x);
            max_x = max_x.max(pos.x);
            min_y = min_y.min(pos.y);
            max_y = max_y.max(pos.y);
        }
        let span_x = (max_x - min_x).max(80.0) + 120.0;
        let span_y = (max_y - min_y).max(80.0) + 120.0;
        let zx = rect_size.x / span_x;
        let zy = rect_size.y / span_y;
        self.canvas.zoom = zx.min(zy).clamp(0.4, 2.0);
        let center_world = egui::vec2((min_x + max_x) * 0.5, (min_y + max_y) * 0.5);
        self.canvas.pan = -center_world * self.canvas.zoom;
    }

    fn auto_save(&mut self) {
        if let Err(e) = self.graph.save_to_file(&self.save_path) {
            self.status_message = format!("Auto-save warning: {}", e);
        }
    }

    #[allow(dead_code)]
    fn load_sample_corpus(&mut self) {
        // Reserved for future onboarding flow
        self.right_tab = RightTab::Settings;
        self.status_message = "Quick Start: Go to Settings â choose your extraction engine â drop a document to begin.".to_string();
    }

    fn process_async_messages(&mut self) {
        while let Ok(msg) = self.rx.try_recv() {
            match msg {
                AsyncWorkerMessage::ExtractionProgress { current_chunk, total_chunks } => {
                    self.extraction_progress = Some((current_chunk, total_chunks));
                    self.status_message = format!(
                        "Extracting chunk {} of {} ({}%)...",
                        current_chunk,
                        total_chunks,
                        (current_chunk * 100) / total_chunks.max(1)
                    );
                }
                AsyncWorkerMessage::ExtractionCancelled => {
                    self.is_extracting = false;
                    self.extraction_progress = None;
                    self.status_message = "Ingestion cancelled by user.".to_string();
                }
                AsyncWorkerMessage::ExtractionDone {
                    doc_id,
                    title,
                    text,
                    report,
                } => {
                    self.is_extracting = false;
                    self.extraction_progress = None;
                    self.push_undo();
                    let ent_count = report.graph_data.entities.len();
                    let rel_count = report.graph_data.relationships.len();

                    self.graph
                        .upsert_document_data(&doc_id, &title, &text, report.graph_data);
                    self.active_doc_id = Some(doc_id);
                    self.selected_span = None;
                    self.last_query_response = None;
                    self.sync_canvas_layout();
                    self.auto_save();

                    let warning_note = if report.warnings.is_empty() {
                        String::new()
                    } else {
                        format!(" [Note: {}]", report.warnings.join("; "))
                    };
                    self.status_message = format!(
                        "Ingested '{}' ({} sentences): {} entities, {} relationships (total {} nodes, {} edges).{}",
                        title,
                        report.sentence_count,
                        ent_count,
                        rel_count,
                        self.graph.nodes.len(),
                        self.graph.edges.len(),
                        warning_note
                    );
                }
                AsyncWorkerMessage::OllamaConnectionTestDone { result } => {
                    self.is_testing_ollama = false;
                    match &result {
                        Ok(models) => {
                            self.status_message = format!(
                                "Ollama connected! Found {} installed model(s).",
                                models.len()
                            );
                        }
                        Err(err) => {
                            self.status_message = format!("Ollama test error: {}", err);
                        }
                    }
                    self.ollama_test_result = Some(result);
                }
                AsyncWorkerMessage::MlxTestDone { result } => {
                    self.is_testing_mlx = false;
                    match &result {
                        Ok(msg) => {
                            self.status_message = format!("MLX Model Ready: {}", msg);
                        }
                        Err(err) => {
                            self.status_message = format!("MLX error: {}", err);
                        }
                    }
                    self.mlx_test_result = Some(result);
                }
            }
        }
    }

    fn test_ollama_async(&mut self) {
        if self.is_testing_ollama {
            return;
        }
        self.is_testing_ollama = true;
        self.ollama_test_result = None;
        self.status_message = "Testing connection to Ollama endpoint...".to_string();

        let endpoint = self.extractor_config.endpoint.clone();
        let tx = self.tx.clone();
        thread::spawn(move || {
            let res = test_ollama_endpoint(&endpoint);
            let _ = tx.send(AsyncWorkerMessage::OllamaConnectionTestDone { result: res });
        });
    }

    fn test_mlx_async(&mut self) {
        if self.is_testing_mlx {
            return;
        }
        if self.extractor_config.mlx_model_path.trim().is_empty() {
            self.status_message = "Please specify or drag in an MLX model path first.".to_string();
            return;
        }
        self.is_testing_mlx = true;
        self.mlx_test_result = None;
        self.status_message = "Loading MLX model on Apple Silicon Metal GPUâ¦ (first run may take 30â60 s to warm up)".to_string();

        let model_path = self.extractor_config.mlx_model_path.clone();
        let tx = self.tx.clone();
        thread::spawn(move || {
            let res = test_mlx_model(&model_path);
            let _ = tx.send(AsyncWorkerMessage::MlxTestDone { result: res });
        });
    }

    fn cancel_current_extraction(&mut self) {
        if self.is_extracting {
            self.cancel_flag.store(true, Ordering::SeqCst);
            self.is_extracting = false;
            self.extraction_progress = None;
            self.status_message = "Cancelling extraction...".to_string();
        }
    }

    fn ingest_current_document(&mut self) {
        let trimmed = self.ingest_text.trim();
        if trimmed.is_empty() {
            self.status_message = "Error: Ingestion text cannot be empty.".to_string();
            return;
        }

        if self.is_extracting {
            self.status_message = "Extraction already in progress. Please wait or click Cancel.".to_string();
            return;
        }

        let title = if self.doc_title.trim().is_empty() {
            format!("Document {}", self.graph.documents.len() + 1)
        } else {
            self.doc_title.trim().to_string()
        };

        let mut doc_id = normalize_id(&title);
        if doc_id.is_empty() {
            doc_id = format!("doc_{}", self.graph.documents.len() + 1);
        }

        self.cancel_flag.store(false, Ordering::SeqCst);
        let cancel_flag = self.cancel_flag.clone();
        self.is_extracting = true;
        self.extraction_progress = None;

        let config = self.extractor_config.clone();
        let text = self.ingest_text.clone();
        let tx = self.tx.clone();
        let doc_id_clone = doc_id.clone();
        let title_clone = title.clone();

        let backend = if config.backend == ExtractorBackend::Deterministic && config.use_ollama {
            ExtractorBackend::Ollama
        } else {
            config.backend
        };

        let clean_text = dehyphenate_text(&text);
        let chunks = chunk_text_for_ingestion(&clean_text, 3500);
        let total_chunks = chunks.len();

        match backend {
            ExtractorBackend::PureMlx => {
                let name = std::path::Path::new(&config.mlx_model_path)
                    .file_name()
                    .and_then(|f| f.to_str())
                    .unwrap_or("safetensors");
                if total_chunks > 1 {
                    self.status_message = format!(
                        "Starting MLX extraction across {} chunks on Metal...",
                        total_chunks
                    );
                } else {
                    self.status_message = format!(
                        "Extracting with native Apple Silicon MLX model '{}' on Metal...",
                        name
                    );
                }
            }
            ExtractorBackend::Ollama => {
                self.status_message = format!(
                    "Extracting with Ollama model '{}' ({} chunks)...",
                    config.model,
                    total_chunks
                );
            }
            ExtractorBackend::Deterministic => {
                self.status_message = format!(
                    "Extracting deterministically ({} chunks)...",
                    total_chunks
                );
            }
        }

        thread::spawn(move || {
            let mut combined_report = ExtractionReport {
                graph_data: knowledge_mapper::GraphData::default(),
                warnings: Vec::new(),
                sentence_count: 0,
                clause_count: 0,
            };

            for (idx, (chunk_str, base_line)) in chunks.into_iter().enumerate() {
                if cancel_flag.load(Ordering::SeqCst) {
                    let _ = tx.send(AsyncWorkerMessage::ExtractionCancelled);
                    return;
                }

                let _ = tx.send(AsyncWorkerMessage::ExtractionProgress {
                    current_chunk: idx + 1,
                    total_chunks,
                });

                let chunk_report = shift_report(extract_with_config(&clean_text[chunk_str.clone()], &doc_id_clone, base_line, &config), chunk_str.start);

                combined_report.sentence_count += chunk_report.sentence_count;
                combined_report.clause_count += chunk_report.clause_count;
                for w in chunk_report.warnings {
                    if !combined_report.warnings.contains(&w) {
                        combined_report.warnings.push(w);
                    }
                }

                for ent in chunk_report.graph_data.entities {
                    if !combined_report.graph_data.entities.iter().any(|e| e.name.eq_ignore_ascii_case(&ent.name)) {
                        combined_report.graph_data.entities.push(ent);
                    }
                }

                for rel in chunk_report.graph_data.relationships {
                    if !combined_report.graph_data.relationships.iter().any(|r| {
                        r.source.eq_ignore_ascii_case(&rel.source)
                            && r.target.eq_ignore_ascii_case(&rel.target)
                            && r.rel_type.eq_ignore_ascii_case(&rel.rel_type)
                    }) {
                        combined_report.graph_data.relationships.push(rel);
                    }
                }
            }

            if cancel_flag.load(Ordering::SeqCst) {
                let _ = tx.send(AsyncWorkerMessage::ExtractionCancelled);
                return;
            }

            let _ = tx.send(AsyncWorkerMessage::ExtractionDone {
                doc_id: doc_id_clone,
                title: title_clone,
                text,
                report: combined_report,
            });
        });
    }

    fn execute_query(&mut self) {
        if self.query_text.trim().is_empty() {
            self.status_message = "Error: Query cannot be empty.".to_string();
            return;
        }
        match query_knowledge_graph(&self.graph, &self.query_text) {
            Ok(trace) => {
                self.status_message = format!(
                    "Query executed: {} evidence spans across {} matched triples.",
                    trace.trace_path.len(),
                    trace.matched_triples.len()
                );
                if let Some(first) = trace.trace_path.first() {
                    self.focus_span(first.clone());
                }
                self.last_query_response = Some(trace);
                self.right_tab = RightTab::QueryTrace;
            }
            Err(e) => {
                self.status_message = format!("Query error: {}", e);
            }
        }
    }

    fn focus_span(&mut self, span: SourceSpan) {
        if !span.doc_id.is_empty() && self.graph.documents.contains_key(&span.doc_id) {
            self.active_doc_id = Some(span.doc_id.clone());
        }
        self.selected_span = Some(span);
    }

    fn sync_canvas_layout(&mut self) {
        let existing_ids: HashSet<String> = self.graph.nodes.iter().map(|n| n.id.clone()).collect();
        self.canvas
            .positions
            .retain(|id, _| existing_ids.contains(id));

        let total = self.graph.nodes.len().max(1);
        if total > 400 {
            // Fast grid placement for large graphs
            let cols = (total as f32).sqrt().ceil() as usize;
            for (idx, node) in self.graph.nodes.iter().enumerate() {
                self.canvas.positions.entry(node.id.clone()).or_insert_with(|| {
                    let r = idx / cols;
                    let c = idx % cols;
                    egui::pos2((c as f32) * 160.0 - 1000.0, (r as f32) * 80.0 - 600.0)
                });
            }
        } else {
            let radius = (110.0 + (total as f32) * 14.0).min(280.0);
            for (idx, node) in self.graph.nodes.iter().enumerate() {
                self.canvas.positions.entry(node.id.clone()).or_insert_with(|| {
                    let angle = (idx as f32) * std::f32::consts::TAU / (total as f32);
                    egui::pos2(angle.cos() * radius, angle.sin() * radius)
                });
            }
            self.relax_layout(30);
        }

        self.zoom_to_fit(egui::vec2(560.0, 320.0));
    }

    fn relax_layout(&mut self, iterations: usize) {
        let ids: Vec<String> = self.graph.nodes.iter().map(|n| n.id.clone()).collect();
        if ids.len() <= 1 {
            return;
        }
        // If graph is huge (> 400 nodes), force-directed relaxation O(N^2) will freeze the UI.
        // Cap the nodes relaxed or skip full pairwise repulsion for massive graphs.
        if ids.len() > 400 {
            return;
        }

        for _ in 0..iterations {
            let mut forces: HashMap<String, egui::Vec2> =
                ids.iter().map(|id| (id.clone(), egui::Vec2::ZERO)).collect();

            for i in 0..ids.len() {
                for j in (i + 1)..ids.len() {
                    let a = &ids[i];
                    let b = &ids[j];
                    let pa = self.canvas.positions[a];
                    let pb = self.canvas.positions[b];
                    let mut delta = pb - pa;
                    let dist_sq = delta.length_sq().max(25.0);
                    if delta.length_sq() < 0.01 {
                        delta = egui::vec2(1.0, 0.5);
                    }
                    let repulse = delta.normalized() * (14000.0 / dist_sq);
                    *forces.get_mut(a).unwrap() -= repulse;
                    *forces.get_mut(b).unwrap() += repulse;
                }
            }

            for edge in &self.graph.edges {
                if let (Some(&pa), Some(&pb)) = (
                    self.canvas.positions.get(&edge.from),
                    self.canvas.positions.get(&edge.to),
                ) {
                    let delta = pb - pa;
                    let dist = delta.length().max(1.0);
                    let target_len = 150.0;
                    let spring = delta.normalized() * ((dist - target_len) * 0.08);
                    if let Some(f) = forces.get_mut(&edge.from) {
                        *f += spring;
                    }
                    if let Some(f) = forces.get_mut(&edge.to) {
                        *f -= spring;
                    }
                }
            }

            for id in &ids {
                let p = self.canvas.positions[id];
                let gravity = -p.to_vec2() * 0.02;
                let mut step = forces[id] + gravity;
                if step.length() > 18.0 {
                    step = step.normalized() * 18.0;
                }
                if let Some(pos) = self.canvas.positions.get_mut(id) {
                    *pos += step;
                }
            }
        }
    }

    fn render_top_bar(&mut self, ctx: &egui::Context) {
        egui::TopBottomPanel::top("top_toolbar")
            .frame(
                egui::Frame::none()
                    .fill(egui::Color32::from_rgb(20, 23, 31))
                    .inner_margin(egui::Margin::symmetric(18.0, 10.0))
                    .stroke(egui::Stroke::new(
                        1.0_f32,
                        egui::Color32::from_rgba_unmultiplied(255, 255, 255, 20),
                    )),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        egui::RichText::new("Cognitive Mediator")
                            .size(18.0)
                            .strong()
                            .color(egui::Color32::WHITE),
                    );
                    pill_badge(
                        ui,
                        &format!(
                            "{} docs · {} entities · {} edges",
                            self.graph.documents.len(),
                            self.graph.nodes.len(),
                            self.graph.edges.len()
                        ),
                        egui::Color32::from_rgba_unmultiplied(10, 132, 255, 45),
                        egui::Color32::from_rgb(120, 190, 255),
                    );

                    let backend_badge = match self.extractor_config.backend {
                        ExtractorBackend::PureMlx => ("Apple MLX (Metal)", egui::Color32::from_rgb(163, 102, 232)),
                        ExtractorBackend::Ollama => ("Ollama LLM", egui::Color32::from_rgb(45, 190, 175)),
                        ExtractorBackend::Deterministic => ("Deterministic", egui::Color32::from_gray(160)),
                    };
                    pill_badge(
                        ui,
                        backend_badge.0,
                        backend_badge.1.gamma_multiply(0.25),
                        backend_badge.1,
                    );

                    if self.is_extracting {
                        pill_badge(
                            ui,
                            "Extracting (LLM/Local)...",
                            egui::Color32::from_rgba_unmultiplied(235, 179, 52, 50),
                            egui::Color32::from_rgb(255, 205, 90),
                        );
                    }

                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui
                            .add_enabled(!self.undo_stack.is_empty(), egui::Button::new("Undo"))
                            .clicked()
                        {
                            self.undo();
                        }
                        if ui.button("Clear").clicked() {
                            self.push_undo();
                            self.graph = Graph::new();
                            self.active_doc_id = None;
                            self.selected_span = None;
                            self.last_query_response = None;
                            self.selected_item = None;
                            self.canvas.positions.clear();
                            self.auto_save();
                            self.status_message = "Cleared knowledge graph.".to_string();
                        }
                        if ui.button("Quick Start").clicked() {
                            self.right_tab = RightTab::Settings;
                            self.status_message = "Quick Start: Select Settings → choose your extraction engine → drop a document to begin.".to_string();
                        }
                        let workspaces = Graph::list_workspaces();
                        let mut selected_ws = self.workspace_name.clone();
                        egui::ComboBox::from_id_salt("workspace_combo")
                            .selected_text(format!("Workspace: {}", self.workspace_name))
                            .show_ui(ui, |ui| {
                                for ws in workspaces {
                                    ui.selectable_value(&mut selected_ws, ws.clone(), ws);
                                }
                            });
                        if selected_ws != self.workspace_name {
                            self.switch_workspace(&selected_ws);
                        }
                    });
                });
            });
    }

    fn render_left_panel(&mut self, ui: &mut egui::Ui) {
        glass_card_frame().show(ui, |ui| {
            ui.label(
                egui::RichText::new("INGESTION")
                    .size(11.0)
                    .strong()
                    .color(egui::Color32::from_gray(150)),
            );
            ui.add_space(2.0);
            ui.horizontal(|ui| {
                ui.label("Title:");
                ui.add(
                    egui::TextEdit::singleline(&mut self.doc_title)
                        .desired_width(f32::INFINITY)
                        .hint_text("Document title"),
                );
            });
            ui.add_space(4.0);
            egui::ScrollArea::vertical()
                .id_salt("ingest_text_scroll")
                .max_height(280.0)
                .min_scrolled_height(100.0)
                .show(ui, |ui| {
                    ui.add(
                        egui::TextEdit::multiline(&mut self.ingest_text)
                            .desired_width(f32::INFINITY)
                            .desired_rows(8)
                            .hint_text("Paste unstructured text to extract entities & relationships..."),
                    );
                });
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                let btn_text = if self.is_extracting {
                    "Extracting in Background..."
                } else {
                    "Ingest & Merge"
                };
                let primary = egui::Button::new(
                    egui::RichText::new(btn_text)
                        .strong()
                        .color(egui::Color32::WHITE),
                )
                .fill(if self.is_extracting {
                    egui::Color32::from_rgb(50, 60, 80)
                } else {
                    egui::Color32::from_rgb(10, 132, 255)
                })
                .rounding(egui::Rounding::same(10.0));

                if ui.add_enabled(!self.is_extracting, primary).clicked() {
                    self.ingest_current_document();
                }
                if self.is_extracting {
                    let cancel_btn = egui::Button::new(
                        egui::RichText::new("✖ Cancel")
                            .color(egui::Color32::from_rgb(255, 120, 120))
                            .strong()
                    )
                    .rounding(egui::Rounding::same(8.0));
                    if ui.add(cancel_btn).clicked() {
                        self.cancel_current_extraction();
                    }
                }
                if ui.button("New Blank").clicked() {
                    self.doc_title = format!("Document {}", self.graph.documents.len() + 1);
                    self.ingest_text.clear();
                }

                if !self.is_extracting && !self.graph.documents.is_empty() {
                    let re_btn = egui::Button::new(
                        egui::RichText::new("⚡ Re-ingest with Apple MLX")
                            .color(egui::Color32::from_rgb(163, 114, 255))
                            .strong()
                    )
                    .rounding(egui::Rounding::same(8.0));
                    if ui.add(re_btn).on_hover_text("Wipes noisy heuristic triples and re-extracts the document cleanly with local Apple Silicon MLX GPU acceleration.").clicked() {
                        self.extractor_config.backend = ExtractorBackend::PureMlx;
                        if self.extractor_config.mlx_model_path.trim().is_empty() {
                            if let Some(auto_path) = knowledge_mapper::ExtractorConfig::auto_detect_mlx_path() {
                                self.extractor_config.mlx_model_path = auto_path;
                            }
                        }
                        // Wipe existing graph entities and edges for a pristine MLX build
                        self.push_undo();
                        self.graph.nodes.clear();
                        self.graph.edges.clear();
                        self.canvas.positions.clear();
                        self.ingest_current_document();
                    }
                }

                let current_label = match self.extractor_config.backend {
                    ExtractorBackend::PureMlx => "⚡ Pure MLX (Apple Silicon)",
                    ExtractorBackend::Ollama => "🌐 Ollama",
                    ExtractorBackend::Deterministic => "⚙ Deterministic",
                };
                if ui.small_button(current_label).on_hover_text("Click to configure extractor engine in Settings").clicked() {
                    self.right_tab = RightTab::Settings;
                }

                if self.is_extracting {
                    ui.spinner();
                }
            });
        });

        ui.add_space(10.0);
        glass_card_frame().show(ui, |ui| {
            ui.label(
                egui::RichText::new("SOURCE CORPUS & SPAN HIGHLIGHTER")
                    .size(11.0)
                    .strong()
                    .color(egui::Color32::from_gray(150)),
            );
            ui.add_space(4.0);
            if self.graph.documents.is_empty() {
                ui.label("(No documents ingested yet)");
            } else {
                ui.horizontal_wrapped(|ui| {
                    let doc_entries: Vec<(String, String)> = self
                        .graph
                        .documents
                        .values()
                        .map(|d| (d.id.clone(), d.title.clone()))
                        .collect();
                    let mut doc_to_remove: Option<String> = None;

                    for (id, title) in doc_entries {
                        let is_active = self.active_doc_id.as_deref() == Some(id.as_str());
                        if ui.selectable_label(is_active, &title).clicked() {
                            self.active_doc_id = Some(id.clone());
                            self.selected_span = None;
                        }
                        if ui
                            .small_button("×")
                            .on_hover_text("Remove document from graph")
                            .clicked()
                        {
                            doc_to_remove = Some(id);
                        }
                    }

                    if let Some(rm_id) = doc_to_remove {
                        self.graph.remove_document(&rm_id);
                        if self.active_doc_id.as_deref() == Some(rm_id.as_str()) {
                            self.active_doc_id = self.graph.documents.keys().next().cloned();
                        }
                        self.selected_span = None;
                        self.sync_canvas_layout();
                        self.status_message = format!("Removed document '{}'.", rm_id);
                    }
                });

                ui.separator();
                if let Some(doc_id) = &self.active_doc_id {
                    if let Some(doc) = self.graph.documents.get(doc_id).cloned() {
                        if let Some(span) = &self.selected_span {
                            if span.doc_id.is_empty() || span.doc_id == doc.id {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "Highlighted Span — Line {}, Bytes {}..{}: \"{}\"",
                                        span.line, span.start, span.end, span.excerpt
                                    ))
                                    .small()
                                    .color(egui::Color32::YELLOW),
                                );
                            }
                        }

                        let job = build_highlighted_layout_job(
                            &doc.content,
                            self.selected_span.as_ref().filter(|s| s.doc_id.is_empty() || s.doc_id == doc.id),
                            ui.visuals().text_color(),
                        );

                        egui::ScrollArea::vertical()
                            .id_salt("source_doc_viewer")
                            .max_height(210.0)
                            .show(ui, |ui| {
                                ui.label(job);
                            });

                        if ui.small_button("Load into Editor").clicked() {
                            self.doc_title = doc.title;
                            self.ingest_text = doc.content;
                        }
                    }
                }
            }
        });
    }

    fn render_right_panel(&mut self, ui: &mut egui::Ui) {
        glass_card_frame().show(ui, |ui| {
            ui.label(
                egui::RichText::new("SEARCH & NATURAL LANGUAGE QUERY")
                    .size(11.0)
                    .strong()
                    .color(egui::Color32::from_gray(150)),
            );
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                let q_resp = ui.add(
                    egui::TextEdit::multiline(&mut self.query_text)
                        .desired_width(ui.available_width() - 110.0)
                        .desired_rows(1)
                        .hint_text("Ask a question (⌘K) — e.g. How is X connected to Y?"),
                );
                if self.focus_query_next_frame {
                    q_resp.request_focus();
                    self.focus_query_next_frame = false;
                }
                let ask_btn = egui::Button::new(
                    egui::RichText::new("Ask Graph")
                        .strong()
                        .color(egui::Color32::WHITE),
                )
                .fill(egui::Color32::from_rgb(10, 132, 255))
                .rounding(egui::Rounding::same(10.0));
                if ui.add(ask_btn).clicked()
                    || (q_resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)))
                {
                    self.execute_query();
                }
            });

            // Dynamically generate suggested questions based on the user's most connected entities
            if !self.graph.nodes.is_empty() {
                ui.add_space(4.0);
                let mut degree_map: HashMap<String, usize> = HashMap::new();
                for edge in &self.graph.edges {
                    *degree_map.entry(edge.from.clone()).or_insert(0) += 1;
                    *degree_map.entry(edge.to.clone()).or_insert(0) += 1;
                }
                let mut scored_nodes: Vec<(&Node, usize)> = self.graph.nodes.iter().map(|n| {
                    let deg = *degree_map.get(&n.id).unwrap_or(&0);
                    (n, deg)
                }).collect();
                scored_nodes.sort_by(|a, b| b.1.cmp(&a.1));

                let sample_labels: Vec<String> = scored_nodes
                    .into_iter()
                    .filter(|(n, deg)| *deg > 0 && n.label.len() >= 3)
                    .take(3)
                    .map(|(n, _)| n.label.clone())
                    .collect();
                let mut query_to_run = None;

                ui.horizontal_wrapped(|ui| {
                    ui.label(egui::RichText::new("Suggestions:").small().color(egui::Color32::from_gray(140)));
                    for label in &sample_labels {
                        let q1 = format!("What connects to {}?", label);
                        if ui.small_button(&q1).clicked() {
                            query_to_run = Some(q1);
                        }
                    }
                    if sample_labels.len() >= 2 {
                        let q_path = format!("How is {} connected to {}?", sample_labels[0], sample_labels[1]);
                        if ui.small_button(&q_path).clicked() {
                            query_to_run = Some(q_path);
                        }
                    }
                });

                if let Some(q) = query_to_run {
                    self.query_text = q;
                    self.execute_query();
                }
            }
        });

        ui.add_space(8.0);
        egui::Frame::none()
            .fill(egui::Color32::from_rgba_unmultiplied(24, 27, 36, 230))
            .rounding(egui::Rounding::same(14.0))
            .inner_margin(egui::Margin::same(4.0))
            .stroke(egui::Stroke::new(
                1.0_f32,
                egui::Color32::from_rgba_unmultiplied(255, 255, 255, 22),
            ))
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    segmented_tab(ui, &mut self.right_tab, RightTab::GraphView, "Graph");
                    segmented_tab(ui, &mut self.right_tab, RightTab::IngestSource, "Ingest & Source");
                    segmented_tab(ui, &mut self.right_tab, RightTab::QueryTrace, "Query & Trace");
                    segmented_tab(ui, &mut self.right_tab, RightTab::RawJson, "Export & JSON");
                    segmented_tab(ui, &mut self.right_tab, RightTab::Settings, "Settings");
                });
            });
        ui.add_space(6.0);

        match self.right_tab {
            RightTab::GraphView => self.render_graph_tab(ui),
            RightTab::IngestSource => self.render_left_panel(ui),
            RightTab::QueryTrace => self.render_query_trace_tab(ui),
            RightTab::RawJson => self.render_json_tab(ui),
            RightTab::Settings => self.render_settings_tab(ui),
        }
    }

    fn render_graph_tab(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.label("Search / Filter:");
            ui.add(
                egui::TextEdit::singleline(&mut self.search_filter)
                    .desired_width(190.0)
                    .hint_text("entity, type, relation..."),
            );
            if !self.search_filter.is_empty() && ui.small_button("Clear").clicked() {
                self.search_filter.clear();
            }
            ui.separator();
            if ui.button("Re-layout").clicked() {
                self.relax_layout(60);
            }
            if ui.button("Fit").clicked() {
                self.zoom_to_fit(egui::vec2(ui.available_width(), 360.0));
            }
            if ui.button("Reset").clicked() {
                self.canvas.pan = egui::Vec2::ZERO;
                self.canvas.zoom = 1.0;
            }
            ui.add(egui::Slider::new(&mut self.canvas.zoom, 0.4..=2.2).text("Zoom"));
        });

        ui.horizontal_wrapped(|ui| {
            ui.label(egui::RichText::new("Type:").small());
            if ui
                .selectable_label(self.type_filter.is_none(), "All")
                .clicked()
            {
                self.type_filter = None;
            }
            for kind in ["Person", "Organization", "Technology", "Date", "Location", "Concept"] {
                let active = self.type_filter.as_deref() == Some(kind);
                if ui.selectable_label(active, kind).clicked() {
                    self.type_filter = if active { None } else { Some(kind.to_string()) };
                }
            }
        });

        let search_hits = search_graph(&self.graph, &self.search_filter);
        let search_matched_nodes: HashSet<String> = search_hits
            .nodes
            .iter()
            .map(|h| h.node_id.clone())
            .collect();
        let query_matched_nodes: HashSet<String> = self
            .last_query_response
            .as_ref()
            .map(|q| q.matched_nodes.iter().cloned().collect())
            .unwrap_or_default();
        let query_matched_edges: HashSet<(String, String, String)> = self
            .last_query_response
            .as_ref()
            .map(|q| {
                q.matched_triples
                    .iter()
                    .map(|t| (normalize_id(&t.source), t.relation.clone(), normalize_id(&t.target)))
                    .collect()
            })
            .unwrap_or_default();

        let canvas_height = (ui.available_height() - 150.0).max(240.0);
        let (response, painter) = ui.allocate_painter(
            egui::vec2(ui.available_width(), canvas_height),
            egui::Sense::click_and_drag(),
        );
        let rect = response.rect;
        painter.rect_filled(rect, 12.0, egui::Color32::from_rgb(10, 12, 18));
        let grid_step = (28.0 * self.canvas.zoom).clamp(16.0, 44.0);
        let mut gx = rect.left() + (self.canvas.pan.x.rem_euclid(grid_step));
        while gx < rect.right() {
            let mut gy = rect.top() + (self.canvas.pan.y.rem_euclid(grid_step));
            while gy < rect.bottom() {
                painter.circle_filled(
                    egui::pos2(gx, gy),
                    1.0,
                    egui::Color32::from_rgba_unmultiplied(255, 255, 255, 16),
                );
                gy += grid_step;
            }
            gx += grid_step;
        }
        painter.rect_stroke(
            rect,
            12.0,
            egui::Stroke::new(1.0_f32, egui::Color32::from_rgba_unmultiplied(100, 150, 255, 45)),
        );

        if response.hovered() {
            let scroll = ui.input(|i| i.raw_scroll_delta.y);
            if scroll.abs() > 0.1 {
                self.canvas.zoom = (self.canvas.zoom * (1.0 + scroll * 0.0015)).clamp(0.4, 2.5);
            }
        }

        let zoom = self.canvas.zoom;
        let center = rect.center() + self.canvas.pan;
        let to_screen = |world: egui::Pos2| -> egui::Pos2 {
            center + world.to_vec2() * zoom
        };
        let to_world_delta = |screen_delta: egui::Vec2| -> egui::Vec2 {
            screen_delta / zoom
        };

        let node_radius = (20.0 * self.canvas.zoom).clamp(10.0, 32.0);
        if response.drag_started() {
            if let Some(pointer) = response.interact_pointer_pos() {
                self.canvas.dragging_node = self.graph.nodes.iter().find_map(|n| {
                    let screen_pos = to_screen(*self.canvas.positions.get(&n.id)?);
                    (screen_pos.distance(pointer) <= node_radius + 6.0).then(|| n.id.clone())
                });
            }
        }
        if response.dragged() {
            let delta = response.drag_delta();
            if let Some(drag_id) = &self.canvas.dragging_node {
                if let Some(pos) = self.canvas.positions.get_mut(drag_id) {
                    *pos += to_world_delta(delta);
                }
            } else {
                self.canvas.pan += delta;
            }
        }
        if response.drag_stopped() {
            self.canvas.dragging_node = None;
        }

        if response.clicked() {
            let mut pending_focus: Option<SourceSpan> = None;
            if let Some(pointer) = response.interact_pointer_pos() {
                if let Some(node_id) = self.graph.nodes.iter().find_map(|n| {
                    let screen_pos = to_screen(*self.canvas.positions.get(&n.id)?);
                    (screen_pos.distance(pointer) <= node_radius + 6.0).then(|| n.id.clone())
                }) {
                    self.selected_item = Some(SelectedGraphItem::Node(node_id.clone()));
                    if let Some(node) = self.graph.find_node(&node_id) {
                        pending_focus = node.attributions.first().cloned();
                    }
                } else {
                    for edge in &self.graph.edges {
                        if let (Some(&pa), Some(&pb)) = (
                            self.canvas.positions.get(&edge.from),
                            self.canvas.positions.get(&edge.to),
                        ) {
                            let sa = to_screen(pa);
                            let sb = to_screen(pb);
                            let mid = sa.lerp(sb, 0.5);
                            if mid.distance(pointer) <= 22.0 {
                                self.selected_item = Some(SelectedGraphItem::Edge {
                                    from: edge.from.clone(),
                                    relation: edge.relation.clone(),
                                    to: edge.to.clone(),
                                });
                                pending_focus = edge.attributions.first().cloned();
                                break;
                            }
                        }
                    }
                }
            }
            if let Some(sp) = pending_focus {
                self.focus_span(sp);
            }
        }

        let painter = painter.with_clip_rect(rect);

        for edge in &self.graph.edges {
            let (Some(&pa), Some(&pb)) = (
                self.canvas.positions.get(&edge.from),
                self.canvas.positions.get(&edge.to),
            ) else {
                continue;
            };
            let sa = to_screen(pa);
            let sb = to_screen(pb);
            let dir = sb - sa;
            let len = dir.length();
            if len < 1.0 {
                continue;
            }
            let unit = dir / len;
            let start_pt = sa + unit * node_radius;
            let end_pt = sb - unit * node_radius;

            let is_query_edge = query_matched_edges.contains(&(
                edge.from.clone(),
                edge.relation.clone(),
                edge.to.clone(),
            ));
            let is_selected = matches!(
                &self.selected_item,
                Some(SelectedGraphItem::Edge { from, relation, to })
                    if from == &edge.from && relation == &edge.relation && to == &edge.to
            );

            let stroke = if is_selected {
                egui::Stroke::new(3.0_f32, egui::Color32::YELLOW)
            } else if is_query_edge {
                egui::Stroke::new(2.5_f32, egui::Color32::from_rgb(80, 210, 255))
            } else {
                egui::Stroke::new(1.4_f32, egui::Color32::from_gray(110))
            };

            painter.line_segment([start_pt, end_pt], stroke);
            let arrow_tip = end_pt;
            let perp = egui::vec2(-unit.y, unit.x);
            let arrow_len = 8.0;
            painter.line_segment(
                [arrow_tip, arrow_tip - unit * arrow_len + perp * 4.5],
                stroke,
            );
            painter.line_segment(
                [arrow_tip, arrow_tip - unit * arrow_len - perp * 4.5],
                stroke,
            );

            let mid = start_pt.lerp(end_pt, 0.5);
            painter.text(
                mid,
                egui::Align2::CENTER_CENTER,
                &edge.relation,
                egui::FontId::proportional((10.0 * self.canvas.zoom).clamp(8.5, 13.0)),
                if is_query_edge || is_selected {
                    egui::Color32::WHITE
                } else {
                    egui::Color32::from_gray(180)
                },
            );
        }

        for node in &self.graph.nodes {
            let Some(&world_pos) = self.canvas.positions.get(&node.id) else {
                continue;
            };
            let pos = to_screen(world_pos);
            let fill = kind_color(node.kind.as_deref());
            let is_selected = matches!(
                &self.selected_item,
                Some(SelectedGraphItem::Node(id)) if id == &node.id
            );
            let is_query_node = query_matched_nodes.contains(&node.id);
            let is_search_hit = !self.search_filter.trim().is_empty()
                && search_matched_nodes.contains(&node.id);

            let dimmed_by_search = !self.search_filter.trim().is_empty() && !is_search_hit;
            let dimmed_by_type = self
                .type_filter
                .as_deref()
                .is_some_and(|tf| node.kind.as_deref() != Some(tf));
            let dimmed = dimmed_by_search || dimmed_by_type;
            let fill_color = if dimmed {
                fill.gamma_multiply(0.3)
            } else {
                fill
            };

            painter.circle_filled(pos, node_radius, fill_color);

            if is_selected {
                painter.circle_stroke(pos, node_radius + 3.0, egui::Stroke::new(3.0_f32, egui::Color32::YELLOW));
            } else if is_query_node || is_search_hit {
                painter.circle_stroke(
                    pos,
                    node_radius + 2.5,
                    egui::Stroke::new(2.2_f32, egui::Color32::from_rgb(80, 210, 255)),
                );
            } else {
                painter.circle_stroke(pos, node_radius, egui::Stroke::new(1.2_f32, egui::Color32::WHITE));
            }

            painter.text(
                pos + egui::vec2(0.0, node_radius + 8.0),
                egui::Align2::CENTER_TOP,
                &node.label,
                egui::FontId::proportional((11.5 * self.canvas.zoom).clamp(9.0, 15.0)),
                if dimmed {
                    egui::Color32::from_gray(110)
                } else {
                    egui::Color32::WHITE
                },
            );
        }

        ui.add_space(6.0);
        egui::ScrollArea::vertical()
            .id_salt("graph_inspector_scroll")
            .max_height(130.0)
            .show(ui, |ui| {
                self.render_graph_inspector(ui);
            });
    }

    fn render_graph_inspector(&mut self, ui: &mut egui::Ui) {
        if let Some(selected) = self.selected_item.clone() {
            match selected {
                SelectedGraphItem::Node(id) => {
                    if let Some(node) = self.graph.find_node(&id).cloned() {
                        ui.strong(format!(
                            "Selected Entity: {} [{}]",
                            node.label,
                            node.kind.as_deref().unwrap_or("Entity")
                        ));
                        if !node.aliases.is_empty() {
                            ui.label(format!("Aliases: {}", node.aliases.join(", ")));
                        }
                        ui.horizontal(|ui| {
                            ui.add(
                                egui::TextEdit::singleline(&mut self.rename_buf)
                                    .desired_width(130.0)
                                    .hint_text("Rename label..."),
                            );
                            if ui.small_button("Rename").clicked() && !self.rename_buf.trim().is_empty() {
                                self.push_undo();
                                let new_name = self.rename_buf.trim().to_string();
                                if self.graph.rename_node(&id, &new_name) {
                                    self.rename_buf.clear();
                                    self.auto_save();
                                    self.status_message = format!("Renamed entity to '{}'.", new_name);
                                }
                            }
                            if ui.small_button("Delete Node").clicked() {
                                self.push_undo();
                                self.graph.delete_node(&id);
                                self.selected_item = None;
                                self.sync_canvas_layout();
                                self.auto_save();
                                self.status_message = "Deleted entity from graph.".to_string();
                                return;
                            }
                        });
                        let other_nodes: Vec<(String, String)> = self
                            .graph
                            .nodes
                            .iter()
                            .filter(|n| n.id != id)
                            .map(|n| (n.id.clone(), n.label.clone()))
                            .collect();
                        if !other_nodes.is_empty() {
                            ui.horizontal(|ui| {
                                ui.label("Merge into:");
                                egui::ComboBox::from_id_salt("merge_node_combo")
                                    .selected_text(
                                        other_nodes
                                            .iter()
                                            .find(|(oid, _)| oid == &self.merge_target_id)
                                            .map(|(_, l)| l.as_str())
                                            .unwrap_or("Select target..."),
                                    )
                                    .show_ui(ui, |ui| {
                                        for (oid, label) in &other_nodes {
                                            ui.selectable_value(&mut self.merge_target_id, oid.clone(), label);
                                        }
                                    });
                                if ui.small_button("Merge").clicked() && !self.merge_target_id.is_empty() {
                                    self.push_undo();
                                    let tgt = self.merge_target_id.clone();
                                    if self.graph.merge_nodes(&id, &tgt) {
                                        self.selected_item = Some(SelectedGraphItem::Node(tgt));
                                        self.sync_canvas_layout();
                                        self.auto_save();
                                        self.status_message = "Merged duplicate entities.".to_string();
                                        return;
                                    }
                                }
                            });
                        }
                        let spans = node.attributions;
                        ui.horizontal_wrapped(|ui| {
                            ui.label("Attributions:");
                            for (i, sp) in spans.into_iter().enumerate() {
                                let txt = format!(
                                    "#{} [{} L{}] \"{}\"",
                                    i + 1,
                                    if sp.doc_id.is_empty() { "chunk" } else { &sp.doc_id },
                                    sp.line,
                                    sp.excerpt
                                );
                                if ui.small_button(txt).clicked() {
                                    self.focus_span(sp);
                                }
                            }
                        });
                    }
                }
                SelectedGraphItem::Edge { from, relation, to } => {
                    if let Some(edge) = self
                        .graph
                        .edges
                        .iter()
                        .find(|e| e.from == from && e.relation == relation && e.to == to)
                        .cloned()
                    {
                        ui.horizontal(|ui| {
                            ui.strong(format!(
                                "Selected Relationship: {} --[{}]--> {}",
                                edge.from, edge.relation, edge.to
                            ));
                            if ui.small_button("Delete Edge").clicked() {
                                self.push_undo();
                                self.graph.delete_edge(&edge.from, &edge.relation, &edge.to);
                                self.selected_item = None;
                                self.auto_save();
                                self.status_message = "Deleted relationship.".to_string();
                                return;
                            }
                        });
                        ui.horizontal_wrapped(|ui| {
                            ui.label("Attributions:");
                            for (i, sp) in edge.attributions.into_iter().enumerate() {
                                let txt = format!(
                                    "#{} [{} L{}] \"{}\"",
                                    i + 1,
                                    if sp.doc_id.is_empty() { "chunk" } else { &sp.doc_id },
                                    sp.line,
                                    sp.excerpt
                                );
                                if ui.small_button(txt).clicked() {
                                    self.focus_span(sp);
                                }
                            }
                        });
                    }
                }
            }
        } else {
            ui.label(
                egui::RichText::new(
                    "Tip: Drag nodes to arrange, scroll to zoom, or click any node/edge to inspect and highlight its source span.",
                )
                .italics(),
            );
        }
    }

    fn render_query_trace_tab(&mut self, ui: &mut egui::Ui) {
        egui::ScrollArea::vertical()
            .id_salt("query_response_scroll")
            .show(ui, |ui| {
                let Some(resp) = self.last_query_response.clone() else {
                    ui.label("Run a natural language query above to view synthesized answers and source attribution traces.");
                    return;
                };

                ui.label(egui::RichText::new("Answer").strong().size(16.0));
                ui.label(
                    egui::RichText::new(&resp.answer)
                        .size(15.0)
                        .color(egui::Color32::LIGHT_BLUE),
                );

                if !resp.matched_triples.is_empty() {
                    ui.add_space(8.0);
                    ui.separator();
                    ui.label(egui::RichText::new("Matched Graph Triples").strong());
                    for triple in &resp.matched_triples {
                        ui.label(format!(
                            "• {}  --[{}]-->  {}",
                            triple.source, triple.relation, triple.target
                        ));
                    }
                }

                ui.add_space(8.0);
                ui.separator();
                ui.label(egui::RichText::new("Source Attribution Trace (click to highlight in document)").strong());

                if resp.trace_path.is_empty() {
                    ui.label("(No specific spans linked)");
                } else {
                    for (i, span) in resp.trace_path.iter().enumerate() {
                        let is_selected = self.selected_span.as_ref() == Some(span);
                        let doc_tag = if span.doc_id.is_empty() {
                            "chunk".to_string()
                        } else {
                            self.graph
                                .documents
                                .get(&span.doc_id)
                                .map(|d| d.title.clone())
                                .unwrap_or_else(|| span.doc_id.clone())
                        };

                        let mut label = egui::RichText::new(format!(
                            "Evidence #{} [{} · line {}, bytes {}..{}]: \"{}\"",
                            i + 1,
                            doc_tag,
                            span.line,
                            span.start,
                            span.end,
                            span.excerpt
                        ));
                        if is_selected {
                            label = label.strong().color(egui::Color32::YELLOW);
                        }
                        if ui.selectable_label(is_selected, label).clicked() {
                            self.focus_span(span.clone());
                        }
                    }
                }
            });
    }

    fn render_settings_tab(&mut self, ui: &mut egui::Ui) {
        glass_card_frame().show(ui, |ui| {
            ui.label(
                egui::RichText::new("APPLICATION SETTINGS")
                    .size(11.0)
                    .strong()
                    .color(egui::Color32::from_gray(150)),
            );
            ui.add_space(8.0);

            ui.label(
                egui::RichText::new("Extraction Engine & Hardware Acceleration")
                    .strong()
                    .size(15.0)
                    .color(egui::Color32::WHITE),
            );
            ui.label(
                egui::RichText::new(
                    "Choose how CognitiveMediator identifies entities and links knowledge graph triples.",
                )
                .size(12.0)
                .color(egui::Color32::from_gray(170)),
            );
            ui.add_space(8.0);

            // Backend selector segmented control
            ui.horizontal(|ui| {
                ui.selectable_value(
                    &mut self.extractor_config.backend,
                    ExtractorBackend::PureMlx,
                    "⚡ Pure MLX (Apple Silicon Metal)",
                );
                ui.selectable_value(
                    &mut self.extractor_config.backend,
                    ExtractorBackend::Deterministic,
                    "⚙ Local Deterministic",
                );
                ui.selectable_value(
                    &mut self.extractor_config.backend,
                    ExtractorBackend::Ollama,
                    "🌐 Ollama Server",
                );
            });
            ui.add_space(10.0);

            match self.extractor_config.backend {
                ExtractorBackend::PureMlx => {
                    ui.group(|ui| {
                        ui.label(
                            egui::RichText::new("Apple Silicon Unified Memory Acceleration")
                                .strong()
                                .color(egui::Color32::from_rgb(163, 102, 232)),
                        );
                        ui.label(
                            "Drop any 'model.safetensors' or MLX directory into the window, or enter its path below.",
                        );
                        ui.add_space(4.0);

                        ui.horizontal(|ui| {
                            ui.label("Model Path:");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.extractor_config.mlx_model_path)
                                    .desired_width(ui.available_width() - 120.0)
                                    .hint_text("/path/to/mlx-model-folder  (the directory, not a .safetensors file)"),
                            );
                        });
                        ui.add_space(4.0);

                        ui.horizontal(|ui| {
                            let test_btn = if self.is_testing_mlx {
                                ui.add_enabled(false, egui::Button::new("Testing on Metal..."))
                            } else {
                                ui.button("Test MLX Model")
                            };
                            if test_btn.clicked() {
                                self.test_mlx_async();
                            }

                            if let Some(res) = &self.mlx_test_result {
                                match res {
                                    Ok(msg) => {
                                        ui.label(
                                            egui::RichText::new(format!("✓ {}", msg))
                                                .color(egui::Color32::from_rgb(88, 196, 114))
                                                .strong(),
                                        );
                                    }
                                    Err(err) => {
                                        let friendly = if err.contains("config.json") || (err.contains("No such file") && err.contains("mlxmodel")) {
                                            "Model directory missing required files (config.json, tokenizer.json). Point to the full model folder, not a single .safetensors file.".to_string()
                                        } else if err.contains("No module named") || err.contains("mlx_lm") {
                                            "MLX engine not found. Run: pip install mlx-lm".to_string()
                                        } else {
                                            format!("Error: {}", err)
                                        };
                                        ui.label(
                                            egui::RichText::new(format!("✗ {}", friendly))
                                                .color(egui::Color32::from_rgb(235, 115, 92))
                                                .small(),
                                        );
                                    }
                                }
                            }
                        });
                    });
                }
                ExtractorBackend::Ollama => {
                    ui.group(|ui| {
                        ui.label(
                            egui::RichText::new("External Ollama Server")
                                .strong()
                                .color(egui::Color32::from_rgb(45, 190, 175)),
                        );
                        ui.add_space(4.0);

                        ui.horizontal(|ui| {
                            ui.label("Ollama Endpoint:");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.extractor_config.endpoint)
                                    .desired_width(280.0)
                                    .hint_text("http://localhost:11434/api/generate"),
                            );
                        });
                        ui.add_space(4.0);

                        ui.horizontal(|ui| {
                            ui.label("Model Tag:");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.extractor_config.model)
                                    .desired_width(180.0)
                                    .hint_text("llama3.2"),
                            );

                            for quick_pick in ["llama3.2", "qwen2.5:7b", "mistral", "phi3"] {
                                if ui.small_button(quick_pick).clicked() {
                                    self.extractor_config.model = quick_pick.to_string();
                                }
                            }
                        });
                        ui.add_space(4.0);

                        ui.horizontal(|ui| {
                            let test_btn = if self.is_testing_ollama {
                                ui.add_enabled(false, egui::Button::new("Connecting..."))
                            } else {
                                ui.button("Test Connection")
                            };
                            if test_btn.clicked() {
                                self.test_ollama_async();
                            }

                            if let Some(res) = &self.ollama_test_result {
                                match res {
                                    Ok(models) => {
                                        ui.label(
                                            egui::RichText::new(format!("✓ Reachable ({} models detected)", models.len()))
                                                .color(egui::Color32::from_rgb(88, 196, 114))
                                                .strong(),
                                        );
                                    }
                                    Err(e) => {
                                        ui.label(
                                            egui::RichText::new(format!("✗ Connection error: {}", e))
                                                .color(egui::Color32::from_rgb(235, 115, 92))
                                                .small(),
                                        );
                                    }
                                }
                            }
                        });

                        if let Some(Ok(models)) = &self.ollama_test_result {
                            if !models.is_empty() {
                                ui.add_space(4.0);
                                ui.horizontal_wrapped(|ui| {
                                    ui.label(egui::RichText::new("Installed on system:").small());
                                    for m in models {
                                        let is_active = &self.extractor_config.model == m;
                                        if ui.selectable_label(is_active, m).clicked() {
                                            self.extractor_config.model = m.clone();
                                        }
                                    }
                                });
                            }
                        }
                    });
                }
                ExtractorBackend::Deterministic => {
                    ui.group(|ui| {
                        ui.label(
                            egui::RichText::new("Local Heuristic Extractor")
                                .strong()
                                .color(egui::Color32::WHITE),
                        );
                        ui.label(
                            "Fast, zero-latency extraction using syntactic rules and pattern matching with zero weights or external runtime required.",
                        );
                    });
                }
            }

            ui.add_space(12.0);
            ui.separator();
            ui.add_space(8.0);

            ui.horizontal(|ui| {
                if ui
                    .add(
                        egui::Button::new(
                            egui::RichText::new("Save Settings")
                                .strong()
                                .color(egui::Color32::WHITE),
                        )
                        .fill(egui::Color32::from_rgb(10, 132, 255))
                        .rounding(egui::Rounding::same(8.0)),
                    )
                    .clicked()
                {
                    // If MLX model path changed, restart sidecar on next ingest
                    shutdown_sidecar();
                    self.auto_save();
                    self.status_message = "Settings saved. MLX model will reload on next ingest.".to_string();
                }

                if ui.button("Reset to Defaults").clicked() {
                    self.extractor_config = ExtractorConfig::default();
                    self.ollama_test_result = None;
                    self.mlx_test_result = None;
                    shutdown_sidecar(); // model path changed
                    self.status_message = "Settings reset to defaults.".to_string();
                }
            });

            ui.add_space(16.0);
            ui.separator();
            ui.add_space(8.0);
            ui.label(
                egui::RichText::new("Cognitive Mediator  v1.0.0")
                    .size(11.0)
                    .color(egui::Color32::from_gray(100)),
            );
            ui.label(
                egui::RichText::new("Built on Apple Silicon · Pure MLX · Local & Private")
                    .size(10.0)
                    .color(egui::Color32::from_gray(70)),
            );
        });
    }

    fn render_json_tab(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            if ui.button("Copy Mermaid").clicked() {
                ui.ctx().copy_text(self.graph.to_mermaid());
                self.status_message = "Copied Mermaid flowchart to clipboard.".to_string();
            }
            if ui.button("Copy Markdown").clicked() {
                ui.ctx().copy_text(self.graph.to_markdown_report());
                self.status_message = "Copied Markdown report to clipboard.".to_string();
            }
            if ui.button("Copy CSV").clicked() {
                ui.ctx().copy_text(self.graph.to_csv());
                self.status_message = "Copied CSV triples to clipboard.".to_string();
            }
        });
        ui.add_space(6.0);
        egui::ScrollArea::vertical()
            .id_salt("raw_graph_json_scroll")
            .show(ui, |ui| {
                let json = self
                    .graph
                    .to_json()
                    .unwrap_or_else(|e| format!("Serialization error: {}", e));
                ui.code(&json);
            });
    }
}

impl eframe::App for KnowledgeMapperApp {
    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.cancel_flag.store(true, Ordering::SeqCst);
        shutdown_sidecar();
    }

    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.process_async_messages();
        if self.is_extracting || self.is_testing_ollama || self.is_testing_mlx {
            ctx.request_repaint();
        }
        self.handle_dropped_files(ctx);
        self.handle_shortcuts(ctx);
        self.render_top_bar(ctx);

        egui::SidePanel::left("macos_sidebar")
            .resizable(true)
            .default_width(235.0)
            .min_width(190.0)
            .max_width(320.0)
            .frame(
                egui::Frame::none()
                    .fill(egui::Color32::from_rgb(24, 27, 36))
                    .inner_margin(egui::Margin::same(12.0))
                    .stroke(egui::Stroke::new(
                        1.0_f32,
                        egui::Color32::from_rgba_unmultiplied(255, 255, 255, 18),
                    )),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        egui::RichText::new("DOCUMENTS")
                            .size(11.0)
                            .strong()
                            .color(egui::Color32::from_gray(145)),
                    );
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.small_button("+ New").clicked() {
                            self.doc_title = format!("Document {}", self.graph.documents.len() + 1);
                            self.ingest_text.clear();
                            self.right_tab = RightTab::IngestSource;
                        }
                    });
                });
                ui.add_space(6.0);

                if self.graph.documents.is_empty() {
                    ui.label(
                        egui::RichText::new("Drop .txt, .md, .pdf, or .docx files here")
                            .size(12.0)
                            .color(egui::Color32::from_gray(130)),
                    );
                } else {
                    let doc_entries: Vec<(String, String)> = self
                        .graph
                        .documents
                        .values()
                        .map(|d| (d.id.clone(), d.title.clone()))
                        .collect();
                    let mut doc_to_remove: Option<String> = None;

                    egui::ScrollArea::vertical()
                        .id_salt("sidebar_docs_scroll")
                        .show(ui, |ui| {
                            for (id, title) in doc_entries {
                                let is_active = self.active_doc_id.as_deref() == Some(id.as_str());
                                ui.horizontal(|ui| {
                                    ui.with_layout(
                                        egui::Layout::right_to_left(egui::Align::Center),
                                        |ui| {
                                            if ui.small_button("×").clicked() {
                                                doc_to_remove = Some(id.clone());
                                            }
                                            let row_btn = egui::Button::new(
                                                egui::RichText::new(&title).size(13.0).color(
                                                    if is_active {
                                                        egui::Color32::WHITE
                                                    } else {
                                                        egui::Color32::from_gray(205)
                                                    },
                                                ),
                                            )
                                            .fill(if is_active {
                                                egui::Color32::from_rgb(10, 132, 255)
                                            } else {
                                                egui::Color32::TRANSPARENT
                                            })
                                            .stroke(egui::Stroke::NONE)
                                            .rounding(egui::Rounding::same(8.0));

                                            if ui
                                                .add_sized([ui.available_width(), 26.0], row_btn)
                                                .clicked()
                                            {
                                                self.active_doc_id = Some(id.clone());
                                                self.selected_span = None;
                                                if let Some(doc) = self.graph.documents.get(&id) {
                                                    self.doc_title = doc.title.clone();
                                                    self.ingest_text = doc.content.clone();
                                                }
                                            }
                                        },
                                    );
                                });
                            }
                        });

                    if let Some(rm_id) = doc_to_remove {
                        self.push_undo();
                        self.graph.remove_document(&rm_id);
                        if self.active_doc_id.as_deref() == Some(rm_id.as_str()) {
                            self.active_doc_id = self.graph.documents.keys().next().cloned();
                        }
                        self.selected_span = None;
                        self.sync_canvas_layout();
                        self.auto_save();
                        self.status_message = format!("Removed document '{}'.", rm_id);
                    }
                }
            });

        egui::TopBottomPanel::bottom("status_bar")
            .frame(
                egui::Frame::none()
                    .fill(egui::Color32::from_rgb(20, 23, 31))
                    .inner_margin(egui::Margin::symmetric(16.0, 6.0))
                    .stroke(egui::Stroke::new(
                        1.0_f32,
                        egui::Color32::from_rgba_unmultiplied(255, 255, 255, 16),
                    )),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.label(egui::RichText::new("Status:").strong().size(12.0));
                    ui.label(egui::RichText::new(&self.status_message).italics().size(12.0));
                });
            });

        egui::CentralPanel::default()
            .frame(
                egui::Frame::none()
                    .fill(egui::Color32::from_rgb(19, 22, 29))
                    .inner_margin(egui::Margin::same(14.0)),
            )
            .show(ctx, |ui| {
                self.render_right_panel(ui);
            });
    }
}

fn build_highlighted_layout_job(
    content: &str,
    span: Option<&SourceSpan>,
    default_color: egui::Color32,
) -> egui::text::LayoutJob {
    let mut job = egui::text::LayoutJob::default();
    let normal_fmt = egui::TextFormat {
        color: default_color,
        ..Default::default()
    };
    let highlight_fmt = egui::TextFormat {
        color: egui::Color32::BLACK,
        background: egui::Color32::from_rgb(255, 220, 90),
        ..Default::default()
    };

    if let Some(sp) = span {
        let start = sp.start.min(content.len());
        let end = sp.end.min(content.len());
        if start < end && content.is_char_boundary(start) && content.is_char_boundary(end) {
            if start > 0 {
                job.append(&content[..start], 0.0, normal_fmt.clone());
            }
            job.append(&content[start..end], 0.0, highlight_fmt);
            if end < content.len() {
                job.append(&content[end..], 0.0, normal_fmt);
            }
            return job;
        }
    }

    job.append(content, 0.0, normal_fmt);
    job
}

fn kind_color(kind: Option<&str>) -> egui::Color32 {
    match kind {
        Some("Person") => egui::Color32::from_rgb(72, 149, 239),
        Some("Organization") => egui::Color32::from_rgb(163, 102, 232),
        Some("Technology") => egui::Color32::from_rgb(45, 190, 175),
        Some("Date") => egui::Color32::from_rgb(235, 179, 52),
        Some("Location") => egui::Color32::from_rgb(88, 196, 114),
        Some("Artifact") => egui::Color32::from_rgb(235, 115, 92),
        _ => egui::Color32::from_rgb(130, 145, 170),
    }
}

fn run_mcp_stdio() {
    use std::io::{BufRead, Write};
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();

    for line in stdin.lock().lines().flatten() {
        let trimmed = line.trim();
        if trimmed.is_empty() { continue; }
        let Ok(req) = serde_json::from_str::<serde_json::Value>(trimmed) else { continue; };
        let Some(id) = req.get("id").cloned() else { continue; };
        let method = req["method"].as_str().unwrap_or("");

        let result = match method {
            "initialize" => serde_json::json!({
                "protocolVersion": "2024-11-05",
                "capabilities": { "tools": {} },
                "serverInfo": { "name": "knowledge-mapper", "version": "1.3.0" }
            }),
            "tools/list" => serde_json::json!({
                "tools": [
                    {
                        "name": "query_graph",
                        "description": "Search the local knowledge graph with byte-verified source attributions and one-hop neighbors.",
                        "inputSchema": {
                            "type": "object",
                            "properties": {
                                "question": { "type": "string", "description": "Search query or topic" },
                                "max_paths": { "type": "integer", "description": "Max matched nodes (default 3)" },
                                "doc_id": { "type": "string", "description": "Optional document ID filter" }
                            },
                            "required": ["question"]
                        }
                    },
                    {
                        "name": "ingest_document",
                        "description": "Ingest a text/Markdown file path or raw prose into ~/.knowledge_mapper/graph.json.",
                        "inputSchema": {
                            "type": "object",
                            "properties": {
                                "path_or_text": { "type": "string", "description": "File path (.txt/.md) or raw text" },
                                "title": { "type": "string", "description": "Optional document title" },
                                "doc_id": { "type": "string", "description": "Optional document ID" }
                            },
                            "required": ["path_or_text"]
                        }
                    }
                ]
            }),
            "tools/call" => {
                let name = req["params"]["name"].as_str().unwrap_or("");
                let args = &req["params"]["arguments"];
                let text = match name {
                    "query_graph" => {
                        let q = args["question"].as_str().unwrap_or("");
                        let max_paths = args["max_paths"].as_u64().unwrap_or(3).min(20) as usize;
                        let doc_filter = args["doc_id"].as_str();
                        let graph = Graph::load_from_file(&Graph::default_storage_path()).unwrap_or_else(|_| Graph::new());
                        let terms: Vec<String> = q.split_whitespace().map(|s| s.to_lowercase()).filter(|s| s.len() > 2).collect();
                        let mut hits: Vec<(usize, &Node)> = graph.nodes.iter().filter(|n| {
                            doc_filter.map_or(true, |d| n.attributions.iter().any(|a| a.doc_id == d))
                        }).filter_map(|n| {
                            let hay = format!("{} {} {}", n.label, n.aliases.join(" "), n.kind.as_deref().unwrap_or("")).to_lowercase();
                            let s = terms.iter().filter(|t| hay.contains(t.as_str())).count();
                            if s > 0 { Some((s, n)) } else { None }
                        }).collect();
                        hits.sort_by(|a, b| b.0.cmp(&a.0));
                        let top_nodes: Vec<&Node> = hits.into_iter().take(max_paths).map(|(_, n)| n).collect();
                        let matched_ids: std::collections::HashSet<&str> = top_nodes.iter().map(|n| n.id.as_str()).collect();
                        let verify = |a: &SourceSpan| -> serde_json::Value {
                            match knowledge_mapper::graph::resolve_span(&graph, a, 1) {
                                Ok(r) => serde_json::json!({ "doc_id": a.doc_id, "line": r.line, "excerpt": r.matched, "context": format!("{}{}{}", r.before, r.matched, r.after), "span_verified": true }),
                                Err(_) => serde_json::json!({ "doc_id": a.doc_id, "line": a.line, "excerpt": a.excerpt, "span_verified": false }),
                            }
                        };
                        let mut neighbor_ids = std::collections::HashSet::new();
                        let edges: Vec<serde_json::Value> = graph.edges.iter().filter(|e| {
                            (matched_ids.contains(e.from.as_str()) || matched_ids.contains(e.to.as_str()))
                                && doc_filter.map_or(true, |d| e.attributions.iter().any(|a| a.doc_id == d))
                        }).take(max_paths * 4).map(|e| {
                            if !matched_ids.contains(e.from.as_str()) { neighbor_ids.insert(e.from.as_str()); }
                            if !matched_ids.contains(e.to.as_str()) { neighbor_ids.insert(e.to.as_str()); }
                            serde_json::json!({ "from": e.from, "relation": e.relation, "to": e.to, "attributions": e.attributions.iter().map(verify).collect::<Vec<_>>() })
                        }).collect();
                        let nodes_json: Vec<serde_json::Value> = top_nodes.iter().map(|n| {
                            serde_json::json!({ "id": n.id, "label": n.label, "kind": n.kind, "attributions": n.attributions.iter().map(verify).collect::<Vec<_>>() })
                        }).collect();
                        let neighbors_json: Vec<serde_json::Value> = graph.nodes.iter().filter(|n| neighbor_ids.contains(n.id.as_str())).map(|n| {
                            serde_json::json!({ "id": n.id, "label": n.label, "kind": n.kind })
                        }).collect();
                        let docs_json: Vec<serde_json::Value> = graph.documents.values().map(|d| serde_json::json!({ "id": d.id, "title": d.title })).collect();
                        serde_json::json!({ "documents": docs_json, "nodes": nodes_json, "one_hop_neighbors": neighbors_json, "edges": edges }).to_string()
                    }
                    "ingest_document" => {
                        let raw_in = args["path_or_text"].as_str().unwrap_or("");
                        let p = std::path::Path::new(raw_in);
                        let (doc_id, title, content) = if p.is_file() {
                            let fname = p.file_name().and_then(|s| s.to_str()).unwrap_or("doc");
                            let id = args["doc_id"].as_str().map(str::to_string).unwrap_or_else(|| format!("file-{}", fname));
                            let t = args["title"].as_str().map(str::to_string).unwrap_or_else(|| fname.to_string());
                            (id, t, std::fs::read_to_string(p).unwrap_or_default())
                        } else {
                            let id = args["doc_id"].as_str().unwrap_or("mcp-note").to_string();
                            let t = args["title"].as_str().unwrap_or("MCP Note").to_string();
                            (id, t, raw_in.to_string())
                        };
                        let path = Graph::default_storage_path();
                        let mut graph = Graph::load_from_file(&path).unwrap_or_else(|_| Graph::new());
                        let mut merged = knowledge_mapper::graph::GraphData::default();
                        for (range, base_line) in chunk_text_for_ingestion(&content, 3000) {
                            let rep = knowledge_mapper::parser::extract_graph_data_diagnosed_at(&content[range.clone()], &doc_id, base_line, range.start);
                            merged.entities.extend(rep.graph_data.entities);
                            merged.relationships.extend(rep.graph_data.relationships);
                        }
                        graph.upsert_document_data(doc_id.clone(), title, content, merged);
                        let _ = graph.save_to_file(&path);
                        serde_json::json!({ "ok": true, "doc_id": doc_id, "nodes": graph.nodes.len(), "edges": graph.edges.len() }).to_string()
                    }
                    _ => serde_json::json!({ "error": format!("Unknown tool: {}", name) }).to_string()
                };
                serde_json::json!({ "content": [{ "type": "text", "text": text }] })
            }
            _ => serde_json::json!({})
        };

        let resp = serde_json::json!({ "jsonrpc": "2.0", "id": id, "result": result });
        let _ = writeln!(stdout, "{}", resp);
        let _ = stdout.flush();
    }
}

fn main() -> Result<(), eframe::Error> {
    let cli_args: Vec<String> = std::env::args().skip(1).collect();
    let has_tui = cli_args.iter().any(|a| a == "--tui");
    let has_mcp = cli_args.iter().any(|a| a == "--mcp");
    if has_tui && has_mcp {
        eprintln!("Error: --tui and --mcp are mutually exclusive.");
        std::process::exit(2);
    }
    if has_tui {
        if let Err(e) = tui::run_tui() {
            eprintln!("TUI error: {}", e);
            std::process::exit(1);
        }
        return Ok(());
    }
    if has_mcp {
        run_mcp_stdio();
        return Ok(());
    }
    if cli_args.first().map(String::as_str) == Some("verify") {
        let path = cli_args.get(1).map(std::path::PathBuf::from).unwrap_or_else(Graph::default_storage_path);
        let graph = Graph::load_from_file(&path).unwrap_or_else(|e| {
            eprintln!("Failed to load {}: {}", path.display(), e);
            std::process::exit(1);
        });
        let (checked, errors) = graph.verify();
        println!("Verified {} spans in {}: {} errors", checked, path.display(), errors.len());
        for err in &errors { eprintln!("  - {}", err); }
        if !errors.is_empty() { std::process::exit(1); }
        return Ok(());
    }
    if std::env::args().nth(1).as_deref() == Some("--ingest") {
        use std::io::Read;
        let mut raw = String::new();
        std::io::stdin().read_to_string(&mut raw).expect("stdin read failed");
        let v: serde_json::Value = serde_json::from_str(&raw).expect("invalid JSON");
        let doc_id = v["doc_id"].as_str().unwrap_or("mcp-doc").to_string();
        let title = v["title"].as_str().unwrap_or(&doc_id).to_string();
        let content = v["content"].as_str().unwrap_or("").to_string();
        let path = Graph::default_storage_path();
        let mut graph = Graph::load_from_file(&path).unwrap_or_else(|_| Graph::new());
        let mut merged = knowledge_mapper::graph::GraphData::default();
        for (range, base_line) in chunk_text_for_ingestion(&content, 3000) {
            let rep = knowledge_mapper::parser::extract_graph_data_diagnosed_at(&content[range.clone()], &doc_id, base_line, range.start);
            merged.entities.extend(rep.graph_data.entities);
            merged.relationships.extend(rep.graph_data.relationships);
        }
        graph.upsert_document_data(doc_id.clone(), title, content, merged);
        graph.save_to_file(&path).expect("failed to save graph.json");
        println!("{{\"ok\":true,\"doc_id\":\"{}\",\"nodes\":{},\"edges\":{}}}", doc_id, graph.nodes.len(), graph.edges.len());
        return Ok(());
    }
    let mut viewport = egui::ViewportBuilder::default().with_inner_size([1240.0, 800.0]);

    // Load custom app icon so macOS Dock and window show the official icon rather than egui's default 'e'
    let icon_bytes = include_bytes!("../assets/icon_1024.png");
    if let Ok(img) = image::load_from_memory(icon_bytes) {
        let rgba = img.into_rgba8();
        let (w, h) = rgba.dimensions();
        let icon_data = egui::IconData {
            rgba: rgba.into_raw(),
            width: w,
            height: h,
        };
        viewport = viewport.with_icon(icon_data);
    }

    let options = eframe::NativeOptions {
        viewport,
        ..Default::default()
    };
    eframe::run_native(
        "Cognitive Mediator",
        options,
        Box::new(|cc| {
            apply_macos27_theme(&cc.egui_ctx);
            Ok(Box::<KnowledgeMapperApp>::default())
        }),
    )
}

fn glass_card_frame() -> egui::Frame {
    egui::Frame::none()
        .fill(egui::Color32::from_rgba_unmultiplied(28, 32, 42, 225))
        .rounding(egui::Rounding::same(16.0))
        .inner_margin(egui::Margin::same(14.0))
        .stroke(egui::Stroke::new(
            1.0_f32,
            egui::Color32::from_rgba_unmultiplied(255, 255, 255, 26),
        ))
        .shadow(egui::Shadow {
            offset: egui::vec2(0.0, 6.0),
            blur: 18.0,
            spread: 0.0,
            color: egui::Color32::from_rgba_unmultiplied(0, 0, 0, 90),
        })
}

fn pill_badge(ui: &mut egui::Ui, text: &str, fill: egui::Color32, text_color: egui::Color32) {
    egui::Frame::none()
        .fill(fill)
        .rounding(egui::Rounding::same(99.0))
        .inner_margin(egui::Margin::symmetric(10.0, 4.0))
        .show(ui, |ui| {
            ui.label(egui::RichText::new(text).size(12.0).strong().color(text_color));
        });
}

fn segmented_tab(
    ui: &mut egui::Ui,
    current: &mut RightTab,
    target: RightTab,
    label: &str,
) {
    let selected = *current == target;
    let fill = if selected {
        egui::Color32::from_rgb(10, 132, 255)
    } else {
        egui::Color32::TRANSPARENT
    };
    let text_color = if selected {
        egui::Color32::WHITE
    } else {
        egui::Color32::from_gray(190)
    };
    let btn = egui::Button::new(egui::RichText::new(label).size(12.5).strong().color(text_color))
        .fill(fill)
        .stroke(egui::Stroke::NONE)
        .rounding(egui::Rounding::same(10.0));
    if ui.add(btn).clicked() {
        *current = target;
    }
}

fn apply_macos27_theme(ctx: &egui::Context) {
    ctx.set_theme(egui::Theme::Dark);
    load_system_fonts(ctx);
    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = egui::vec2(10.0, 8.0);
    style.spacing.window_margin = egui::Margin::same(14.0);
    style.spacing.button_padding = egui::vec2(12.0, 6.0);

    let mut visuals = egui::Visuals::dark();
    visuals.window_fill = egui::Color32::from_rgb(18, 20, 27);
    visuals.panel_fill = egui::Color32::from_rgb(18, 20, 27);
    visuals.extreme_bg_color = egui::Color32::from_rgb(13, 15, 21);
    visuals.faint_bg_color = egui::Color32::from_rgba_unmultiplied(255, 255, 255, 10);

    let glass_rounding = egui::Rounding::same(12.0);
    let control_rounding = egui::Rounding::same(9.0);
    visuals.window_rounding = glass_rounding;
    visuals.menu_rounding = glass_rounding;

    let hairline = egui::Stroke::new(1.0_f32, egui::Color32::from_rgba_unmultiplied(255, 255, 255, 26));
    visuals.widgets.noninteractive.bg_fill = egui::Color32::from_rgba_unmultiplied(30, 34, 44, 215);
    visuals.widgets.noninteractive.bg_stroke = hairline;
    visuals.widgets.noninteractive.rounding = glass_rounding;

    visuals.widgets.inactive.bg_fill = egui::Color32::from_rgba_unmultiplied(44, 49, 63, 210);
    visuals.widgets.inactive.bg_stroke = hairline;
    visuals.widgets.inactive.rounding = control_rounding;

    visuals.widgets.hovered.bg_fill = egui::Color32::from_rgba_unmultiplied(62, 70, 90, 235);
    visuals.widgets.hovered.bg_stroke =
        egui::Stroke::new(1.0_f32, egui::Color32::from_rgba_unmultiplied(120, 175, 255, 110));
    visuals.widgets.hovered.rounding = control_rounding;

    visuals.widgets.active.bg_fill = egui::Color32::from_rgb(10, 132, 255);
    visuals.widgets.active.rounding = control_rounding;
    visuals.selection.bg_fill = egui::Color32::from_rgba_unmultiplied(10, 132, 255, 175);
    visuals.selection.stroke = egui::Stroke::new(1.0_f32, egui::Color32::from_rgb(90, 175, 255));

    style.visuals = visuals;
    ctx.set_style(style);
    ctx.set_visuals(ctx.style().visuals.clone());
}

fn load_system_fonts(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let prop_candidates = [
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
    ];
    for path in prop_candidates {
        if let Ok(bytes) = std::fs::read(path) {
            fonts
                .font_data
                .insert("macos_sans".to_string(), egui::FontData::from_owned(bytes));
            fonts
                .families
                .entry(egui::FontFamily::Proportional)
                .or_default()
                .insert(0, "macos_sans".to_string());
            break;
        }
    }
    if let Ok(bytes) = std::fs::read("/System/Library/Fonts/Menlo.ttc") {
        fonts
            .font_data
            .insert("macos_mono".to_string(), egui::FontData::from_owned(bytes));
        fonts
            .families
            .entry(egui::FontFamily::Monospace)
            .or_default()
            .insert(0, "macos_mono".to_string());
    }
    ctx.set_fonts(fonts);
}

fn extract_pdf_text_lossy(bytes: &[u8]) -> String {
    let raw = String::from_utf8_lossy(bytes);
    let mut out = String::new();
    let mut in_parens = false;
    let mut escaped = false;
    for ch in raw.chars() {
        if in_parens {
            if escaped {
                out.push(ch);
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == ')' {
                in_parens = false;
                out.push(' ');
            } else if !ch.is_control() {
                out.push(ch);
            }
        } else if ch == '(' {
            in_parens = true;
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}
