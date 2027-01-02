//! Regressions for extraction, plural merging and definitional answers.
//! The subjects are deliberately unrelated: no rule may depend on a particular document.
use knowledge_mapper::graph::{Graph, GraphData};
use knowledge_mapper::parser::extract_graph_data_with_doc;
use knowledge_mapper::query::{query_knowledge_graph, QueryTrace};

fn graph(text: &str) -> Graph {
    let mut g = Graph::new();
    g.upsert_document_data("d", "d", text, extract_graph_data_with_doc(text, "d", 1));
    g
}

fn ask(g: &Graph, q: &str) -> QueryTrace {
    query_knowledge_graph(g, q).unwrap()
}

fn labels(data: &GraphData) -> Vec<(String, String, String)> {
    data.relationships
        .iter()
        .map(|r| (r.source.clone(), r.rel_type.clone(), r.target.clone()))
        .collect()
}

fn node_count(g: &Graph, ids: &[&str]) -> usize {
    g.nodes
        .iter()
        .filter(|n| ids.contains(&n.id.as_str()))
        .count()
}

#[test]
fn singular_and_plural_become_one_node() {
    let g = graph("The nurse covers the Chart. The binder contains the Charts.\nThe chef owns a Library. The guild owns Libraries.\nAnn builds a Box. Ben builds the Boxes.");
    for (one, many) in [
        ("chart", "charts"),
        ("library", "libraries"),
        ("box", "boxes"),
    ] {
        assert_eq!(node_count(&g, &[one, many]), 1, "{one}: {:?}", g.nodes);
        assert_eq!(g.find_node(many).map(|n| n.id.as_str()), Some(one));
    }
    assert!(g.edges.iter().all(|e| !["charts", "libraries", "boxes"]
        .iter()
        .any(|p| e.from == *p || e.to == *p)));
}

#[test]
fn a_capitalised_plural_name_stays_apart_from_the_common_word() {
    let g = graph("Acme develops Windows. The builder installs a window. Many people use Windows daily. Each room contains a window.");
    assert_eq!(node_count(&g, &["window", "windows"]), 2, "{:?}", g.nodes);
}

#[test]
fn plurals_from_different_documents_are_not_merged() {
    let mut g = Graph::new();
    for (id, text) in [
        ("a", "The nurse covers the Chart."),
        ("b", "The binder contains the Charts."),
    ] {
        g.upsert_document_data(id, id, text, extract_graph_data_with_doc(text, id, 1));
    }
    assert_eq!(node_count(&g, &["chart", "charts"]), 2);
}

#[test]
fn queries_match_ies_and_y_both_ways() {
    let g = graph("The city owns the Library.");
    assert!(ask(&g, "What does the city own about libraries?")
        .matched_nodes
        .contains(&"library".to_string()));
    let g = graph("The city owns the Libraries.");
    assert!(ask(&g, "Tell me about the library")
        .matched_nodes
        .contains(&"libraries".to_string()));
}

#[test]
fn legal_boilerplate_makes_no_facts() {
    let text = "Bluefin, the Bluefin Logo, the Reef logo are trademarks of Bluefin AG. Orchard is a registered trademark of Pear Inc,\nand Lattice, the Lattice Logo, is used under license from Mesh GmbH.\nCopyright © 2024 Bluefin AG. All rights reserved.";
    let data = extract_graph_data_with_doc(text, "d", 1);
    assert!(
        data.relationships.is_empty() && data.entities.is_empty(),
        "{data:?}"
    );
    // A passage about trademarks as a subject is not boilerplate.
    assert!(
        !extract_graph_data_with_doc("A trademark is a sign that identifies goods.", "d", 1)
            .relationships
            .is_empty()
    );
}

#[test]
fn a_list_of_names_is_not_an_appositive() {
    let data = extract_graph_data_with_doc(
        "Marlin, the Marlin Guild, the Tide Society and others met.",
        "d",
        1,
    );
    assert!(
        labels(&data).iter().all(|(_, r, _)| r != "IS_A"),
        "{data:?}"
    );
}

#[test]
fn objects_are_not_cut_in_the_middle_of_a_relative_clause() {
    for (text, object) in [
        (
            "The Oven keeps the bread and pastry you have baked warm.",
            "bread and pastry",
        ),
        (
            "The vault stores the letters and deeds we collected.",
            "letters and deeds",
        ),
    ] {
        let data = extract_graph_data_with_doc(text, "d", 1);
        assert!(
            labels(&data).iter().any(|(_, _, t)| t == object),
            "{:?}",
            labels(&data)
        );
    }
}

