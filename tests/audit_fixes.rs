//! Each test failed before its fix: evidence that was dropped, revived or cited in the wrong place.

use knowledge_mapper::graph::{resolve_span, Edge, SourceSpan};
use knowledge_mapper::{extract_graph_data_diagnosed, query_knowledge_graph, Graph};

fn add(graph: &mut Graph, id: &str, text: &str) {
    let data = extract_graph_data_diagnosed(text, id, 1).graph_data;
    graph.upsert_document_data(id, id, text, data);
}

fn graph(text: &str) -> Graph {
    let mut g = Graph::new();
    add(&mut g, "d", text);
    g
}

fn lines(spans: &[SourceSpan]) -> Vec<usize> {
    spans.iter().map(|s| s.line).collect()
}

fn temp(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("km-audit-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("graph.json")
}

#[test]
fn every_line_that_states_a_fact_is_kept() {
    let g = graph("Mara Vellin founded Quillfen Orchard.\nMara Vellin founded Quillfen Orchard.\nMara Vellin manages Quillfen Orchard.");
    assert_eq!(
        lines(&g.find_node("Mara Vellin").unwrap().attributions),
        [1, 2, 3]
    );
    let founded = g.edges.iter().find(|e| e.relation == "FOUNDED").unwrap();
    assert_eq!(lines(&founded.attributions), [1, 2]);
    assert!(g.verify().1.is_empty());
}

#[test]
fn windows_line_endings_give_the_same_graph() {
    let unix = "Copyright © 2024 Acme\n\nMara Vellin founded Quillfen Orchard.\n\nShe manages Harrowgate Cannery.\n\nInes Coldwater leads Brisk Hollow";
    let facts = |text: &str| -> Vec<(String, String, String)> {
        graph(text)
            .edges
            .into_iter()
            .map(|e| (e.from, e.relation, e.to))
            .collect()
    };
    assert!(!facts(unix).is_empty());
    assert_eq!(facts(&unix.replace('\n', "\r\n")), facts(unix));
}

#[test]
fn a_name_is_cited_where_it_stands_as_a_word() {
    let span = knowledge_mapper::resolve_span("Zorbanite and the Zorban differ.", "Zorban", 1);
    assert_eq!(span.start, 18, "{span:?}");
}

#[test]
fn an_edit_does_not_revive_citations_of_a_removed_document() {
    let path = temp("revive");
    let (mut base, mut mine) = (Graph::new(), Graph::new());
    add(
        &mut mine,
        "gone",
        "Alice Johnson works at Acme Corporation.",
    );
    add(&mut mine, "kept", "Alice Johnson founded Globex.");
    mine.save_over(&path, &mut base).unwrap();

    let mut theirs = Graph::load_from_file(&path).unwrap();
    theirs.remove_document("gone");
    theirs.save_to_file(&path).unwrap();

    assert!(mine.rename_node("acme_corporation", "Acme"));
    assert!(mine.rename_node("alice_johnson", "Alice J."));
    mine.save_over(&path, &mut base).unwrap();

    assert_eq!(mine.verify().1, Vec::<String>::new());
    assert!(mine.find_node("acme_corporation").is_none());
    let alice = mine.find_node("alice_johnson").unwrap();
    assert_eq!(alice.label, "Alice J.");
    assert!(alice.attributions.iter().all(|s| s.doc_id == "kept"));
}

#[test]
fn a_third_document_that_disagrees_is_not_hidden() {
    let mut g = Graph::new();
    add(
        &mut g,
        "a",
        "A widget is a small brass gear.\n\nA widget is a part of a clock.",
    );
    add(&mut g, "b", "A widget is a large steel lever.");
    add(&mut g, "c", "A widget refers to software parts.");
    let trace = query_knowledge_graph(&g, "What is a widget?").unwrap();
    for said in ["brass gear", "steel lever", "software parts"] {
        assert!(trace.answer.contains(said), "{}", trace.answer);
    }
    for doc in ["a", "b", "c"] {
        assert!(trace.trace_path.iter().any(|s| s.doc_id == doc));
    }
}

#[test]
fn the_sentence_that_states_a_fact_is_its_first_evidence() {
    let mentions = "Harrowgate Cannery opened.\n".repeat(8);
    let g = graph(&format!(
        "{mentions}Harrowgate Cannery produces Lantern Preserves."
    ));
    let trace = query_knowledge_graph(&g, "What does Harrowgate Cannery produce?").unwrap();
    assert_eq!(trace.trace_path[0].line, 9, "{:?}", trace.trace_path);
}

#[test]
fn verify_reports_wrong_lines_and_links_to_nothing() {
    let mut g = graph("Mara Vellin founded Quillfen Orchard.");
    assert!(g.verify().1.is_empty());
    g.nodes[0].attributions[0].line = 7;
    assert_eq!(g.verify().1.len(), 1);
    let mut stray = Edge::new("Mara Vellin", "OWNS", "Nowhere");
    stray.attributions = g.edges[0].attributions.clone();
    g.edges.push(stray);
    assert_eq!(g.verify().1.len(), 2);
}

#[test]
fn removing_a_document_after_a_plural_merge_keeps_only_real_evidence() {
    let mut g = Graph::new();
    add(
        &mut g,
        "a",
        "The gasket is a rubber seal.\nGaskets contain rubber.",
    );
    add(&mut g, "b", "The gasket is a metal ring.");
    assert!(g.remove_document("a"));
    let gasket = g.find_node("gasket").unwrap();
    assert!(gasket.attributions.iter().all(|s| s.doc_id == "b"));
    for span in &gasket.attributions {
        assert!(resolve_span(&g, span, 0).is_ok());
    }
}

const MANUAL: &str = "Zoom in and create a Warp Marker on the downbeat.\n\n9.2.3 Warp Markers\nWarp Markers let you lock a specific point in a sample to a place in the timeline.\n\nWarp Markers are automatically saved with the Set.\n";

#[test]
fn saying_what_a_thing_lets_you_do_defines_it() {
    let trace = query_knowledge_graph(&graph(MANUAL), "What is a Warp Marker?").unwrap();
    assert!(
        trace.answer.starts_with("Warp Markers let you lock"),
        "{}",
        trace.answer
    );
    assert_eq!(trace.trace_path[0].line, 4);
    let rest = lines(&trace.trace_path[1..]);
    assert!(rest.contains(&1) && rest.contains(&6), "{rest:?}");
}

#[test]
fn a_plain_definition_beats_what_a_thing_lets_you_do() {
    let g = graph("Quillpad allows you to draft text.\n\nQuillpad lets you revise text.\n\nQuillpad is a writing program.");
    let answer = query_knowledge_graph(&g, "What is Quillpad?")
        .unwrap()
        .answer;
    assert!(
        answer.starts_with("Quillpad is a writing program."),
        "{answer}"
    );
}

#[test]
fn quote_marks_do_not_change_a_question() {
    let g = graph(MANUAL);
    let plain = query_knowledge_graph(&g, "What is a Warp Marker?").unwrap();
    for asked in [
        "\"What is a Warp Marker?",
        "What is a “Warp Marker”?",
        "\"What is a Warp Marker?\"",
    ] {
        assert_eq!(
            query_knowledge_graph(&g, asked).unwrap().answer,
            plain.answer,
            "{asked}"
        );
    }
    assert!(query_knowledge_graph(&g, "\"\"").is_err());
}

#[test]
fn removing_a_document_spares_a_newer_version_saved_meanwhile() {
    let path = temp("newer");
    let (mut base, mut mine) = (Graph::new(), Graph::new());
    add(&mut mine, "a", "Alice Johnson works at Acme Corporation.");
    mine.save_over(&path, &mut base).unwrap();

    let mut theirs = Graph::load_from_file(&path).unwrap();
    add(&mut theirs, "a", "Bob Smith founded Globex.");
    theirs.save_to_file(&path).unwrap();

    mine.remove_document("a");
    mine.save_over(&path, &mut base).unwrap();

    assert!(mine.documents["a"].content.contains("Globex"));
    assert!(mine.find_node("Bob Smith").is_some());
    assert!(mine.find_node("Alice Johnson").is_none());
    assert!(mine.verify().1.is_empty());
}

#[test]
fn removing_a_document_leaves_uncited_items_alone() {
    let mut g = graph("Alice Johnson works at Acme Corporation.");
    for name in ["Hand Made", "Also Made", "Loner"] {
        g.add_node(knowledge_mapper::Node::new(name));
    }
    g.add_edge(Edge::new("Hand Made", "KNOWS", "Also Made"));
    g.remove_document("d");
    let left: Vec<&str> = g.nodes.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(left, ["hand_made", "also_made", "loner"]);
    assert_eq!(g.edges.len(), 1);
}

#[test]
fn an_entity_goes_with_the_last_fact_that_kept_it() {
    let mut g = Graph::new();
    add(&mut g, "one", "Acme Corporation opened.");
    add(&mut g, "two", "Alice Johnson works at Acme Corporation.");
    let acme = g.nodes.iter_mut().find(|n| n.id == "acme_corporation");
    acme.unwrap().attributions.retain(|s| s.doc_id == "one");
    g.remove_document("one");
    assert!(g.find_node("Acme Corporation").is_some());
    g.remove_document("two");
    assert!(g.nodes.is_empty(), "{:?}", g.nodes);
}

#[test]
fn a_newer_version_keeps_no_citation_of_the_one_i_removed() {
    let path = temp("stale");
    let (mut base, mut mine) = (Graph::new(), Graph::new());
    add(
        &mut mine,
        "x",
        "Intro line here.\nAlice Johnson works at Acme Corporation.",
    );
    add(&mut mine, "y", "Acme Corporation is located in Berlin.");
    mine.save_over(&path, &mut base).unwrap();
    let mut theirs = Graph::load_from_file(&path).unwrap();
    add(&mut theirs, "x", "Bob Smith founded Globex.");
    theirs.save_to_file(&path).unwrap();
    mine.remove_document("x");
    mine.save_over(&path, &mut base).unwrap();
    let (checked, errors) = mine.verify();
    assert!(checked > 0 && errors.is_empty(), "{errors:?}");
    assert!(mine.find_node("Alice Johnson").is_none());
    assert!(mine
        .find_node("Acme Corporation")
        .unwrap()
        .attributions
        .iter()
        .all(|s| s.doc_id == "y"));
    assert!(mine.find_node("Globex").is_some());
}
