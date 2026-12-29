use crate::graph::{normalize_id, singular_of, Edge, Graph, GraphData, Node, SourceSpan};
use crate::parser::is_legal_notice;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet, VecDeque};

/// A concrete graph triple matched during query resolution along with its source spans.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MatchedTriple {
    pub source: String,
    pub relation: String,
    pub target: String,
    pub attributions: Vec<SourceSpan>,
}

/// Answer and full attribution trace produced by querying the knowledge graph.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct QueryTrace {
    pub answer: String,
    pub trace_path: Vec<SourceSpan>,
    #[serde(default)]
    pub matched_nodes: Vec<String>,
    #[serde(default)]
    pub matched_triples: Vec<MatchedTriple>,
}

/// Errors produced when querying the knowledge graph.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub enum QueryError {
    EmptyQuery,
    NotFound(String),
    MissingEntity {
        entity: String,
        suggestion: String,
    },
    AmbiguousRelationship {
        query: String,
        candidates: Vec<String>,
    },
    SerializationError(String),
}

impl std::fmt::Display for QueryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            QueryError::EmptyQuery => write!(f, "Query cannot be empty"),
            QueryError::NotFound(q) => write!(f, "No traversal path found for query: '{}'", q),
            QueryError::MissingEntity { entity, suggestion } => write!(
                f,
                "Query failed: entity '{}' was not extracted into the graph. {}",
                entity, suggestion
            ),
            QueryError::AmbiguousRelationship { query, candidates } => write!(
                f,
                "Query '{}' is ambiguous across relationships: {}",
                query,
                candidates.join(", ")
            ),
            QueryError::SerializationError(e) => write!(f, "Serialization error: {}", e),
        }
    }
}

impl std::error::Error for QueryError {}

/// Ranked search hit for a node in the knowledge graph.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NodeSearchHit {
    pub node_id: String,
    pub label: String,
    pub kind: Option<String>,
    pub score: usize,
}

/// Ranked search hit for an edge in the knowledge graph.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EdgeSearchHit {
    pub source_id: String,
    pub target_id: String,
    pub relation: String,
    pub score: usize,
}

/// Combined entity and relationship search results.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SearchResults {
    pub nodes: Vec<NodeSearchHit>,
    pub edges: Vec<EdgeSearchHit>,
}

/// Performs ranked keyword and fuzzy token search across nodes and edges in `graph`.
pub fn search_graph(graph: &Graph, query: &str) -> SearchResults {
    let q = query.trim();
    if q.is_empty() {
        return SearchResults::default();
    }

    let q_lower = q.to_ascii_lowercase();
    let tokens = query_tokens(q);

    let mut nodes: Vec<NodeSearchHit> = graph
        .nodes
        .iter()
        .filter_map(|node| {
            let score = score_node(node, &q_lower, &tokens);
            if score > 0 {
                Some(NodeSearchHit {
                    node_id: node.id.clone(),
                    label: node.label.clone(),
                    kind: node.kind.clone(),
                    score,
                })
            } else {
                None
            }
        })
        .collect();
    nodes.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.label.cmp(&b.label)));

    let mut edges: Vec<EdgeSearchHit> = graph
        .edges
        .iter()
        .filter_map(|edge| {
            let score = score_edge(graph, edge, &q_lower, &tokens);
            if score > 0 {
                Some(EdgeSearchHit {
                    source_id: edge.from.clone(),
                    target_id: edge.to.clone(),
                    relation: edge.relation.clone(),
                    score,
                })
            } else {
                None
            }
        })
        .collect();
    edges.sort_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then_with(|| a.relation.cmp(&b.relation))
    });

    SearchResults { nodes, edges }
}

/// Executes a natural language query against a standalone [`GraphData`] snapshot.
pub async fn query_graph(graph: &GraphData, question: &str) -> Result<QueryTrace, QueryError> {
    let unified = Graph::from_graph_data(graph.clone(), None);
    query_knowledge_graph(&unified, question)
}

