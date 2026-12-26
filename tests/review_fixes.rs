use knowledge_mapper::graph::{Graph, GraphData};
use knowledge_mapper::parser::*;
use knowledge_mapper::query::query_knowledge_graph;

fn add(graph: &mut Graph, id: &str, text: &str) {
    graph.upsert_document_data(id, id, text, extract_graph_data_with_doc(text, id, 1));
}

#[test]
fn words_that_end_like_abbreviations_still_end_sentences() {
    for first in [
        "Alice wrote the list.",
        "The studio has two drums.",
        "Carol plays the piano.",
    ] {
        let text = format!("{first} Bob Smith founded Globex.");
        assert_eq!(
            extract_graph_data_diagnosed(&text, "d", 1).sentence_count,
            2,
            "{text}"
        );
    }
    let text = "Dr. Alice Chen founded Acme Inc. in Zurich.";
    assert_eq!(extract_graph_data_diagnosed(text, "d", 1).sentence_count, 1);
}

#[test]
fn a_name_only_matches_whole_words() {
    let mut g = Graph::new();
    add(
        &mut g,
        "d",
        "AI Labs built AI.\nAcme Corporation acquired Beta Labs.\nArt Smith founded Rome Group.",
    );
    let trace = query_knowledge_graph(&g, "Please explain Acme Corporation").unwrap();
    assert!(
        !trace.matched_nodes.contains(&"ai".to_string()),
        "{:?}",
        trace.matched_nodes
    );
    let other = query_knowledge_graph(&g, "What did Chrome Groups start?");
    assert!(other.map_or(true, |t| !t
        .matched_nodes
        .contains(&"rome_group".to_string())));
    let plural = query_knowledge_graph(&g, "What do Beta Labs's owners do with AI?").unwrap();
    assert!(plural.matched_nodes.contains(&"beta_labs".to_string()));
}

#[test]
fn cleaned_text_keeps_its_lines_and_citations() {
    let text = "Notes about the team.\n\nAlice Johnson works at Acme Corporation.\n\nBob Smith founded Glo-\nbex in Spring- field.";
    let clean = dehyphenate_text(text);
    assert_eq!(clean, "Notes about the team.\n\nAlice Johnson works at Acme Corporation.\n\nBob Smith founded Globex in Springfield.");
}

fn stored(path: &std::path::Path) -> Vec<String> {
    Graph::load_from_file(path)
        .unwrap()
        .documents
        .keys()
        .cloned()
        .collect()
}