#[test]
fn objects_that_are_pronoun_clauses_or_dangle_are_dropped_or_trimmed() {
    let data = extract_graph_data_with_doc("The app makes it easy to share recipes. The kiln uses dense clay, and water.\nThe card contains data that tells the Oven where to stop.", "d", 1);
    for (_, _, t) in labels(&data) {
        assert!(
            !t.starts_with("it ") && !t.ends_with(" and") && !t.contains(" that "),
            "{t}"
        );
    }
}

#[test]
fn what_is_answers_with_the_definition_even_when_it_wraps() {
    let text = "Welcome\n\nQuillpad is the result of writers wanting a better way to draft, revise and publish text using a\ntablet. Quillpad keeps drafts in order.\n\nThe folder is located in Quillpad. Quillpad creates a new notebook named Recipe Ideas.\n";
    let trace = ask(&graph(text), "what is quillpad");
    assert!(trace.answer.starts_with("Quillpad is the result of writers wanting a better way to draft, revise and publish text using a tablet."), "{}", trace.answer);
    assert!(
        !trace.answer.contains("Recipe Ideas") && !trace.answer.contains("folder"),
        "{}",
        trace.answer
    );
    let span = &trace.trace_path[0];
    assert_eq!(span.line, 3);
    assert_eq!(&text[span.start..span.end], span.excerpt);
}

#[test]
fn a_brand_qualifier_still_finds_the_definition() {
    let text = "Acme Quillpad ships today.\nQuillpad is a writing program for tablets.";
    assert!(ask(&graph(text), "What is Acme Quillpad?")
        .answer
        .starts_with("Quillpad is a writing program for tablets."));
    // Dropping words from an ordinary noun phrase would answer a different question.
    let text = "A sourdough starter needs flour. A starter is a small first course.";
    assert!(!ask(&graph(text), "What is a sourdough starter?")
        .answer
        .contains("first course"));
}

#[test]
fn definitions_work_for_plurals_and_skip_non_definitions() {
    let text = "Enzymes are proteins that speed up reactions. The enzyme is always working.\nAn enzyme is located in the cell.";
    let answer = ask(&graph(text), "What is an enzyme?").answer;
    assert!(
        answer.starts_with("Enzymes are proteins that speed up reactions."),
        "{answer}"
    );
    assert!(!answer.contains("always working"), "{answer}");
}

#[test]
fn examples_and_incoming_noise_rank_below_facts_without_a_definition() {
    let g = graph("The folder is located in Quillpad. Quillpad creates a notebook named Recipe Ideas. Quillpad supports tablets.");
    let answer = ask(&g, "what is quillpad").answer;
    assert!(answer.starts_with("Quillpad supports tablets."), "{answer}");
}

#[test]
fn an_aside_in_brackets_is_not_a_definition() {
    let data =
        extract_graph_data_with_doc("Name the Folder (as chosen by you, of course).", "d", 1);
    assert!(
        labels(&data).iter().all(|(_, r, _)| r != "IS_A"),
        "{data:?}"
    );
}

#[test]
fn objects_do_not_end_in_an_open_bracket_or_a_preposition() {
    let data = extract_graph_data_with_doc(
        "The pad plays middle C (although rarely).\nThe crate contains the parcel into.",
        "d",
        1,
    );
    for (_, _, t) in labels(&data) {
        assert!(!t.contains('(') && !t.ends_with(" into"), "{t}");
    }
}

#[test]
fn supply_and_maintenance_verbs_become_relations_with_their_line() {
    for (verb, rel) in [
        ("supplies", "SUPPLIES"),
        ("supplied", "SUPPLIED"),
        ("manufactures", "MANUFACTURES"),
        ("manufactured", "MANUFACTURED"),
        ("repaired", "REPAIRED"),
        ("commissioned", "COMMISSIONED"),
        ("sponsored", "SPONSORED"),
        ("hired", "HIRED"),
        ("funded", "FUNDED"),
    ] {
        let text = format!("Notes follow.\nOrrin Works {verb} the Tallow Bridge.");
        let data = extract_graph_data_with_doc(&text, "d", 1);
        let found = data.relationships.iter().find(|r| r.rel_type == rel);
        let found = found.unwrap_or_else(|| panic!("{verb}: {:?}", labels(&data)));
        assert_eq!(
            (found.source.as_str(), found.attribution.line),
            ("Orrin Works", 2),
            "{verb}"
        );
        assert!(
            found.target.contains("Tallow Bridge"),
            "{verb}: {}",
            found.target
        );
    }
}