/// Executes search, intent detection, and multi-hop BFS traversal over a [`Graph`].
pub fn query_knowledge_graph(graph: &Graph, question: &str) -> Result<QueryTrace, QueryError> {
    let unquoted = question.replace(['"', '“', '”'], "");
    let q = unquoted.trim();
    if q.is_empty() {
        return Err(QueryError::EmptyQuery);
    }

    let q_lower = q.to_ascii_lowercase();
    let tokens = query_tokens(q);
    let intent = detect_intent(&q_lower);
    let asked = definition_topic(&q_lower).filter(|_| !intent.asks_connection);

    // 0. "What is X?" is best answered by the sentence that says what X is.
    if let Some((subject, definitions)) = asked
        .as_deref()
        .and_then(|t| find_definitions(graph, t, None))
    {
        return Ok(build_definition_trace(graph, &subject, definitions, q));
    }

    // 1. Check if two distinct entities from the graph appear in the query -> find shortest path.
    let topic = without_question_verb(&q_lower);
    let mentioned_nodes = find_mentioned_nodes(graph, &topic);
    if (intent.asks_connection || mentioned_nodes.len() >= 2) && mentioned_nodes.len() >= 2 {
        let start_id = &mentioned_nodes[0].id;
        let goal_id = &mentioned_nodes[1].id;
        if let Some(path_edges) = shortest_path_edges(graph, start_id, goal_id, 6, |_| true) {
            return Ok(build_path_trace(graph, start_id, goal_id, &path_edges));
        }
    }

    // 2. Gather candidate seed nodes from explicit mentions or ranked token search.
    let mut seed_ids: Vec<String> = mentioned_nodes.iter().map(|n| n.id.clone()).collect();
    if seed_ids.is_empty() {
        let hits = search_graph(graph, &topic);
        for hit in hits.nodes.into_iter().take(4) {
            if !seed_ids.contains(&hit.node_id) {
                seed_ids.push(hit.node_id);
            }
        }
    }

    // A place several hops from the first seed is out of reach of the neighbourhood below.
    let first: Vec<&str> = seed_ids.iter().take(1).map(String::as_str).collect();
    if let Some(path) = paths_to_place(graph, q, &first, |_| true)
        .pop()
        .filter(|p| p.len() > 1)
    {
        if let Some(last) = path.last() {
            return Ok(build_path_trace(graph, first[0], &last.to, &path));
        }
    }

    // 3. Collect 1-hop and 2-hop candidate edges around seed nodes (or search-matched edges).
    let mut candidate_edges: Vec<(&Edge, usize)> = Vec::new();
    if !seed_ids.is_empty() {
        let mut visited_edges: HashSet<(String, String, String)> = HashSet::new();
        let mut frontier: VecDeque<(String, usize)> =
            seed_ids.iter().cloned().map(|id| (id, 0)).collect();
        let mut seen_nodes: HashSet<String> = seed_ids.iter().cloned().collect();

        while let Some((node_id, depth)) = frontier.pop_front() {
            if depth >= 2 {
                continue;
            }
            for edge in graph.incident_edges(&node_id) {
                let key = (edge.from.clone(), edge.relation.clone(), edge.to.clone());
                if visited_edges.insert(key) {
                    let mut score =
                        score_candidate_edge(graph, edge, &seed_ids, &tokens, &intent, depth);
                    if asked.is_some() {
                        // Facts about the thing come before examples and mentions of it.
                        if is_example(graph, edge) {
                            score = score.saturating_sub(30);
                        } else if !seed_ids.contains(&edge.from) {
                            score = score.saturating_sub(15);
                        } else if edge.relation == "IS_A" {
                            score += 20;
                        }
                    }
                    candidate_edges.push((edge, score));
                }
                let other = if edge.from == node_id {
                    &edge.to
                } else {
                    &edge.from
                };
                if depth + 1 < 2 && seen_nodes.insert(other.clone()) {
                    frontier.push_back((other.clone(), depth + 1));
                }
            }
        }
    }

    // Only fall back to global edge scanning if no specific seed entities were explicitly mentioned in the query
    if candidate_edges.is_empty() && mentioned_nodes.is_empty() {
        for edge in &graph.edges {
            let s = score_edge(graph, edge, &q_lower, &tokens);
            if s > 0 {
                candidate_edges.push((edge, s));
            }
        }
    }

    candidate_edges.sort_by_key(|a| std::cmp::Reverse(a.1));

    // 4. Build trace from top-ranked edges if available, else fall back to matching nodes.
    if !candidate_edges.is_empty() {
        let top_score = candidate_edges[0].1;
        let selected: Vec<&Edge> = candidate_edges
            .iter()
            .filter(|(_, s)| *s >= top_score.saturating_sub(8) || *s >= 10)
            .take(5)
            .map(|(e, _)| *e)
            .collect();

        let selected = if selected.is_empty() {
            vec![candidate_edges[0].0]
        } else {
            selected
        };

        return Ok(build_facts_trace(graph, &selected, q));
    }

    if !seed_ids.is_empty() {
        let mut trace_path = Vec::new();
        let mut matched_nodes = Vec::new();
        let mut labels = Vec::new();

        for id in seed_ids.iter().take(4) {
            if let Some(node) = graph.find_node(id) {
                matched_nodes.push(node.id.clone());
                let kind_suffix = node
                    .kind
                    .as_deref()
                    .map(|k| format!(" ({})", k))
                    .unwrap_or_default();
                labels.push(format!("{}{}", node.label, kind_suffix));
                for span in &node.attributions {
                    push_span_unique(&mut trace_path, span.clone());
                }
            }
        }

        let answer = if intent.asks_connection && !labels.is_empty() {
            format!(
                "{} is documented in the knowledge graph, but no connecting relationships were documented for it in this text.",
                labels[0]
            )
        } else {
            format!("Found matching graph entities: {}.", labels.join(", "))
        };

        return Ok(QueryTrace {
            answer,
            trace_path,
            matched_nodes,
            matched_triples: Vec::new(),
        });
    }

    Err(QueryError::NotFound(q.to_string()))
}

/// Sentences saying what the thing in `question` is, for "what is X?" or the bare name of an
/// entity. With `doc_id`, only that document is read.
pub fn definitions(graph: &Graph, question: &str, doc_id: Option<&str>) -> Vec<SourceSpan> {
    let question = question
        .replace(['"', '“', '”'], "")
        .trim()
        .to_ascii_lowercase();
    if detect_intent(&question).asks_connection {
        return Vec::new();
    }
    let bare_name = || {
        let forms = number_forms(&question);
        let known = |n: &Node| forms.contains(&n.label.to_ascii_lowercase());
        graph.nodes.iter().any(known).then(|| question.clone())
    };
    definition_topic(&question)
        .or_else(bare_name)
        .and_then(|topic| find_definitions(graph, &topic, doc_id))
        .map_or_else(Vec::new, |(_, spans)| spans)
}

/// The thing a "what is X?" question asks about.
fn definition_topic(q_lower: &str) -> Option<String> {
    let rest = ["what is ", "what are ", "what's ", "who is ", "define "]
        .iter()
        .find_map(|p| q_lower.strip_prefix(p))?
        .trim_end_matches(['?', '.', '!', ' ']);
    let rest = ["a ", "an ", "the "]
        .iter()
        .find_map(|a| rest.strip_prefix(a))
        .unwrap_or(rest)
        .trim();
    (!rest.is_empty() && rest.split_whitespace().count() <= 6).then(|| rest.to_string())
}