fn temp(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("km-fix-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("graph.json")
}

#[test]
fn saving_never_overwrites_an_unreadable_store() {
    let path = temp("corrupt");
    std::fs::write(&path, "{ not json").unwrap();
    let mut mine = Graph::new();
    add(&mut mine, "mine", "Alice Johnson works at Acme.");
    assert!(mine.save_over(&path, &mut Graph::new()).is_err());
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ not json");
}

#[test]
fn saving_keeps_what_others_added_and_applies_my_changes() {
    let path = temp("merge");
    let mut base = Graph::new();
    let mut mine = Graph::new();
    add(&mut mine, "old", "Alice Johnson works at Acme Corporation.");
    add(&mut mine, "keep", "Carol Jones founded Initech.");
    mine.save_over(&path, &mut base).unwrap();

    // Another program adds a document that mentions an entity I am about to remove.
    let mut theirs = Graph::load_from_file(&path).unwrap();
    add(&mut theirs, "theirs", "Alice Johnson founded Globex.");
    theirs.save_to_file(&path).unwrap();

    mine.remove_document("old");
    assert!(mine.rename_node("initech", "Initech Ltd"));
    mine.save_over(&path, &mut base).unwrap();

    assert_eq!(stored(&path), ["keep", "theirs"]);
    let now = Graph::load_from_file(&path).unwrap();
    assert_eq!(now, mine);
    assert_eq!(now.find_node("initech").unwrap().label, "Initech Ltd");
    let alice = now.find_node("alice_johnson").unwrap();
    assert!(
        !alice.attributions.is_empty() && alice.attributions.iter().all(|s| s.doc_id == "theirs")
    );
    assert!(now.find_node("acme_corporation").is_none());
    assert_eq!(now.verify().1.len(), 0);
}

#[test]
fn clearing_removes_only_what_i_had() {
    let path = temp("clear");
    let mut base = Graph::new();
    let mut mine = Graph::new();
    add(&mut mine, "old", "Alice Johnson works at Acme Corporation.");
    mine.save_over(&path, &mut base).unwrap();
    let mut theirs = Graph::load_from_file(&path).unwrap();
    add(&mut theirs, "theirs", "Bob Smith founded Globex.");
    theirs.save_to_file(&path).unwrap();

    mine = Graph::from_graph_data(GraphData::default(), None);
    mine.save_over(&path, &mut base).unwrap();
    assert_eq!(stored(&path), ["theirs"]);
}

#[test]
fn filler_words_are_not_topics() {
    for junk in [
        "all",
        "Only",
        "each",
        "if you",
        "once saved the sample",
        "only the samples",
        "you to preview clips",
    ] {
        assert!(is_invalid_entity_fragment(junk), "{junk}");
    }
    for real in [
        "Live",
        "Windows",
        "All Ableton Products",
        "Iffy Labs",
        "Onyx",
    ] {
        assert!(!is_invalid_entity_fragment(real), "{real}");
    }
    let data =
        extract_graph_data_with_doc("All tracks deliver signals. Press Ctrl F (Win).", "d", 1);
    let mut g = Graph::new();
    g.upsert_document_data(
        "d",
        "d",
        "All tracks deliver signals. Press Ctrl F (Win).",
        data,
    );
    let trace = query_knowledge_graph(&g, "all win");
    let matched = trace.map(|t| t.matched_nodes).unwrap_or_default();
    assert!(
        !matched.iter().any(|n| n == "all" || n == "win"),
        "{matched:?}"
    );
}

#[test]
fn only_known_verbs_make_a_connection() {
    let relations = |text: &str| -> Vec<String> {
        extract_graph_data_with_doc(text, "d", 1)
            .relationships
            .into_iter()
            .map(|r| r.rel_type)
            .collect()
    };
    for (text, verb) in [
        ("The thermostat controls the boiler.", "CONTROLS"),
        ("The lease includes a storage unit.", "INCLUDES"),
        ("Yeast converts sugar into alcohol.", "CONVERTS"),
        ("Alice mentors Bob.", "MENTORS"),
    ] {
        assert!(
            relations(text).iter().any(|r| r.starts_with(verb)),
            "{text}: {:?}",
            relations(text)
        );
    }
    for text in [
        "Worker honey bees perform different tasks.",
        "All living species of Apis gather honey.",
        "Several large samples simultaneously.",
        "The currently selected track.",
        "Open the menu's Save command.",
        "Open the menu’s Save command.",
        "Before going on, let’s introduce multisampling.",
        "The player's injury is serious.",
    ] {
        assert!(relations(text).is_empty(), "{text}: {:?}", relations(text));
    }
}

#[test]
fn win_is_only_dropped_as_a_platform_tag() {
    let names = |text: &str| -> Vec<String> {
        let data = extract_graph_data_with_doc(text, "d", 1);
        data.entities
            .into_iter()
            .map(|e| e.name)
            .chain(
                data.relationships
                    .into_iter()
                    .flat_map(|r| [r.source, r.target]),
            )
            .map(|n| n.to_ascii_lowercase())
            .collect()
    };
    for text in [
        "Press Ctrl F (Win) to search.",
        "Show Similar Files uses Ctrl Shift F (Win).",
        "Hold Alt (Win) / Cmd (Mac).",
        "You can select Show in Explorer (Win).",
        "Ctrl Alt Z (Win)",
    ] {
        assert!(
            !names(text).iter().any(|n| n == "win"),
            "{text}: {:?}",
            names(text)
        );
    }
    assert!(!is_invalid_entity_fragment("Win"));
    let found = names("The Win includes a trophy.");
    assert!(found.iter().any(|n| n == "win"), "{found:?}");
}

#[test]
fn the_verb_of_a_question_is_not_its_topic() {
    let mut g = Graph::new();
    add(
        &mut g,
        "d",
        "The browser contains samples.\nThe display shows decibels.\nThe studio includes a set.",
    );
    let topics = |q: &str| {
        query_knowledge_graph(&g, q)
            .map(|t| t.matched_nodes)
            .unwrap_or_default()
    };
    let has = |q: &str, id: &str| topics(q).iter().any(|n| n == id);
    for q in [
        "What does the browser display?",
        "What can the browser display?",
        "How do I display the browser?",
    ] {
        assert!(
            has(q, "browser") && !has(q, "display"),
            "{q}: {:?}",
            topics(q)
        );
    }
    assert!(
        !has("How is the browser set?", "set"),
        "{:?}",
        topics("How is the browser set?")
    );
    // Here the same words are nouns, and stay topics.
    for q in [
        "What does the display show?",
        "What does the manual say about the display?",
        "Where is the display?",
    ] {
        assert!(has(q, "display"), "{q}: {:?}", topics(q));
    }
}

#[test]
fn a_longer_name_wins_over_a_word_inside_it() {
    use knowledge_mapper::graph::{Edge, Node};
    let mut g = Graph::new();
    for name in ["Control Bar", "control", "mixer"] {
        g.add_node(Node::new(name));
    }
    g.add_edge(Edge::new("control", "APPEARS_BELOW", "mixer"));
    let matched = query_knowledge_graph(&g, "What is the Control Bar?")
        .unwrap()
        .matched_nodes;
    assert_eq!(matched, ["control_bar"]);
    g.add_node(Node::new("The Browser"));
    g.add_node(Node::new("browser"));
    let both = query_knowledge_graph(&g, "What is the browser?")
        .unwrap()
        .matched_nodes;
    assert!(
        both.contains(&"browser".to_string()),
        "a leading article is not a longer name: {both:?}"
    );
    let alone = query_knowledge_graph(&g, "What is a control?")
        .unwrap()
        .matched_nodes;
    assert!(alone.contains(&"control".to_string()), "{alone:?}");
}