#[test]
fn noun_adjective_and_passive_uses_of_those_words_make_no_relation() {
    for text in [
        "The office supplies arrived late.",
        "Office supplies are kept in the Annex.",
        "The repaired engine runs well.",
        "The mirror was manufactured by Ferrule Workshop.",
        "The bridge is funded by Orrin Works.",
    ] {
        let data = extract_graph_data_with_doc(text, "d", 1);
        for (from, rel, to) in labels(&data) {
            let new = ["SUPPL", "MANUFACTUR", "REPAIR", "FUND"]
                .iter()
                .any(|v| rel.starts_with(v));
            // A passive may be read, but only the right way round and without the auxiliary.
            let sound = from == "Ferrule Workshop" || from == "Orrin Works";
            assert!(!new || sound, "{text}: {from} {rel} {to}");
        }
    }
}

#[test]
fn lowercase_noun_phrases_supply_and_repair_with_their_line() {
    for (text, from, rel, to) in [
        ("The mill supplies flour.", "mill", "SUPPLIES", "flour"),
        ("The farm supplies feed.", "farm", "SUPPLIES", "feed"),
        (
            "The old mill supplies the bakery.",
            "old mill",
            "SUPPLIES",
            "bakery",
        ),
        ("The mill supplied flour.", "mill", "SUPPLIED", "flour"),
        (
            "The mill recently repaired the wheel.",
            "mill",
            "REPAIRED",
            "wheel",
        ),
        ("The family hired the baker.", "family", "HIRED", "baker"),
    ] {
        let data = extract_graph_data_with_doc(&format!("Notes follow.\n{text}"), "d", 1);
        let found = data.relationships.iter().find(|r| r.rel_type == rel);
        let found = found.unwrap_or_else(|| panic!("{text}: {:?}", labels(&data)));
        assert_eq!(
            (
                found.source.as_str(),
                found.target.as_str(),
                found.attribution.line
            ),
            (from, to, 2),
            "{text}"
        );
    }
}

#[test]
fn supplies_as_a_noun_and_repaired_as_an_adjective_make_no_relation() {
    for text in [
        "The office supplies arrived late.",
        "The office supplies budget grew.",
        "The team supplies list grew.",
        "The team supplies box broke.",
        "The baker bought supplies yesterday.",
        "The baker bought supplies the next day.",
        "The supplies are kept in the annex.",
        "The office supplies the firm ordered were late.",
        "The newly repaired engine runs well.",
    ] {
        let data = extract_graph_data_with_doc(text, "d", 1);
        for (from, rel, to) in labels(&data) {
            assert!(
                !rel.starts_with("SUPPL") && !rel.starts_with("REPAIR"),
                "{text}: {from} {rel} {to}"
            );
        }
    }
}

#[test]
fn plain_facts_with_names_plurals_and_ing_words_are_read() {
    for (text, from, rel, to) in [
        (
            "Hollis Reed supplies flanges.",
            "Hollis Reed",
            "SUPPLIES",
            "flanges",
        ),
        (
            "Hollis Reed supplies flanges to Lantern House.",
            "Hollis Reed",
            "SUPPLIES",
            "flanges",
        ),
        ("Grommets contain copper.", "Grommets", "CONTAINS", "copper"),
        (
            "The brass hinges require oil.",
            "brass hinges",
            "REQUIRES",
            "oil",
        ),
        (
            "The rigging kit includes grommets.",
            "rigging kit",
            "INCLUDES",
            "grommets",
        ),
    ] {
        let found = labels(&extract_graph_data_with_doc(text, "d", 1));
        let want = (from.to_string(), rel.to_string(), to.to_string());
        assert!(found.contains(&want), "{text}: {found:?}");
    }
}

#[test]
fn look_alikes_of_those_facts_make_no_relation() {
    for text in [
        "Red Cross supplies arrived.",
        "Red Cross supplies fell.",
        "Harbour Office supplies arrived late.",
        "Grommets do not contain copper.",
        "Grommets never contain copper.",
        "No grommets contain copper.",
        "Few grommets contain copper.",
        "Grommets contain no copper.",
        "Do grommets contain copper?",
        "Ada says grommets contain copper.",
        "Let users include files.",
        "losing game includes grommets.",
    ] {
        let found = labels(&extract_graph_data_with_doc(text, "d", 1));
        assert!(found.is_empty(), "{text}: {found:?}");
    }
}

#[test]
fn handling_notices_are_not_names_but_their_neighbours_are() {
    for text in [
        "Confidential - Do Not Distribute",
        "Acme Internal Use Only",
        "Not For Distribution",
    ] {
        let data = extract_graph_data_with_doc(text, "d", 1);
        assert!(data.entities.is_empty(), "{text}: {:?}", data.entities);
    }
    let data = extract_graph_data_with_doc(
        "Confidential - Do Not Distribute\n\nWren Halloway wrote the Mooring Manual.",
        "d",
        1,
    );
    let names: Vec<_> = data.entities.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["Wren Halloway", "Mooring Manual"]);
}