/// A one-off from a walkthrough ("a project named Demo"), not a property of the subject.
fn is_example(graph: &Graph, edge: &Edge) -> bool {
    let target = node_label(graph, &edge.to).to_ascii_lowercase();
    let example = |text: &str| {
        let t = text.to_ascii_lowercase();
        [" named ", " called ", "for example", "for instance", "e.g."]
            .iter()
            .any(|m| t.contains(m))
    };
    example(&target) || edge.attributions.iter().any(|s| example(&s.excerpt))
}

/// Sentence ranges of running text, joining hard-wrapped lines. A blank line ends a sentence,
/// and so does a short line followed by a capital, which is how headings look in plain text.
pub(crate) fn prose_sentences(text: &str) -> Vec<std::ops::Range<usize>> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let (mut start, mut line_start) = (0usize, 0usize);
    for (i, &b) in bytes.iter().enumerate() {
        let next = bytes.get(i + 1);
        let mut end = matches!(b, b'.' | b'!' | b'?') && next.is_none_or(u8::is_ascii_whitespace);
        if b == b'\n' {
            let heading = i - line_start < 50 && next.is_some_and(u8::is_ascii_uppercase);
            end = next == Some(&b'\n') || next == Some(&b'\r') || heading;
            line_start = i + 1;
        }
        if end || next.is_none() {
            let stop = if text.is_char_boundary(i + 1) {
                i + 1
            } else {
                text.len()
            };
            let slice = &text[start..stop];
            let trimmed = slice.trim();
            if !trimmed.is_empty() {
                let from = start + (slice.len() - slice.trim_start().len());
                out.push(from..from + trimmed.len());
            }
            start = stop;
        }
    }
    out
}

/// Whether `sentence` opens by saying what `name` is or, with `by_purpose`, what it lets you do.
fn defines(sentence: &str, name: &str, bare_name_only: bool, by_purpose: bool) -> bool {
    let lower = sentence.to_ascii_lowercase();
    let article = ["a ", "an ", "the "].iter().find(|a| lower.starts_with(*a));
    if bare_name_only && (article.is_some() || !sentence.starts_with(char::is_uppercase)) {
        return false;
    }
    let lower = &lower[article.map_or(0, |a| a.len())..];
    number_forms(name).iter().any(|form| {
        let Some(mut rest) = lower.strip_prefix(form.as_str()) else {
            return false;
        };
        // "X (formerly Y) is ..."
        if let Some(inside) = rest.strip_prefix(" (") {
            rest = inside.split_once(')').map_or(rest, |(_, after)| after);
        }
        if by_purpose {
            return ["lets you ", "let you ", "allows you to ", "allow you to "]
                .iter()
                .any(|v| rest.strip_prefix(' ').is_some_and(|r| r.starts_with(v)));
        }
        if ["refers to ", "means "]
            .iter()
            .any(|v| rest.strip_prefix(' ').is_some_and(|r| r.starts_with(v)))
        {
            return true;
        }
        if let Some(what) = rest.strip_prefix(" is ") {
            return ["a ", "an ", "the ", "one "]
                .iter()
                .any(|d| what.starts_with(d));
        }
        rest.strip_prefix(" are ").is_some_and(|what| {
            let word = what.split_whitespace().next().unwrap_or("");
            !matches!(
                word,
                "not" | "also" | "now" | "always" | "then" | "only" | "still"
            ) && !word.ends_with("ly")
                && !word.ends_with("ed")
                && !word.ends_with("ing")
        })
    })
}

/// Sentences defining `topic`, and the name they define: two, or one from each document that has
/// one (up to `MAX_DEFINITIONS`), so documents that disagree are all heard. If nothing defines the whole
/// phrase but the documents use it, a proper name at its end may be defined on its own
/// ("Acme Widget" -> "Widget is ...").
fn find_definitions(
    graph: &Graph,
    topic: &str,
    doc_id: Option<&str>,
) -> Option<(String, Vec<SourceSpan>)> {
    let documents = || {
        graph
            .documents
            .values()
            .filter(|d| doc_id.is_none_or(|id| d.id == id))
    };
    let words: Vec<&str> = topic.split_whitespace().collect();
    let used =
        |doc: &crate::graph::DocumentRecord| doc.content.to_ascii_lowercase().contains(topic);
    // What a thing lets you do defines it only where nothing says what it is.
    for (skip, by_purpose) in (0..words.len()).flat_map(|n| [(n, false), (n, true)]) {
        if skip > 0 && !documents().any(used) {
            break;
        }
        let name = words[skip..].join(" ");
        let (mut found, mut second) = (Vec::new(), Vec::new());
        for doc in documents() {
            let mut here = 0;
            for range in prose_sentences(&doc.content) {
                let excerpt = &doc.content[range.clone()];
                if excerpt.len() > 400 {
                    continue;
                }
                let flat = excerpt.split_whitespace().collect::<Vec<_>>().join(" ");
                if !defines(&flat, &name, skip > 0, by_purpose) || is_legal_notice(&flat) {
                    continue;
                }
                let list = if here == 0 { &mut found } else { &mut second };
                list.push(SourceSpan {
                    doc_id: doc.id.clone(),
                    excerpt: excerpt.to_string(),
                    line: doc.content[..range.start].matches('\n').count() + 1,
                    start: range.start,
                    end: range.end,
                });
                here += 1;
                if here == 2 {
                    break;
                }
            }
            if found.len() == MAX_DEFINITIONS {
                break;
            }
        }
        found.extend(second.into_iter().take(2usize.saturating_sub(found.len())));
        if !found.is_empty() {
            return Some((name, found));
        }
    }
    None
}

