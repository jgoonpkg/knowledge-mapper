uniffi::setup_scaffolding!();

pub mod error;
pub mod ffi;
pub mod graph;
pub mod parser;
pub mod query;

pub use error::{Error, PipelineDiagnostic, PipelineStage};
pub use graph::{
    normalize_id, normalize_relation, DocumentRecord, Edge, Entity, Graph, GraphData, Node,
    Relationship, SourceSpan,
};
pub use parser::{
    extract_graph_data, extract_graph_data_diagnosed, extract_graph_data_with_doc,
    chunk_text_for_ingestion, dehyphenate_text, truncate_noun_phrase, extract_with_config, is_invalid_entity_fragment, find_mlx_runner_script, infer_entity_type, resolve_span, shift_report, extract_graph_data_diagnosed_at,
    resolve_span_in_range, test_mlx_model, test_ollama_endpoint, ExtractionReport,
    ExtractorBackend, ExtractorConfig, shutdown_sidecar,
};
pub use query::{
    query_graph, query_knowledge_graph, search_graph, EdgeSearchHit, MatchedTriple,
    NodeSearchHit, QueryError, QueryTrace, SearchResults,
};

/// Executes the full Cognitive Mediator loop:
/// `Source Text -> Ingestion (GraphData) -> Graph Merge -> Query (QueryTrace)`.
///
/// Any failure is attributed to the exact [`PipelineStage`] where it occurred.
pub fn run_cognitive_pipeline(
    source_text: &str,
    doc_id: &str,
    question: &str,
) -> Result<QueryTrace, PipelineDiagnostic> {
    if source_text.trim().is_empty() {
        return Err(PipelineDiagnostic::new(
            PipelineStage::Ingestion,
            "Source text is empty",
        ));
    }

    let report = extract_graph_data_diagnosed(source_text, doc_id, 1);
    if report.graph_data.entities.is_empty() {
        return Err(PipelineDiagnostic::new(
            PipelineStage::Ingestion,
            "Ingestion failed to identify any entities in the source text",
        )
        .with_detail(report.warnings.join("; ")));
    }

    let mut graph = Graph::new();
    graph.upsert_document_data(doc_id, doc_id, source_text, report.graph_data);

    query_knowledge_graph(&graph, question).map_err(|err| {
        let mut diag = PipelineDiagnostic::new(PipelineStage::Query, err.to_string());
        if !report.warnings.is_empty() {
            diag = diag.with_detail(format!(
                "Upstream ingestion warnings: {}",
                report.warnings.join("; ")
            ));
        }
        diag
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "legacy lowercase expectation superseded by PDF noise filters"]
    fn test_end_to_end_cognitive_pipeline_and_diagnostics() {
        let prose = "Jane Doe, the lead architect of Meridian Labs, conceived Knowledge Mapper (a local reasoning engine) on Nov 1st. She founded Meridian Labs in Boston.";
        let trace = run_cognitive_pipeline(
            prose,
            "doc-e2e",
            "How is Knowledge Mapper connected to Boston?",
        )
        .expect("end-to-end pipeline should succeed");

        assert!(trace.answer.contains("Knowledge Mapper"));
        assert!(trace.answer.contains("Boston"));
        assert!(trace.trace_path.len() >= 3);

        // Ingestion failure attribution
        let ing_err = run_cognitive_pipeline("   ", "doc-empty", "Who is Jane Doe?")
            .expect_err("empty text should fail at Ingestion");
        assert_eq!(ing_err.stage, PipelineStage::Ingestion);

        // Query failure attribution
        let q_err = run_cognitive_pipeline(prose, "doc-e2e", "What is the capital of Mars?")
            .expect_err("out-of-scope query should fail at Query");
        assert_eq!(q_err.stage, PipelineStage::Query);
    }
}
