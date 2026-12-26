use crate::graph::{
    Edge as CoreEdge, Graph as CoreGraph, Node as CoreNode, SourceSpan as CoreSourceSpan,
};
use crate::parser::{
    chunk_text_for_ingestion, extract_graph_data_diagnosed_at, extract_with_config, shift_report,
    ExtractorBackend as CoreExtractorBackend, ExtractorConfig as CoreExtractorConfig,
};
use crate::query::{query_knowledge_graph, search_graph, QueryError as CoreQueryError};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SourceSpanBridge {
    pub doc_id: String,
    pub line: u64,
    pub start: u64,
    pub end: u64,
    pub excerpt: String,
}

impl From<&CoreSourceSpan> for SourceSpanBridge {
    fn from(s: &CoreSourceSpan) -> Self {
        Self {
            doc_id: s.doc_id.clone(),
            line: s.line as u64,
            start: s.start as u64,
            end: s.end as u64,
            excerpt: s.excerpt.clone(),
        }
    }
}

impl From<SourceSpanBridge> for CoreSourceSpan {
    fn from(s: SourceSpanBridge) -> Self {
        Self {
            doc_id: s.doc_id,
            line: s.line as usize,
            start: s.start as usize,
            end: s.end as usize,
            excerpt: s.excerpt,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NodeBridge {
    pub id: String,
    pub label: String,
    pub kind: Option<String>,
    pub aliases: Vec<String>,
    pub attributions: Vec<SourceSpanBridge>,
}

impl From<&CoreNode> for NodeBridge {
    fn from(n: &CoreNode) -> Self {
        Self {
            id: n.id.clone(),
            label: n.label.clone(),
            kind: n.kind.clone(),
            aliases: n.aliases.clone(),
            attributions: n.attributions.iter().map(SourceSpanBridge::from).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EdgeBridge {
    pub from: String,
    pub to: String,
    pub relation: String,
    pub attributions: Vec<SourceSpanBridge>,
}

impl From<&CoreEdge> for EdgeBridge {
    fn from(e: &CoreEdge) -> Self {
        Self {
            from: e.from.clone(),
            to: e.to.clone(),
            relation: e.relation.clone(),
            attributions: e.attributions.iter().map(SourceSpanBridge::from).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MatchedTripleBridge {
    pub source: String,
    pub relation: String,
    pub target: String,
    pub attributions: Vec<SourceSpanBridge>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QueryTraceBridge {
    pub answer: String,
    pub trace_path: Vec<SourceSpanBridge>,
    pub matched_nodes: Vec<String>,
    pub matched_triples: Vec<MatchedTripleBridge>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NodeSearchHitBridge {
    pub node_id: String,
    pub label: String,
    pub kind: Option<String>,
    pub score: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EdgeSearchHitBridge {
    pub source_id: String,
    pub target_id: String,
    pub relation: String,
    pub score: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct SearchResultsBridge {
    pub nodes: Vec<NodeSearchHitBridge>,
    pub edges: Vec<EdgeSearchHitBridge>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TextChunkBridge {
    pub text: String,
    pub base_line: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtractionStatsBridge {
    pub entity_count: u64,
    pub relationship_count: u64,
    pub sentence_count: u64,
    pub clause_count: u64,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ExtractorBackendBridge {
    Deterministic,
    PureMlx,
    Ollama,
}

impl From<ExtractorBackendBridge> for CoreExtractorBackend {
    fn from(b: ExtractorBackendBridge) -> Self {
        match b {
            ExtractorBackendBridge::Deterministic => CoreExtractorBackend::Deterministic,
            ExtractorBackendBridge::PureMlx => CoreExtractorBackend::PureMlx,
            ExtractorBackendBridge::Ollama => CoreExtractorBackend::Ollama,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtractorConfigBridge {
    pub backend: ExtractorBackendBridge,
    pub endpoint: String,
    pub model: String,
    pub mlx_model_path: String,
}

impl From<ExtractorConfigBridge> for CoreExtractorConfig {
    fn from(c: ExtractorConfigBridge) -> Self {
        Self {
            backend: c.backend.into(),
            use_ollama: c.backend == ExtractorBackendBridge::Ollama,
            endpoint: c.endpoint,
            model: c.model,
            mlx_model_path: c.mlx_model_path,
        }
    }
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    #[error("Empty query: question cannot be blank")]
    EmptyQuery,
    #[error("Not found: {0}")]
    NotFound(String),
    #[error("Missing entity: {entity}. Suggestion: {suggestion}")]
    MissingEntity { entity: String, suggestion: String },
    #[error("Ambiguous relationship in query '{query}': {candidates:?}")]
    AmbiguousRelationship {
        query: String,
        candidates: Vec<String>,
    },
    #[error("Internal error: {0}")]
    Internal(String),
}

impl From<CoreQueryError> for FfiError {
    fn from(err: CoreQueryError) -> Self {
        match err {
            CoreQueryError::EmptyQuery => FfiError::EmptyQuery,
            CoreQueryError::NotFound(q) => FfiError::NotFound(q),
            CoreQueryError::MissingEntity { entity, suggestion } => {
                FfiError::MissingEntity { entity, suggestion }
            }
            CoreQueryError::AmbiguousRelationship { query, candidates } => {
                FfiError::AmbiguousRelationship { query, candidates }
            }
            CoreQueryError::SerializationError(e) => FfiError::Internal(e),
        }
    }
}

/// Thread-safe Swift-accessible Knowledge Graph Engine.
#[derive(uniffi::Object)]
pub struct KnowledgeGraphEngine {
    inner: Mutex<CoreGraph>,
}

#[uniffi::export]
impl KnowledgeGraphEngine {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(CoreGraph::new()),
        })
    }

    /// Load or restore graph from a JSON string.
    #[uniffi::constructor]
    pub fn from_json(json: String) -> Result<Arc<Self>, FfiError> {
        let graph: CoreGraph = serde_json::from_str(&json)
            .map_err(|e| FfiError::Internal(format!("Failed to parse graph JSON: {e}")))?;
        Ok(Arc::new(Self {
            inner: Mutex::new(graph),
        }))
    }

    /// Ingests a raw text document, runs extraction, and integrates into the graph.
    pub fn ingest_document(
        &self,
        doc_id: String,
        title: String,
        content: String,
        config: Option<ExtractorConfigBridge>,
    ) -> Result<ExtractionStatsBridge, FfiError> {
        let chunks = chunk_text_for_ingestion(&content, 1200);
        let mut total_entities = 0u64;
        let mut total_relationships = 0u64;
        let mut total_sentences = 0u64;
        let mut total_clauses = 0u64;
        let mut all_warnings = Vec::new();

        let mut combined_data = crate::graph::GraphData::default();

        for (chunk, base_line) in chunks {
            let report = if let Some(ref cfg) = config {
                let core_cfg: CoreExtractorConfig = cfg.clone().into();
                shift_report(
                    extract_with_config(&content[chunk.clone()], &doc_id, base_line, &core_cfg),
                    chunk.start,
                )
            } else {
                extract_graph_data_diagnosed_at(
                    &content[chunk.clone()],
                    &doc_id,
                    base_line,
                    chunk.start,
                )
            };

            total_entities += report.graph_data.entities.len() as u64;
            total_relationships += report.graph_data.relationships.len() as u64;
            total_sentences += report.sentence_count as u64;
            total_clauses += report.clause_count as u64;
            all_warnings.extend(report.warnings);

            combined_data.entities.extend(report.graph_data.entities);
            combined_data
                .relationships
                .extend(report.graph_data.relationships);
        }

        let mut graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        graph.upsert_document_data(&doc_id, &title, &content, combined_data);

        Ok(ExtractionStatsBridge {
            entity_count: total_entities,
            relationship_count: total_relationships,
            sentence_count: total_sentences,
            clause_count: total_clauses,
            warnings: all_warnings,
        })
    }

    /// Queries the knowledge graph and returns an answer accompanied by the full verification trace.
    pub fn query(&self, question: String) -> Result<QueryTraceBridge, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        let trace = query_knowledge_graph(&graph, &question)?;

        Ok(QueryTraceBridge {
            answer: trace.answer,
            trace_path: trace
                .trace_path
                .iter()
                .map(SourceSpanBridge::from)
                .collect(),
            matched_nodes: trace.matched_nodes,
            matched_triples: trace
                .matched_triples
                .into_iter()
                .map(|t| MatchedTripleBridge {
                    source: t.source,
                    relation: t.relation,
                    target: t.target,
                    attributions: t.attributions.iter().map(SourceSpanBridge::from).collect(),
                })
                .collect(),
        })
    }

    /// Performs fuzzy/ranked keyword search on nodes and edges.
    pub fn search(&self, search_text: String) -> Result<SearchResultsBridge, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        let res = search_graph(&graph, &search_text);

        Ok(SearchResultsBridge {
            nodes: res
                .nodes
                .into_iter()
                .map(|n| NodeSearchHitBridge {
                    node_id: n.node_id,
                    label: n.label,
                    kind: n.kind,
                    score: n.score as u64,
                })
                .collect(),
            edges: res
                .edges
                .into_iter()
                .map(|e| EdgeSearchHitBridge {
                    source_id: e.source_id,
                    target_id: e.target_id,
                    relation: e.relation,
                    score: e.score as u64,
                })
                .collect(),
        })
    }

    /// Returns all canonical nodes in the graph for SwiftUI Canvas rendering.
    pub fn get_nodes(&self) -> Result<Vec<NodeBridge>, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        Ok(graph.nodes.iter().map(NodeBridge::from).collect())
    }

    /// Returns all canonical directed edges in the graph for SwiftUI Canvas rendering.
    pub fn get_edges(&self) -> Result<Vec<EdgeBridge>, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        Ok(graph.edges.iter().map(EdgeBridge::from).collect())
    }

    /// Removes a document and prunes its associated nodes and edges.
    pub fn remove_document(&self, doc_id: String) -> Result<(), FfiError> {
        let mut graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        graph.remove_document(&doc_id);
        Ok(())
    }

    /// Clears the entire graph.
    pub fn clear(&self) -> Result<(), FfiError> {
        let mut graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        *graph = CoreGraph::new();
        Ok(())
    }

    /// Exports the graph as JSON.
    pub fn export_json(&self) -> Result<String, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        serde_json::to_string_pretty(&*graph)
            .map_err(|e| FfiError::Internal(format!("Failed to serialize graph: {e}")))
    }

    /// Returns summary counts: (documents, nodes, edges).
    pub fn summary_counts(&self) -> Result<Vec<u64>, FfiError> {
        let graph = self
            .inner
            .lock()
            .map_err(|e| FfiError::Internal(e.to_string()))?;
        Ok(vec![
            graph.documents.len() as u64,
            graph.nodes.len() as u64,
            graph.edges.len() as u64,
        ])
    }
}

/// Standalone helper to chunk raw text for chunked ingestion or previewing.
#[uniffi::export]
pub fn split_text_chunks(text: String, target_chars: u64) -> Vec<TextChunkBridge> {
    chunk_text_for_ingestion(&text, target_chars as usize)
        .into_iter()
        .map(|(t, line)| TextChunkBridge {
            text: text[t.clone()].to_string(),
            base_line: line as u64,
        })
        .collect()
}

/// Merges an app graph snapshot into the shared `graph.json`; see [`CoreGraph::merge_into_store`].
#[uniffi::export]
pub fn merge_graph_into_store(
    app_graph_json: String,
    store_path: String,
    removed_doc_ids: Vec<String>,
    wipe_unmanaged: bool,
) -> Result<(), FfiError> {
    let app = CoreGraph::from_json(&app_graph_json)
        .map_err(|e| FfiError::Internal(format!("Failed to parse graph JSON: {e}")))?;
    CoreGraph::merge_into_store(
        std::path::Path::new(&store_path),
        app,
        &removed_doc_ids,
        wipe_unmanaged,
    )
    .map_err(FfiError::Internal)
}

/// Standalone helper to auto-detect MLX model paths on macOS.
#[uniffi::export]
pub fn detect_mlx_model_path() -> Option<String> {
    CoreExtractorConfig::auto_detect_mlx_path()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    struct Store(PathBuf);

    impl Store {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("km-ffi-{}-{}", std::process::id(), name));
            let _ = std::fs::remove_dir_all(&dir);
            Store(dir)
        }
        fn path(&self) -> PathBuf {
            self.0.join("graph.json")
        }
        fn sync(
            &self,
            app: &Arc<KnowledgeGraphEngine>,
            removed: &[&str],
            wipe: bool,
        ) -> Result<(), FfiError> {
            merge_graph_into_store(
                app.export_json().unwrap(),
                self.path().to_string_lossy().into_owned(),
                removed.iter().map(|s| s.to_string()).collect(),
                wipe,
            )
        }
        fn load(&self) -> CoreGraph {
            CoreGraph::load_from_file(self.path()).unwrap()
        }
    }

    impl Drop for Store {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const MCP: &str = "Acme Corporation acquired Beta Labs.\n";
    const APP: &str = "Alice Johnson works at Acme Corporation.\n";

    fn engine(docs: &[(&str, &str)]) -> Arc<KnowledgeGraphEngine> {
        let engine = KnowledgeGraphEngine::new();
        for (id, text) in docs {
            engine
                .ingest_document(id.to_string(), id.to_string(), text.to_string(), None)
                .unwrap();
        }
        engine
    }

    fn doc_ids(graph: &CoreGraph) -> Vec<&str> {
        graph.documents.keys().map(String::as_str).collect()
    }

    /// Every attribution belonging to `doc_id`, sorted.
    fn spans(graph: &CoreGraph, doc_id: &str) -> Vec<String> {
        let nodes = graph
            .nodes
            .iter()
            .flat_map(|n| n.attributions.iter().map(move |s| (n.id.clone(), s)));
        let edges = graph.edges.iter().flat_map(|e| {
            e.attributions
                .iter()
                .map(move |s| (format!("{} {} {}", e.from, e.relation, e.to), s))
        });
        let mut out: Vec<String> = nodes
            .chain(edges)
            .filter(|(_, s)| s.doc_id == doc_id)
            .map(|(owner, s)| format!("{owner} {}..{} {}", s.start, s.end, s.excerpt))
            .collect();
        out.sort();
        out
    }

    /// A store holding one document ingested outside the app.
    fn seeded(name: &str) -> (Store, Vec<String>) {
        let store = Store::new(name);
        store.sync(&engine(&[("mcp", MCP)]), &[], false).unwrap();
        let before = spans(&store.load(), "mcp");
        assert!(!before.is_empty());
        (store, before)
    }

    #[test]
    fn app_save_preserves_mcp_document() {
        let (store, mcp) = seeded("preserve");
        store.sync(&engine(&[("app", APP)]), &[], false).unwrap();
        let graph = store.load();
        assert_eq!(doc_ids(&graph), ["app", "mcp"]);
        assert_eq!(spans(&graph, "mcp"), mcp);
        let shared = graph.find_node("Acme Corporation").unwrap();
        for id in ["app", "mcp"] {
            assert!(shared.attributions.iter().any(|s| s.doc_id == id), "{id}");
        }
        assert_eq!(graph.verify().1, Vec::<String>::new());
    }

    #[test]
    fn app_update_replaces_only_that_documents_spans() {
        let (store, mcp) = seeded("update");
        store
            .sync(
                &engine(&[
                    ("app", APP),
                    ("other", "Carol Smith founded Delta Works.\n"),
                ]),
                &[],
                false,
            )
            .unwrap();
        let other = spans(&store.load(), "other");
        let updated = engine(&[
            ("app", "Bob Stone founded Gamma Industries.\n"),
            ("other", "Carol Smith founded Delta Works.\n"),
        ]);
        store.sync(&updated, &[], false).unwrap();
        let graph = store.load();
        assert_eq!(spans(&graph, "mcp"), mcp);
        assert_eq!(spans(&graph, "other"), other);
        assert!(spans(&graph, "app").iter().all(|s| !s.contains("Alice")));
        assert!(graph.find_node("Alice Johnson").is_none());
        assert!(graph.find_node("Bob Stone").is_some());
        assert_eq!(graph.verify().1, Vec::<String>::new());
    }

    #[test]
    fn removing_a_document_drops_only_that_document() {
        let (store, mcp) = seeded("remove");
        store
            .sync(
                &engine(&[("app", APP), ("keep", "Carol Smith founded Delta Works.\n")]),
                &[],
                false,
            )
            .unwrap();
        store
            .sync(
                &engine(&[("keep", "Carol Smith founded Delta Works.\n")]),
                &["app"],
                false,
            )
            .unwrap();
        let graph = store.load();
        assert_eq!(doc_ids(&graph), ["keep", "mcp"]);
        assert_eq!(spans(&graph, "mcp"), mcp);
        assert!(spans(&graph, "app").is_empty());
        assert!(graph.find_node("Alice Johnson").is_none());
    }

    #[test]
    fn clearing_keeps_mcp_documents_unless_wiped() {
        let (store, mcp) = seeded("clear");
        store.sync(&engine(&[("app", APP)]), &[], false).unwrap();
        store.sync(&engine(&[]), &["app"], false).unwrap();
        assert_eq!(doc_ids(&store.load()), ["mcp"]);
        assert_eq!(spans(&store.load(), "mcp"), mcp);
        store.sync(&engine(&[]), &[], true).unwrap();
        assert_eq!(store.load(), CoreGraph::new());
    }

    #[test]
    fn unchanged_save_does_not_rewrite_the_store() {
        let (store, _) = seeded("unchanged");
        let app = engine(&[("app", APP)]);
        store.sync(&app, &[], false).unwrap();
        let backup = store.path().with_extension("json.bak");
        let _ = std::fs::remove_file(&backup);
        store.sync(&app, &[], false).unwrap();
        assert!(!backup.exists());
    }

    #[test]
    fn corrupt_store_is_not_overwritten() {
        let store = Store::new("corrupt");
        std::fs::create_dir_all(&store.0).unwrap();
        std::fs::write(store.path(), "{not json").unwrap();
        for wipe in [false, true] {
            let err = store
                .sync(&engine(&[("app", APP)]), &["mcp"], wipe)
                .unwrap_err();
            assert!(err.to_string().contains("left untouched"), "{err}");
            assert_eq!(std::fs::read_to_string(store.path()).unwrap(), "{not json");
        }
    }
}