/// The definitions, followed by the facts the graph has with the subject as their source.
fn build_definition_trace(
    graph: &Graph,
    subject: &str,
    definitions: Vec<SourceSpan>,
    question: &str,
) -> QueryTrace {
    let forms = number_forms(subject);
    let ids: Vec<&str> = graph
        .nodes
        .iter()
        .filter(|n| forms.contains(&n.label.to_ascii_lowercase()))
        .map(|n| n.id.as_str())
        .collect();
    let facts: Vec<&Edge> = graph
        .edges
        .iter()
        .filter(|e| ids.contains(&e.from.as_str()) && !is_example(graph, e))
        // A fact read from a defining sentence would only repeat it.
        .filter(|e| {
            !e.attributions.iter().any(|s| {
                definitions
                    .iter()
                    .any(|d| d.doc_id == s.doc_id && s.start < d.end && d.start < s.end)
            })
        })
        .take(3)
        .collect();

    let mut trace = build_facts_trace(graph, &facts, question);
    let said: Vec<String> = definitions
        .iter()
        .map(|d| d.excerpt.split_whitespace().collect::<Vec<_>>().join(" "))
        .collect();
    trace.answer = format!("{} {}", said.join(" "), trace.answer)
        .trim()
        .to_string();
    let mentions = graph.nodes.iter().filter(|n| ids.contains(&n.id.as_str()));
    let mut seen = HashSet::new();
    trace.trace_path = definitions
        .into_iter()
        .chain(trace.trace_path)
        .chain(mentions.flat_map(|n| n.attributions.iter().cloned()))
        .filter(|span| seen.insert(span.clone()))
        .collect();
    for id in ids.iter().rev() {
        trace.matched_nodes.retain(|m| m != id);
        trace.matched_nodes.insert(0, id.to_string());
    }
    trace
}

const MAX_DEFINITIONS: usize = 5;

struct QueryIntent {
    asks_who: bool,
    asks_when: bool,
    asks_where: bool,
    asks_connection: bool,
    relation_keywords: Vec<&'static str>,
}

fn detect_intent(q_lower: &str) -> QueryIntent {
    let mut relation_keywords = Vec::new();
    const REL_HINTS: &[(&str, &str)] = &[
        ("conceived", "CONCEIVED"),
        ("conceive", "CONCEIVED"),
        ("created", "CREATED"),
        ("create", "CREATED"),
        ("made", "CREATED"),
        ("developed", "DEVELOPED"),
        ("develop", "DEVELOPED"),
        ("built", "BUILT"),
        ("founded", "FOUNDED"),
        ("authored", "AUTHORED"),
        ("wrote", "WROTE"),
        ("address", "ADDRESSES"),
        ("solve", "SOLVES"),
        ("use", "USES"),
        ("depend", "DEPENDS_ON"),
        ("rely", "RELIES_ON"),
        ("connect", "CONNECTS"),
        ("locate", "LOCATED_IN"),
        ("base", "BASED_IN"),
        ("work", "WORKS"),
        ("lead", "LEADS"),
        ("manage", "MANAGES"),
        ("store", "STORES"),
        ("index", "INDEXES"),
        ("support", "SUPPORTS"),
        ("enable", "ENABLES"),
        ("power", "POWERS"),
    ];

    for (word, rel) in REL_HINTS {
        if q_lower.contains(word) {
            relation_keywords.push(*rel);
        }
    }

    QueryIntent {
        asks_who: q_lower.starts_with("who ") || q_lower.contains(" who "),
        asks_when: q_lower.starts_with("when ") || q_lower.contains(" what date"),
        asks_where: q_lower.starts_with("where ") || q_lower.contains(" located"),
        asks_connection: q_lower.contains("connected")
            || q_lower.contains("connection")
            || q_lower.contains("connects to")
            || q_lower.contains("connect to")
            || q_lower.contains("relationship between")
            || q_lower.contains("path between")
            || q_lower.contains("relate to"),
        relation_keywords,
    }
}

fn strip_query_framing(q_lower: &str) -> String {
    let mut s = q_lower.trim();
    const PREFIXES: &[&str] = &[
        "what connects to ",
        "what is connected to ",
        "what relates to ",
        "how does ",
        "how is ",
        "how are ",
        "what does ",
        "what is ",
        "what are ",
        "tell me about ",
        "show me ",
        "find ",
        "explain ",
        "who is ",
        "where is ",
    ];
    for p in PREFIXES {
        if s.starts_with(p) {
            s = &s[p.len()..];
            break;
        }
    }
    s.trim_matches(|c: char| c == '?' || c == '.' || c == '!' || c == ',')
        .trim()
        .to_string()
}

/// The question without its own verb, which would otherwise match a node of the same spelling:
/// "What does the browser display?" is about the browser, not a display. Only for shapes where
/// the verb's place is certain; anything else is returned as it came.
pub fn without_question_verb(q_lower: &str) -> String {
    let words: Vec<&str> = q_lower
        .split_whitespace()
        .map(|w| w.trim_matches(|c: char| matches!(c, '?' | '.' | '!' | ',')))
        .collect();
    let one_of = |w: &str, list: &str| list.split(' ').any(|x| x == w);
    if words.len() < 4 {
        return q_lower.to_string();
    }
    let (first, aux, last) = (words[0], words[1], words[words.len() - 1]);
    let modal = one_of(aux, "do does did can could should will would");
    let verb = if modal && one_of(aux, "do can could should") && one_of(words[2], "i you we") {
        // "How do I display ...": the verb follows the pronoun.
        Some(3)
    } else if one_of(
        words[words.len() - 2],
        "a an the this that its their of in on at to for with about by from",
    ) {
        None
    } else if modal && one_of(first, "what where") {
        // "What does X include?": "what" is the object, so the verb ends the question,
        // unless a preposition shows that something follows it.
        let trailing = words[2..]
            .iter()
            .any(|w| one_of(w, "of in on at to for with about by from"));
        (!trailing).then_some(words.len() - 1)
    } else if first == "how"
        && one_of(aux, "is are was were")
        && (last.ends_with("ed")
            || one_of(
                last,
                "set made done built sent shown kept held found chosen written drawn run",
            ))
    {
        Some(words.len() - 1)
    } else {
        None
    };
    match verb {
        Some(at) => words
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != at)
            .map(|(_, w)| *w)
            .collect::<Vec<_>>()
            .join(" "),
        None => q_lower.to_string(),
    }
}

/// A name with its singular and plural spellings.
fn number_forms(name: &str) -> Vec<String> {
    let mut forms = vec![name.to_string(), format!("{name}s")];
    forms.extend(singular_of(name));
    if let Some(stem) = name.strip_suffix('y') {
        if !stem.ends_with(['a', 'e', 'o', 'u']) {
            forms.push(format!("{stem}ies"));
        }
    }
    if ["s", "x", "z", "ch", "sh"]
        .iter()
        .any(|e| name.ends_with(e))
    {
        forms.push(format!("{name}es"));
    }
    forms
}

/// Whether `text` names `name` as whole words, in the singular or the plural.
fn mentions(text: &str, name: &str) -> bool {
    number_forms(name)
        .iter()
        .any(|form| mentions_exactly(text, form))
}

/// Whole words, allowing a trailing "s".
/// Scripts written without spaces have no word edges, so any position counts there.
pub(crate) fn mentions_exactly(text: &str, name: &str) -> bool {
    let joins = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() && c < '\u{2E80}');
    !name.is_empty()
        && text.match_indices(name).any(|(start, found)| {
            let rest = &text[start + found.len()..];
            let rest = rest
                .strip_prefix('s')
                .filter(|r| !joins(r.chars().next()))
                .unwrap_or(rest);
            !(joins(text[..start].chars().next_back()) && joins(name.chars().next()))
                && !(joins(rest.chars().next()) && joins(name.chars().next_back()))
        })
}

fn find_mentioned_nodes<'a>(graph: &'a Graph, q_lower: &str) -> Vec<&'a Node> {
    const BANNED_QUERY_WORDS: &[&str] = &[
        "what",
        "whats",
        "what's",
        "who",
        "where",
        "when",
        "why",
        "how",
        "which",
        "to",
        "on",
        "in",
        "at",
        "by",
        "for",
        "with",
        "from",
        "of",
        "as",
        "is",
        "are",
        "connected",
        "connects",
    ];

    let clean_query = strip_query_framing(q_lower);
    let mut matches: Vec<(&Node, usize)> = Vec::new();

    for node in &graph.nodes {
        let label_lower = node.label.to_ascii_lowercase();
        if label_lower.len() < 2 || BANNED_QUERY_WORDS.contains(&label_lower.as_str()) {
            continue;
        }

        // Exact match with clean stripped target gets highest priority
        if label_lower == clean_query {
            matches.push((node, 1000 + label_lower.len()));
            continue;
        }

        // Substring mention within the stripped target
        if mentions(&clean_query, &label_lower) {
            matches.push((node, 200 + label_lower.len()));
            continue;
        }

        // Fallback: substring within full query (only if label is at least 3 characters)
        if label_lower.len() >= 3 && mentions(q_lower, &label_lower) {
            matches.push((node, 50 + label_lower.len()));
            continue;
        }

        if let Some(alias) = node.aliases.iter().find(|a| {
            mentions(&clean_query, &a.to_ascii_lowercase())
                || mentions(q_lower, &a.to_ascii_lowercase())
        }) {
            matches.push((node, alias.len() + 30));
        }
    }
    matches.sort_by_key(|a| std::cmp::Reverse(a.1));
    // Asking about a "control bar" is not asking about every "control": drop a name that is
    // only there as part of a longer one the question spells out.
    let without_article = |label: &str| {
        let name = label.to_ascii_lowercase();
        ["the ", "a ", "an "]
            .iter()
            .find_map(|a| name.strip_prefix(a).map(str::to_string))
            .unwrap_or(name)
    };
    let spelled: Vec<String> = matches
        .iter()
        .filter(|(n, _)| mentions(q_lower, &n.label.to_ascii_lowercase()))
        .map(|(n, _)| without_article(&n.label))
        .collect();
    matches.retain(|(n, _)| {
        let name = without_article(&n.label);
        !spelled
            .iter()
            .any(|longer| longer.len() > name.len() + 1 && mentions(longer, &name))
    });
    matches.into_iter().map(|(n, _)| n).collect()
}

pub fn shortest_path_edges<'a>(
    graph: &'a Graph,
    start_id: &str,
    goal_id: &str,
    max_depth: usize,
    allowed: impl Fn(&Edge) -> bool,
) -> Option<Vec<&'a Edge>> {
    if start_id == goal_id {
        return Some(Vec::new());
    }
    walk_until(graph, start_id, max_depth, allowed, |_, next| {
        next == goal_id
    })
}

/// For a question that asks for a place, the path from each seed to the nearest thing that
/// something is located in. Empty otherwise.
pub fn paths_to_place<'a>(
    graph: &'a Graph,
    question: &str,
    seeds: &[&str],
    allowed: impl Fn(&Edge) -> bool,
) -> Vec<Vec<&'a Edge>> {
    const PLACES: &[&str] = &["town", "city", "village", "country", "region", "place"];
    let lower = question.to_ascii_lowercase();
    let words: Vec<&str> = lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let asks_place = words.contains(&"where")
        || words
            .windows(2)
            .any(|w| matches!(w[0], "which" | "what") && PLACES.contains(&w[1]));
    if !asks_place {
        return Vec::new();
    }
    let is_place = |e: &Edge, next: &str| {
        e.to == next && matches!(e.relation.as_str(), "LOCATED_IN" | "BASED_IN" | "LIVES_IN")
    };
    seeds
        .iter()
        .filter_map(|seed| walk_until(graph, seed, 4, &allowed, is_place))
        .collect()
}

/// Breadth-first from `start_id` to the first edge and far node that satisfy `goal`.
fn walk_until<'a>(
    graph: &'a Graph,
    start_id: &str,
    max_depth: usize,
    allowed: impl Fn(&Edge) -> bool,
    goal: impl Fn(&Edge, &str) -> bool,
) -> Option<Vec<&'a Edge>> {
    let mut queue: VecDeque<String> = VecDeque::new();
    let mut visited: HashSet<String> = HashSet::new();
    let mut parent: HashMap<String, (String, &'a Edge)> = HashMap::new();
    let mut depth_map: HashMap<String, usize> = HashMap::new();

    queue.push_back(start_id.to_string());
    visited.insert(start_id.to_string());
    depth_map.insert(start_id.to_string(), 0);

    while let Some(curr) = queue.pop_front() {
        let d = depth_map[&curr];
        if d >= max_depth {
            continue;
        }
        for edge in graph
            .incident_edges(&curr)
            .into_iter()
            .filter(|e| allowed(e))
        {
            let next = if edge.from == curr {
                &edge.to
            } else {
                &edge.from
            };
            if visited.insert(next.clone()) {
                parent.insert(next.clone(), (curr.clone(), edge));
                depth_map.insert(next.clone(), d + 1);
                if goal(edge, next) {
                    let mut path = Vec::new();
                    let mut trace = next.clone();
                    while let Some((prev, e)) = parent.get(&trace) {
                        path.push(*e);
                        if prev == start_id {
                            break;
                        }
                        trace = prev.clone();
                    }
                    path.reverse();
                    return Some(path);
                }
                queue.push_back(next.clone());
            }
        }
    }
    None
}

/// What states the facts, then where their entities are mentioned: readers show only the first few.
fn evidence_for(graph: &Graph, edges: &[&Edge]) -> Vec<SourceSpan> {
    let stated = edges.iter().flat_map(|e| &e.attributions);
    let mentioned = edges
        .iter()
        .flat_map(|e| [&e.from, &e.to])
        .filter_map(|id| graph.find_node(id))
        .flat_map(|n| &n.attributions);
    let mut seen = HashSet::new();
    stated
        .chain(mentioned)
        .filter(|span| seen.insert(*span))
        .cloned()
        .collect()
}

fn build_path_trace(
    graph: &Graph,
    start_id: &str,
    goal_id: &str,
    path_edges: &[&Edge],
) -> QueryTrace {
    let trace_path = evidence_for(graph, path_edges);
    let mut matched_nodes = Vec::new();
    let mut matched_triples = Vec::new();
    let mut sentences_out = Vec::new();

    let start_label = node_label(graph, start_id);
    let goal_label = node_label(graph, goal_id);
    push_unique_id(&mut matched_nodes, start_id);

    for edge in path_edges {
        let src_label = node_label(graph, &edge.from);
        let tgt_label = node_label(graph, &edge.to);
        push_unique_id(&mut matched_nodes, &edge.from);
        push_unique_id(&mut matched_nodes, &edge.to);

        matched_triples.push(MatchedTriple {
            source: src_label.clone(),
            relation: edge.relation.clone(),
            target: tgt_label.clone(),
            attributions: edge.attributions.clone(),
        });
        sentences_out.push(format_triple_sentence(
            &src_label,
            &edge.relation,
            &tgt_label,
        ));
    }

    let answer = if sentences_out.is_empty() {
        format!(
            "{} and {} refer to the same entity.",
            start_label, goal_label
        )
    } else {
        format!(
            "To connect {} to {}: {}",
            start_label,
            goal_label,
            sentences_out.join(" ")
        )
    };

    QueryTrace {
        answer,
        trace_path,
        matched_nodes,
        matched_triples,
    }
}

fn build_facts_trace(graph: &Graph, edges: &[&Edge], raw_query: &str) -> QueryTrace {
    let trace_path = evidence_for(graph, edges);
    let mut matched_nodes = Vec::new();
    let mut matched_triples = Vec::new();
    let mut statements = Vec::new();

    let is_keyword_query = raw_query.split_whitespace().count() <= 2
        && !raw_query.contains('?')
        && !raw_query.to_ascii_lowercase().starts_with("who")
        && !raw_query.to_ascii_lowercase().starts_with("what")
        && !raw_query.to_ascii_lowercase().starts_with("where")
        && !raw_query.to_ascii_lowercase().starts_with("when")
        && !raw_query.to_ascii_lowercase().starts_with("how");

    for edge in edges {
        let src_label = node_label(graph, &edge.from);
        let tgt_label = node_label(graph, &edge.to);
        push_unique_id(&mut matched_nodes, &edge.from);
        push_unique_id(&mut matched_nodes, &edge.to);

        matched_triples.push(MatchedTriple {
            source: src_label.clone(),
            relation: edge.relation.clone(),
            target: tgt_label.clone(),
            attributions: edge.attributions.clone(),
        });

        if is_keyword_query {
            let rel_display = humanize_relation(&edge.relation);
            statements.push(format!("• {} [{}]: {}", src_label, rel_display, tgt_label));
        } else {
            statements.push(format_triple_sentence(
                &src_label,
                &edge.relation,
                &tgt_label,
            ));
        }
    }

    let answer = if is_keyword_query {
        format!(
            "Summary for \"{}\":
{}",
            raw_query.trim(),
            statements.join(
                "
"
            )
        )
    } else {
        statements.join(" ")
    };

    QueryTrace {
        answer,
        trace_path,
        matched_nodes,
        matched_triples,
    }
}

fn format_triple_sentence(source: &str, relation: &str, target: &str) -> String {
    let rel_phrase = match relation {
        "IS_A" => "is a".to_string(),
        "PART_OF" => "is part of".to_string(),
        "LOCATED_IN" => "is located in".to_string(),
        "BASED_IN" => "is based in".to_string(),
        "AT" => "is at".to_string(),
        "CONCEIVED_ON" => "was conceived on".to_string(),
        "CREATED_ON" => "was created on".to_string(),
        "CREATED_IN" => "was created in".to_string(),
        _ => humanize_relation(relation),
    };
    format!("{} {} {}.", source, rel_phrase, target)
}

fn score_node(node: &Node, q_lower: &str, tokens: &[String]) -> usize {
    let label_lower = node.label.to_ascii_lowercase();
    let mut score = 0usize;

    if label_lower == q_lower {
        score += 100;
    } else if mentions(q_lower, &label_lower) || label_lower.contains(q_lower) {
        score += 40;
    }

    for alias in &node.aliases {
        let a_lower = alias.to_ascii_lowercase();
        if a_lower == q_lower {
            score += 80;
        } else if mentions(q_lower, &a_lower) || a_lower.contains(q_lower) {
            score += 30;
        }
    }

    let label_tokens: Vec<String> = label_lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    for tok in tokens {
        if label_tokens.iter().any(|lt| lt == tok) {
            score += 15;
        } else if label_tokens
            .iter()
            .any(|lt| lt.starts_with(tok) || lt.contains(tok))
        {
            score += 8;
        } else if node
            .kind
            .as_deref()
            .is_some_and(|k| k.to_ascii_lowercase().contains(tok))
        {
            score += 5;
        }
    }
    score
}

fn score_edge(graph: &Graph, edge: &Edge, q_lower: &str, tokens: &[String]) -> usize {
    const BANNED: &[&str] = &[
        "what", "who", "where", "when", "why", "how", "which", "to", "on", "in", "for", "with",
    ];
    let rel_lower = edge.relation.to_ascii_lowercase().replace('_', " ");
    let src_label = node_label(graph, &edge.from).to_ascii_lowercase();
    let tgt_label = node_label(graph, &edge.to).to_ascii_lowercase();

    let mut score = 0usize;
    if !BANNED.contains(&src_label.as_str()) && mentions(q_lower, &src_label) {
        score += 20;
    }
    if !BANNED.contains(&tgt_label.as_str()) && mentions(q_lower, &tgt_label) {
        score += 20;
    }
    if mentions(q_lower, &rel_lower) {
        score += 25;
    }

    for tok in tokens {
        if rel_lower.contains(tok) {
            score += 12;
        }
        if src_label.contains(tok) || tgt_label.contains(tok) {
            score += 10;
        }
        if edge
            .attributions
            .iter()
            .any(|sp| sp.excerpt.to_ascii_lowercase().contains(tok))
        {
            score += 6;
        }
    }
    score
}

fn score_candidate_edge(
    graph: &Graph,
    edge: &Edge,
    seed_ids: &[String],
    tokens: &[String],
    intent: &QueryIntent,
    hop_depth: usize,
) -> usize {
    let mut score = if hop_depth == 0 { 15 } else { 5 };

    if seed_ids.contains(&edge.from) || seed_ids.contains(&edge.to) {
        score += 12;
    }

    for hint in &intent.relation_keywords {
        if edge.relation == *hint || edge.relation.starts_with(hint) {
            score += 35;
        }
    }

    if intent.asks_who {
        if let Some(src) = graph.find_node(&edge.from) {
            if src.kind.as_deref() == Some("Person") {
                score += 18;
            }
        }
        if matches!(
            edge.relation.as_str(),
            "CONCEIVED"
                | "CREATED"
                | "FOUNDED"
                | "BUILT"
                | "DESIGNED"
                | "DEVELOPED"
                | "AUTHORED"
                | "WROTE"
        ) {
            score += 12;
        }
    }

    if intent.asks_when {
        if edge.relation.ends_with("_ON")
            || edge.relation.ends_with("_IN")
            || edge.relation.ends_with("_SINCE")
        {
            score += 25;
        }
        if let Some(tgt) = graph.find_node(&edge.to) {
            if tgt.kind.as_deref() == Some("Date") {
                score += 25;
            }
        }
    }

    if intent.asks_where {
        if matches!(
            edge.relation.as_str(),
            "LOCATED_IN" | "BASED_IN" | "LIVES_IN"
        ) {
            score += 25;
        }
        if let Some(tgt) = graph.find_node(&edge.to) {
            if tgt.kind.as_deref() == Some("Location") {
                score += 25;
            }
        }
    }

    let rel_lower = edge.relation.to_ascii_lowercase();
    let src_lower = node_label(graph, &edge.from).to_ascii_lowercase();
    let tgt_lower = node_label(graph, &edge.to).to_ascii_lowercase();
    for tok in tokens {
        if rel_lower.contains(tok) {
            score += 10;
        }
        if src_lower.contains(tok) || tgt_lower.contains(tok) {
            score += 8;
        }
    }

    score
}

fn query_tokens(q: &str) -> Vec<String> {
    const STOPWORDS: &[&str] = &[
        "who",
        "what",
        "where",
        "when",
        "why",
        "how",
        "is",
        "are",
        "was",
        "were",
        "do",
        "does",
        "did",
        "the",
        "a",
        "an",
        "and",
        "or",
        "of",
        "to",
        "in",
        "on",
        "at",
        "by",
        "for",
        "with",
        "between",
        "tell",
        "me",
        "about",
        "find",
        "show",
        "explain",
        "relate",
        "connected",
    ];
    let base: Vec<String> = q
        .to_ascii_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| s.len() >= 2 && !STOPWORDS.contains(s))
        .map(str::to_string)
        .collect();

    const SYNONYM_GROUPS: &[&[&str]] = &[
        &[
            "conceived",
            "created",
            "built",
            "invented",
            "designed",
            "authored",
            "founded",
            "made",
        ],
        &[
            "engine",
            "system",
            "tool",
            "application",
            "mapper",
            "prototype",
            "service",
        ],
        &["limitation", "problem", "issue", "challenge", "weakness"],
        &[
            "company",
            "organization",
            "labs",
            "firm",
            "team",
            "enterprise",
        ],
        &["located", "based", "lives", "city", "headquartered"],
    ];

    let mut expanded = base.clone();
    for tok in &base {
        // "libraries" also asks about "library". Plain "s" plurals already match as substrings.
        if let Some(stem) = tok.strip_suffix("ies").filter(|s| s.len() >= 3) {
            expanded.push(format!("{stem}y"));
        }
        for group in SYNONYM_GROUPS {
            if group.contains(&tok.as_str()) {
                for &syn in *group {
                    if !expanded.iter().any(|t| t == syn) {
                        expanded.push(syn.to_string());
                    }
                }
            }
        }
    }
    expanded
}

fn node_label(graph: &Graph, id: &str) -> String {
    let norm = normalize_id(id);
    graph
        .nodes
        .iter()
        .find(|n| n.id == norm)
        .map(|n| n.label.clone())
        .unwrap_or_else(|| id.to_string())
}

fn humanize_relation(rel: &str) -> String {
    rel.to_ascii_lowercase().replace('_', " ")
}

fn push_span_unique(spans: &mut Vec<SourceSpan>, span: SourceSpan) {
    if !spans.contains(&span) {
        spans.push(span);
    }
}

fn push_unique_id(ids: &mut Vec<String>, id: &str) {
    let s = id.to_string();
    if !ids.contains(&s) {
        ids.push(s);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::extract_graph_data_with_doc;

    #[tokio::test]
    async fn test_query_graph_traversal() {
        let text = "The Knowledge Mapper was conceived by Jane Doe on Nov 1st";
        let graph_data = extract_graph_data_with_doc(text, "doc-1", 1);

        let query_result = query_graph(&graph_data, "Who conceived Knowledge Mapper?").await;
        assert!(query_result.is_ok());
        let trace = query_result.unwrap();
        assert!(trace.answer.contains("Jane Doe"));
        assert!(trace.answer.contains("conceived"));
        assert!(trace.answer.contains("Knowledge Mapper"));
        assert!(!trace.trace_path.is_empty());
    }

    #[test]
    fn test_multi_document_multi_hop_path_query() {
        let mut graph = Graph::new();
        let doc1 = "The Knowledge Mapper was conceived by Jane Doe on Nov 1st.";
        let doc2 = "Jane Doe founded Meridian Labs in Boston.";
        let doc3 = "Meridian Labs builds local reasoning engines.";

        graph.upsert_document_data(
            "doc-1",
            "Origins",
            doc1,
            extract_graph_data_with_doc(doc1, "doc-1", 1),
        );
        graph.upsert_document_data(
            "doc-2",
            "Team",
            doc2,
            extract_graph_data_with_doc(doc2, "doc-2", 1),
        );
        graph.upsert_document_data(
            "doc-3",
            "Products",
            doc3,
            extract_graph_data_with_doc(doc3, "doc-3", 1),
        );

        let trace = query_knowledge_graph(&graph, "How is Knowledge Mapper connected to Boston?")
            .expect("path should be found across docs");
        assert!(trace.answer.contains("Jane Doe"));
        assert!(trace.answer.contains("Meridian Labs"));
        assert!(trace.answer.contains("Boston"));
        assert!(trace.trace_path.iter().any(|s| s.doc_id == "doc-1"));
        assert!(trace.trace_path.iter().any(|s| s.doc_id == "doc-2"));

        let when_trace = query_knowledge_graph(&graph, "When was Knowledge Mapper conceived?")
            .expect("when query succeeds");
        assert!(when_trace.answer.contains("Nov 1st"));

        let empty_err = query_knowledge_graph(&graph, "   ");
        assert_eq!(empty_err, Err(QueryError::EmptyQuery));
    }

    #[test]
    fn a_place_question_walks_to_the_place_from_one_name() {
        let mut graph = Graph::new();
        let doc = "The Heron Telescope uses the Glasswing Mirror.\nFerrule Workshop manufactured the Glasswing Mirror.\nFerrule Workshop is located in Tovenport.";
        graph.upsert_document_data("d", "d", doc, extract_graph_data_with_doc(doc, "d", 1));
        let trace =
            query_knowledge_graph(&graph, "Which town made the mirror in the Heron Telescope?")
                .unwrap();
        assert!(trace.answer.contains("Tovenport"), "{}", trace.answer);
        assert!(trace.trace_path.iter().any(|s| s.line == 3));
    }

    #[test]
    fn test_search_graph_ranking() {
        let mut graph = Graph::new();
        let doc = "Dr. Alice Chen founded GraphCore Labs in Zurich.";
        graph.upsert_document_data("d1", "Bio", doc, extract_graph_data_with_doc(doc, "d1", 1));

        let hits = search_graph(&graph, "GraphCore");
        assert!(!hits.nodes.is_empty());
        assert_eq!(hits.nodes[0].label, "GraphCore Labs");
        assert!(!hits.edges.is_empty());
    }

    #[test]
    fn test_query_framing_and_zero_hit_clarity() {
        let mut graph = Graph::new();
        graph.nodes.push(Node {
            id: "mac_os".to_string(),
            label: "Mac OS".to_string(),
            kind: Some("Technology".to_string()),
            aliases: vec![],
            attributions: vec![],
        });

        // Add a node with an interrogative label (simulate legacy/unfiltered store)
        graph.nodes.push(Node {
            id: "what".to_string(),
            label: "What".to_string(),
            kind: Some("Concept".to_string()),
            aliases: vec![],
            attributions: vec![],
        });
        graph.edges.push(Edge {
            from: "what".to_string(),
            to: "live".to_string(),
            relation: "OWNS".to_string(),
            attributions: vec![],
        });

        // Query asking about Mac OS must target Mac OS, ignoring 'What', and report zero relations truthfully
        let res = query_knowledge_graph(&graph, "What connects to Mac OS?")
            .expect("query should succeed");
        assert!(res.answer.contains("Mac OS"));
        assert!(res
            .answer
            .contains("no connecting relationships were documented"));
        assert!(!res.answer.contains("What owns"));
    }
}
