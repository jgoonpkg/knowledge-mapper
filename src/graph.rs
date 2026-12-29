use crate::error::Error;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

/// Links an extracted entity or relationship back to its exact origin in a source document.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Hash)]
pub struct SourceSpan {
    #[serde(default)]
    pub doc_id: String,
    pub line: usize,
    pub start: usize,
    pub end: usize,
    pub excerpt: String,
}

impl SourceSpan {
    /// Creates a new [`SourceSpan`] with an empty `doc_id` (suitable for standalone chunks).
    pub fn new(line: usize, start: usize, end: usize, excerpt: impl Into<String>) -> Self {
        Self {
            doc_id: String::new(),
            line,
            start,
            end,
            excerpt: excerpt.into(),
        }
    }

    /// Attaches a document identifier to this span.
    pub fn with_doc_id(mut self, doc_id: impl Into<String>) -> Self {
        self.doc_id = doc_id.into();
        self
    }
}

/// An entity extracted from a single text chunk before graph-level deduplication.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Entity {
    pub name: String,
    #[serde(rename = "type")]
    pub entity_type: String,
    pub attribution: SourceSpan,
}

/// A relationship extracted from a single text chunk before graph-level deduplication.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Relationship {
    pub source: String,
    pub target: String,
    #[serde(rename = "type")]
    pub rel_type: String,
    pub attribution: SourceSpan,
}

/// Per-chunk extraction result containing attributed entities and relationships.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct GraphData {
    pub entities: Vec<Entity>,
    pub relationships: Vec<Relationship>,
}

impl GraphData {
    /// How many different entities and relationships there are, however often each is mentioned.
    pub fn distinct_counts(&self) -> (usize, usize) {
        let names: HashSet<String> = self
            .entities
            .iter()
            .map(|e| normalize_id(&e.name))
            .collect();
        let links: HashSet<(String, String, String)> = self
            .relationships
            .iter()
            .map(|r| {
                (
                    normalize_id(&r.source),
                    normalize_relation(&r.rel_type),
                    normalize_id(&r.target),
                )
            })
            .collect();
        (names.len(), links.len())
    }
}

/// Stores an ingested source document so attributions can be inspected and highlighted.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DocumentRecord {
    pub id: String,
    pub title: String,
    pub content: String,
}

/// Compares the offset first: a common name can have thousands of spans.
fn has_span(spans: &[SourceSpan], span: &SourceSpan) -> bool {
    spans.iter().any(|s| s.start == span.start && s == span)
}

/// A canonicalized node in the attributed knowledge graph.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Node {
    pub id: String,
    pub label: String,
    pub kind: Option<String>,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub attributions: Vec<SourceSpan>,
}

impl Node {
    /// Constructs a new node with a normalized identifier derived from `label`.
    pub fn new(label: impl Into<String>) -> Self {
        let label = label.into();
        let id = normalize_id(&label);
        Self {
            id,
            label,
            kind: None,
            aliases: Vec::new(),
            attributions: Vec::new(),
        }
    }

    /// Sets the semantic kind/type for this node.
    pub fn with_kind(mut self, kind: impl Into<String>) -> Self {
        let kind = kind.into();
        if !kind.is_empty() {
            self.kind = Some(kind);
        }
        self
    }

    /// Adds a deduplicated source attribution span to this node.
    pub fn add_attribution(&mut self, span: SourceSpan) {
        if !has_span(&self.attributions, &span) {
            self.attributions.push(span);
        }
    }

    /// Adds an alternative surface form if it differs from the canonical label.
    pub fn add_alias(&mut self, alias: impl Into<String>) {
        let alias = alias.into();
        let trimmed = alias.trim();
        if !trimmed.is_empty()
            && !self.label.eq_ignore_ascii_case(trimmed)
            && !self.aliases.iter().any(|a| a.eq_ignore_ascii_case(trimmed))
        {
            self.aliases.push(trimmed.to_string());
        }
    }
}

/// A canonicalized directed edge between two nodes in the knowledge graph.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Edge {
    pub from: String,
    pub to: String,
    pub relation: String,
    #[serde(default)]
    pub attributions: Vec<SourceSpan>,
}

impl Edge {
    /// Constructs a new directed edge using normalized endpoint IDs and an uppercase relation type.
    pub fn new(
        from: impl Into<String>,
        relation: impl Into<String>,
        to: impl Into<String>,
    ) -> Self {
        Self {
            from: normalize_id(&from.into()),
            to: normalize_id(&to.into()),
            relation: normalize_relation(&relation.into()),
            attributions: Vec::new(),
        }
    }

    /// Adds a deduplicated source attribution span to this edge.
    pub fn add_attribution(&mut self, span: SourceSpan) {
        if !has_span(&self.attributions, &span) {
            self.attributions.push(span);
        }
    }
}

/// The singulars an English plural could come from, most likely first. Only the last word changes.
pub(crate) fn singular_of(name: &str) -> Vec<String> {
    if name.len() < 4
        || !name.ends_with('s')
        || ["ss", "us", "is", "news"].iter().any(|e| name.ends_with(e))
    {
        return Vec::new();
    }
    let mut out = Vec::new();
    if let Some(stem) = name.strip_suffix("ies") {
        out.push(format!("{stem}y"));
    }
    if let Some(stem) = name.strip_suffix("es") {
        if ["s", "x", "z", "ch", "sh"]
            .iter()
            .any(|e| stem.ends_with(e))
        {
            out.push(stem.to_string());
        }
    }
    out.push(name[..name.len() - 1].to_string());
    out
}

/// Whether `word` is usually capitalised where English would not require it: mid-sentence.
fn mostly_capitalised(text: &str, word: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let (mut capital, mut plain) = (0usize, 0usize);
    for (at, _) in lower.match_indices(&word.to_ascii_lowercase()) {
        let before = text[..at].trim_end_matches(' ').chars().next_back();
        let whole = !text[at + word.len()..].starts_with(char::is_alphanumeric);
        if whole
            && before.is_some_and(|c| c.is_lowercase() || c == ',')
            && text[..at].ends_with(' ')
        {
            if text[at..].starts_with(char::is_uppercase) {
                capital += 1;
            } else {
                plain += 1;
            }
        }
    }
    capital > plain
}

/// Persistent, multi-document attributed knowledge graph.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Graph {
    #[serde(default)]
    pub documents: BTreeMap<String, DocumentRecord>,
    pub nodes: Vec<Node>,
    pub edges: Vec<Edge>,
}

impl Graph {
    /// Creates an empty knowledge graph.
    pub fn new() -> Self {
        Self::default()
    }

    /// Inserts or merges a node by normalized ID, preserving aliases, kind, and attributions.
    pub fn add_node(&mut self, node: Node) {
        if node.id.is_empty() {
            return;
        }
        if let Some(existing) = self.nodes.iter_mut().find(|n| n.id == node.id) {
            if should_replace_kind(existing.kind.as_deref(), node.kind.as_deref()) {
                existing.kind = node.kind.clone();
            }
            existing.add_alias(&node.label);
            for alias in &node.aliases {
                existing.add_alias(alias);
            }
            for span in node.attributions {
                existing.add_attribution(span);
            }
        } else {
            self.nodes.push(node);
        }
    }

    /// Inserts or merges a directed edge by `(from, relation, to)`, accumulating attributions.
    pub fn add_edge(&mut self, edge: Edge) {
        if edge.from.is_empty() || edge.to.is_empty() || edge.relation.is_empty() {
            return;
        }
        if let Some(existing) = self
            .edges
            .iter_mut()
            .find(|e| e.from == edge.from && e.to == edge.to && e.relation == edge.relation)
        {
            for span in edge.attributions {
                existing.add_attribution(span);
            }
        } else {
            self.edges.push(edge);
        }
    }

    /// Merges another [`Graph`] into `self`, including documents, nodes, and edges.
    pub fn merge(&mut self, other: Graph) {
        for (doc_id, doc) in other.documents {
            self.documents.insert(doc_id, doc);
        }
        for node in other.nodes {
            self.add_node(node);
        }
        for edge in other.edges {
            self.add_edge(edge);
        }
    }

    /// Merges a chunk-level [`GraphData`] extraction into `self`, attaching `doc_id` to spans
    /// whose `doc_id` is currently empty.
    pub fn merge_graph_data(&mut self, data: GraphData, doc_id: Option<&str>) {
        for entity in data.entities {
            let mut span = entity.attribution;
            if span.doc_id.is_empty() {
                if let Some(id) = doc_id {
                    span.doc_id = id.to_string();
                }
            }
            let mut node = Node::new(&entity.name).with_kind(&entity.entity_type);
            node.add_attribution(span);
            self.add_node(node);
        }

        for rel in data.relationships {
            let mut span = rel.attribution;
            if span.doc_id.is_empty() {
                if let Some(id) = doc_id {
                    span.doc_id = id.to_string();
                }
            }

            // Ensure both endpoint nodes exist even if an extractor emitted a bare relationship.
            if self.find_node(&rel.source).is_none() {
                let mut src_node = Node::new(&rel.source).with_kind("Entity");
                src_node.add_attribution(span.clone());
                self.add_node(src_node);
            }
            if self.find_node(&rel.target).is_none() {
                let mut tgt_node = Node::new(&rel.target).with_kind("Entity");
                tgt_node.add_attribution(span.clone());
                self.add_node(tgt_node);
            }

            let mut edge = Edge::new(&rel.source, &rel.rel_type, &rel.target);
            edge.add_attribution(span);
            self.add_edge(edge);
        }
    }

    /// Registers a document and merges extracted [`GraphData`] under its `doc_id`.
    /// If `doc_id` already existed, previous attributions from that document are replaced cleanly.
    pub fn upsert_document_data(
        &mut self,
        doc_id: impl Into<String>,
        title: impl Into<String>,
        content: impl Into<String>,
        data: GraphData,
    ) {
        let doc_id = doc_id.into();
        let title = title.into();
        let content = content.into();

        if self.documents.contains_key(&doc_id) {
            self.remove_document(&doc_id);
        }

        self.documents.insert(
            doc_id.clone(),
            DocumentRecord {
                id: doc_id.clone(),
                title,
                content,
            },
        );
        self.merge_graph_data(data, Some(&doc_id));
        self.merge_plurals(&doc_id);
    }

    /// Folds a plural node into its singular when one document mentions both.
    fn merge_plurals(&mut self, doc_id: &str) {
        let Some(content) = self.documents.get(doc_id).map(|d| d.content.clone()) else {
            return;
        };
        let here = |n: &Node| n.attributions.iter().any(|s| s.doc_id == doc_id);
        let singles: HashSet<&str> = self
            .nodes
            .iter()
            .filter(|n| here(n))
            .map(|n| n.id.as_str())
            .collect();
        let mut pairs: Vec<(String, String)> = Vec::new();
        let only_here = |n: &&Node| n.attributions.iter().all(|s| s.doc_id == doc_id);
        for node in self.nodes.iter().filter(|n| here(n)).filter(only_here) {
            let Some(singular) = singular_of(&node.label.to_lowercase())
                .into_iter()
                .map(|s| normalize_id(&s))
                .find(|id| *id != node.id && singles.contains(id.as_str()))
            else {
                continue;
            };
            // A plural written as a name ("Windows") is not the plural of the common word.
            let one = self
                .nodes
                .iter()
                .find(|n| n.id == singular)
                .map(|n| n.label.clone());
            if mostly_capitalised(&content, &node.label)
                && !one.is_some_and(|label| mostly_capitalised(&content, &label))
            {
                continue;
            }
            pairs.push((node.id.clone(), singular));
        }
        for (plural, singular) in pairs {
            self.merge_nodes(&plural, &singular);
        }
    }

    /// Removes a document and prunes any attributions, nodes, or edges sourced solely from it.
    pub fn remove_document(&mut self, doc_id: &str) -> bool {
        let existed = self.documents.remove(doc_id).is_some();
        if existed {
            self.forget_evidence(doc_id);
        }
        existed
    }

    /// Prunes what rested only on `doc_id`. Items that never had a citation are left alone.
    fn forget_evidence(&mut self, doc_id: &str) {
        let cites = |spans: &[SourceSpan]| spans.iter().any(|s| s.doc_id == doc_id);
        let mut loose: HashSet<String> = HashSet::new();
        self.edges.retain_mut(|e| {
            if !cites(&e.attributions) {
                return true;
            }
            e.attributions.retain(|s| s.doc_id != doc_id);
            if e.attributions.is_empty() {
                loose.extend([e.from.clone(), e.to.clone()]);
            }
            !e.attributions.is_empty()
        });
        for node in &mut self.nodes {
            if cites(&node.attributions) {
                node.attributions.retain(|s| s.doc_id != doc_id);
                loose.insert(node.id.clone());
            }
        }

        // Keep nodes that still have attributions or participate in remaining edges.
        for edge in &self.edges {
            loose.remove(&edge.from);
            loose.remove(&edge.to);
        }
        self.nodes
            .retain(|n| !n.attributions.is_empty() || !loose.contains(&n.id));
    }

    /// Writes `app`'s documents into the shared store at `path` without touching the others.
    /// Documents named in `removed` are dropped; `wipe_unmanaged` drops everything not in `app`.
    /// A store that cannot be loaded is returned as an error and left as it is.
    pub fn merge_into_store(
        path: &Path,
        app: Graph,
        removed: &[String],
        wipe_unmanaged: bool,
    ) -> Result<(), String> {
        let _lock = lock_store(path)?;
        let stored = load_graph(path)?;
        let mut merged = if wipe_unmanaged {
            Graph::new()
        } else {
            stored.clone()
        };
        for doc_id in removed.iter().chain(app.documents.keys()) {
            merged.remove_document(doc_id);
        }
        merged.merge(app);
        if merged == stored && path.exists() {
            return Ok(());
        }
        merged
            .save_to_file(path)
            .map_err(|e| format!("cannot save {}: {}", path.display(), e))
    }

    /// Saves an editor's graph to a store other programs also write. `base` is what the editor last
    /// read or wrote: if the store has moved on since, only the editor's own changes are applied to it.
    /// An unreadable store is an error and is left as it is.
    pub fn save_over(&mut self, path: &Path, base: &mut Graph) -> Result<(), String> {
        let _lock = lock_store(path)?;
        if path.exists() {
            let stored = load_graph(path)?;
            if stored != *base {
                *self = three_way(base, self, stored);
            }
        }
        self.save_to_file(path)
            .map_err(|e| format!("cannot save {}: {}", path.display(), e))?;
        *base = self.clone();
        Ok(())
    }

    /// Finds a node by normalized ID, label, or alias.
    pub fn find_node(&self, label_or_id: &str) -> Option<&Node> {
        let id = normalize_id(label_or_id);
        self.nodes.iter().find(|n| {
            n.id == id
                || n.label.eq_ignore_ascii_case(label_or_id)
                || n.aliases
                    .iter()
                    .any(|a| a.eq_ignore_ascii_case(label_or_id) || normalize_id(a) == id)
        })
    }

    /// Returns all edges connected to `node_id` (both outgoing and incoming).
    pub fn incident_edges(&self, node_id: &str) -> Vec<&Edge> {
        let id = normalize_id(node_id);
        self.edges
            .iter()
            .filter(|e| e.from == id || e.to == id)
            .collect()
    }

    /// Renames a node's display label while keeping its canonical ID and adding the old label as an alias.
    pub fn rename_node(&mut self, node_id: &str, new_label: &str) -> bool {
        let new_trimmed = new_label.trim();
        if new_trimmed.is_empty() {
            return false;
        }
        let norm = normalize_id(node_id);
        if let Some(node) = self.nodes.iter_mut().find(|n| n.id == norm) {
            let old_label = node.label.clone();
            node.add_alias(old_label);
            node.label = new_trimmed.to_string();
            true
        } else {
            false
        }
    }

    /// Merges `source_id` into `target_id`, combining aliases, attributions, and rewiring edges.
    pub fn merge_nodes(&mut self, source_id: &str, target_id: &str) -> bool {
        let src_norm = normalize_id(source_id);
        let tgt_norm = normalize_id(target_id);
        if src_norm == tgt_norm {
            return false;
        }
        let Some(src_idx) = self.nodes.iter().position(|n| n.id == src_norm) else {
            return false;
        };
        if !self.nodes.iter().any(|n| n.id == tgt_norm) {
            return false;
        }
        let src_node = self.nodes.remove(src_idx);
        if let Some(tgt_node) = self.nodes.iter_mut().find(|n| n.id == tgt_norm) {
            tgt_node.add_alias(&src_node.label);
            for alias in src_node.aliases {
                tgt_node.add_alias(alias);
            }
            for span in src_node.attributions {
                tgt_node.add_attribution(span);
            }
        }

        let old_edges = std::mem::take(&mut self.edges);
        for mut edge in old_edges {
            if edge.from == src_norm {
                edge.from = tgt_norm.clone();
            }
            if edge.to == src_norm {
                edge.to = tgt_norm.clone();
            }
            if edge.from != edge.to {
                self.add_edge(edge);
            }
        }
        true
    }

    /// Deletes a node and all incident edges.
    pub fn delete_node(&mut self, node_id: &str) -> bool {
        let norm = normalize_id(node_id);
        let before = self.nodes.len();
        self.nodes.retain(|n| n.id != norm);
        self.edges.retain(|e| e.from != norm && e.to != norm);
        self.nodes.len() < before
    }

    /// Deletes a specific directed edge.
    pub fn delete_edge(&mut self, from: &str, relation: &str, to: &str) -> bool {
        let f = normalize_id(from);
        let t = normalize_id(to);
        let r = normalize_relation(relation);
        let before = self.edges.len();
        self.edges
            .retain(|e| !(e.from == f && e.to == t && e.relation == r));
        self.edges.len() < before
    }

    /// Exports the graph as a Mermaid `flowchart LR` diagram.
    pub fn to_mermaid(&self) -> String {
        let mut out = String::from("flowchart LR\n");
        // Mermaid node names cannot hold "+" or "#".
        let name = |id: &str| id.replace('+', "_plus").replace('#', "_sharp");
        for node in &self.nodes {
            let safe_label = node.label.replace('"', "'");
            out.push_str(&format!("    {}[\"{}\"]\n", name(&node.id), safe_label));
        }
        for edge in &self.edges {
            out.push_str(&format!(
                "    {} -->|{}| {}\n",
                name(&edge.from),
                edge.relation,
                name(&edge.to)
            ));
        }
        out
    }

    /// Exports the graph as a Markdown report with attributed source citations.
    pub fn to_markdown_report(&self) -> String {
        let mut out = String::from("# Knowledge Graph Report\n\n## Entities\n");
        for node in &self.nodes {
            let kind = node.kind.as_deref().unwrap_or("Entity");
            out.push_str(&format!("- **{}** (`{}`)\n", node.label, kind));
        }
        out.push_str("\n## Relationships & Attributions\n");
        for edge in &self.edges {
            let src = self
                .find_node(&edge.from)
                .map(|n| n.label.as_str())
                .unwrap_or(&edge.from);
            let tgt = self
                .find_node(&edge.to)
                .map(|n| n.label.as_str())
                .unwrap_or(&edge.to);
            out.push_str(&format!(
                "- **{}** —[{}]--> **{}**\n",
                src, edge.relation, tgt
            ));
            for sp in &edge.attributions {
                out.push_str(&format!(
                    "  - Citation (`{}` L{}): \"{}\"\n",
                    if sp.doc_id.is_empty() {
                        "chunk"
                    } else {
                        &sp.doc_id
                    },
                    sp.line,
                    sp.excerpt
                ));
            }
        }
        out
    }

    /// Exports all relationships as CSV (`source,relation,target,doc_id,line,excerpt`).
    pub fn to_csv(&self) -> String {
        let mut out = String::from("source,relation,target,doc_id,line,excerpt\n");
        for edge in &self.edges {
            let src = self
                .find_node(&edge.from)
                .map(|n| n.label.as_str())
                .unwrap_or(&edge.from);
            let tgt = self
                .find_node(&edge.to)
                .map(|n| n.label.as_str())
                .unwrap_or(&edge.to);
            if let Some(sp) = edge.attributions.first() {
                out.push_str(&format!(
                    "\"{}\",\"{}\",\"{}\",\"{}\",{},\"{}\"\n",
                    src.replace('"', "\"\""),
                    edge.relation.replace('"', "\"\""),
                    tgt.replace('"', "\"\""),
                    sp.doc_id.replace('"', "\"\""),
                    sp.line,
                    sp.excerpt.replace('"', "\"\"")
                ));
            } else {
                out.push_str(&format!(
                    "\"{}\",\"{}\",\"{}\",\"\",0,\"\"\n",
                    src.replace('"', "\"\""),
                    edge.relation.replace('"', "\"\""),
                    tgt.replace('"', "\"\"")
                ));
            }
        }
        out
    }

    /// Converts the unified graph back into a flat [`GraphData`] snapshot.
    pub fn to_graph_data(&self) -> GraphData {
        let entities = self
            .nodes
            .iter()
            .map(|n| Entity {
                name: n.label.clone(),
                entity_type: n.kind.clone().unwrap_or_else(|| "Entity".to_string()),
                attribution: n
                    .attributions
                    .first()
                    .cloned()
                    .unwrap_or_else(|| SourceSpan::new(1, 0, 0, &n.label)),
            })
            .collect();

        let relationships = self
            .edges
            .iter()
            .map(|e| Relationship {
                source: self
                    .find_node(&e.from)
                    .map(|n| n.label.clone())
                    .unwrap_or_else(|| e.from.clone()),
                target: self
                    .find_node(&e.to)
                    .map(|n| n.label.clone())
                    .unwrap_or_else(|| e.to.clone()),
                rel_type: e.relation.clone(),
                attribution: e
                    .attributions
                    .first()
                    .cloned()
                    .unwrap_or_else(|| SourceSpan::new(1, 0, 0, &e.relation)),
            })
            .collect();

        GraphData {
            entities,
            relationships,
        }
    }

    /// Builds a [`Graph`] from a standalone [`GraphData`] extraction.
    pub fn from_graph_data(data: GraphData, doc_id: Option<&str>) -> Self {
        let mut graph = Self::new();
        graph.merge_graph_data(data, doc_id);
        graph
    }

    /// Serializes the graph to pretty-printed JSON.
    pub fn to_json(&self) -> Result<String, Error> {
        Ok(serde_json::to_string_pretty(self)?)
    }

    /// Deserializes a graph from JSON.
    pub fn from_json(input: &str) -> Result<Self, Error> {
        let mut graph: Graph = serde_json::from_str(input)?;
        // Ensure node IDs and edge endpoints are normalized even for hand-edited JSON.
        for node in &mut graph.nodes {
            if node.id.is_empty() {
                node.id = normalize_id(&node.label);
            }
        }
        for edge in &mut graph.edges {
            edge.from = normalize_id(&edge.from);
            edge.to = normalize_id(&edge.to);
            edge.relation = normalize_relation(&edge.relation);
        }
        Ok(graph)
    }

    pub fn data_dir() -> std::path::PathBuf {
        if let Some(custom) = std::env::var_os("KM_DATA_DIR") {
            return std::path::PathBuf::from(custom);
        }
        if let Some(home) = std::env::var_os("HOME") {
            std::path::PathBuf::from(home).join(".knowledge_mapper")
        } else {
            std::path::PathBuf::from(".knowledge_mapper")
        }
    }

    /// Returns the default persistent storage path (`~/.knowledge_mapper/graph.json`).
    pub fn default_storage_path() -> std::path::PathBuf {
        Self::data_dir().join("graph.json")
    }

    /// Returns the storage path for a named workspace (`~/.knowledge_mapper/workspaces/<name>.json`).
    pub fn workspace_path(name: &str) -> std::path::PathBuf {
        let safe_name = normalize_id(name);
        let file_name = if safe_name.is_empty() {
            "default.json".to_string()
        } else {
            format!("{}.json", safe_name)
        };
        Self::data_dir().join("workspaces").join(file_name)
    }

    /// Lists available saved workspace names.
    pub fn list_workspaces() -> Vec<String> {
        let dir = Self::data_dir().join("workspaces");
        let mut names = Vec::new();
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.extension().and_then(|e| e.to_str()) == Some("json") {
                    if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                        names.push(stem.to_string());
                    }
                }
            }
        }
        if names.is_empty() {
            names.push("default".to_string());
        } else {
            names.sort();
        }
        names
    }

    /// Persists the graph as JSON to `path`, creating parent directories and writing atomically.
    pub fn save_to_file(&self, path: impl AsRef<Path>) -> Result<(), Error> {
        let path = path.as_ref();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        use std::io::Write;
        let json = self.to_json()?;
        if path.exists() {
            let bak = path.with_extension("json.bak");
            let _ = fs::copy(path, &bak);
        }
        let tmp_path = path.with_extension("json.tmp");
        {
            let mut f = fs::File::create(&tmp_path)?;
            f.write_all(json.as_bytes())?;
            f.sync_all()?;
        }
        fs::rename(&tmp_path, path)?;
        Ok(())
    }

    /// Loads a JSON-serialized graph from `path`.
    pub fn load_from_file(path: impl AsRef<Path>) -> Result<Self, Error> {
        let content = fs::read_to_string(path)?;
        Self::from_json(&content)
    }
}

/// Applies what changed from `base` to `ours` on top of `theirs`.
fn three_way(base: &Graph, ours: &Graph, theirs: Graph) -> Graph {
    let mut out = theirs;
    for (id, doc) in &ours.documents {
        if base.documents.get(id) != Some(doc) {
            out.documents.insert(id.clone(), doc.clone());
        }
    }
    for id in base
        .documents
        .keys()
        .filter(|id| !ours.documents.contains_key(*id))
    {
        // A version saved since then is not the one I removed.
        if out.documents.get(id) == base.documents.get(id) {
            out.documents.remove(id);
        }
    }
    apply_changes(
        &mut out.nodes,
        &base.nodes,
        &ours.nodes,
        |n| n.id.clone(),
        |n| &mut n.attributions,
    );
    apply_changes(
        &mut out.edges,
        &base.edges,
        &ours.edges,
        |e| (e.from.clone(), e.relation.clone(), e.to.clone()),
        |e| &mut e.attributions,
    );
    // An item I edited still carries citations of documents that were removed meanwhile.
    for id in base.documents.keys() {
        if !out.documents.contains_key(id) {
            out.forget_evidence(id);
        }
    }
    out
}

/// Three-way merge of nodes or edges. Citations added elsewhere survive my edits and removals.
fn apply_changes<T: Clone + PartialEq, K: std::hash::Hash + Eq>(
    out: &mut Vec<T>,
    base: &[T],
    ours: &[T],
    key: impl Fn(&T) -> K,
    spans: impl Fn(&mut T) -> &mut Vec<SourceSpan>,
) {
    let before: std::collections::HashMap<K, &T> = base.iter().map(|x| (key(x), x)).collect();
    let mine: std::collections::HashMap<K, &T> = ours.iter().map(|x| (key(x), x)).collect();
    let spans_of = |item: &T| spans(&mut item.clone()).clone();

    out.retain_mut(
        |item| match (before.get(&key(item)), mine.get(&key(item))) {
            (Some(old), None) => {
                let old = spans_of(old);
                spans(item).retain(|s| !old.contains(s));
                !spans(item).is_empty()
            }
            _ => true,
        },
    );

    for item in ours {
        let old = before.get(&key(item));
        if old == Some(&item) {
            continue;
        }
        let old_spans = old.map(|o| spans_of(o)).unwrap_or_default();
        let at = out.iter().position(|x| key(x) == key(item));
        let theirs = at.map(|i| spans_of(&out[i]));
        let mut merged = item.clone();
        if let Some(theirs) = theirs {
            spans(&mut merged).retain(|s| !old_spans.contains(s) || theirs.contains(s));
            for span in theirs {
                if !old_spans.contains(&span) && !spans(&mut merged).contains(&span) {
                    spans(&mut merged).push(span);
                }
            }
        }
        match at {
            Some(i) => out[i] = merged,
            None => out.push(merged),
        }
    }
}

/// Missing file means an empty graph; an unreadable or corrupt one is an error,
/// so it is never replaced by an empty graph on the next save.
pub fn load_graph(path: &Path) -> Result<Graph, String> {
    if !path
        .try_exists()
        .map_err(|e| format!("cannot access {}: {}", path.display(), e))?
    {
        return Ok(Graph::new());
    }
    Graph::load_from_file(path).map_err(|e| {
        format!("cannot load {} ({}); it was left untouched. Restore it from graph.json.bak or repair it.", path.display(), e)
    })
}

/// Serialises read-modify-write between concurrent processes. Released on drop.
pub fn lock_store(path: &Path) -> Result<fs::File, String> {
    let lock_path: PathBuf = path.with_extension("json.lock");
    let open = || -> std::io::Result<fs::File> {
        if let Some(dir) = lock_path.parent() {
            fs::create_dir_all(dir)?;
        }
        let file = fs::File::options()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&lock_path)?;
        file.lock()?;
        Ok(file)
    };
    open().map_err(|e| format!("cannot lock {}: {}", lock_path.display(), e))
}

/// Normalizes an entity label into a canonical snake_case identifier.
pub fn normalize_id(label: &str) -> String {
    label
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || c == '+' || c == '#' {
                c
            } else {
                '_'
            }
        })
        .collect::<String>()
        .split('_')
        // Kept only after a word ("c++", "c#"); a leading "#" or "+" is punctuation.
        .map(|s| s.trim_start_matches(['+', '#']))
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("_")
}

/// Normalizes a relationship type into canonical SCREAMING_SNAKE_CASE.
pub fn normalize_relation(rel: &str) -> String {
    rel.trim()
        .to_uppercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { '_' })
        .collect::<String>()
        .split('_')
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("_")
}

fn should_replace_kind(existing: Option<&str>, incoming: Option<&str>) -> bool {
    let Some(inc) = incoming else {
        return false;
    };
    match existing {
        None => true,
        Some(cur) => {
            let generic = ["Entity", "Concept", "Artifact"];
            generic.contains(&cur) && !generic.contains(&inc)
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedSpan {
    pub before: String,
    pub matched: String,
    pub after: String,
    pub line: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpanError {
    MissingDocument(String),
    OutOfRange {
        start: usize,
        end: usize,
        len: usize,
    },
    InvalidUtf8Boundary {
        start: usize,
        end: usize,
    },
    ExcerptMismatch {
        expected: String,
        actual: String,
    },
}

pub fn normalize_text(input: &str) -> String {
    input.replace("\r\n", "\n").replace('\r', "\n")
}

/// Safely resolves a [`SourceSpan`] against `graph.documents`, returning surrounding context lines
/// without panicking on stale offsets or invalid UTF-8 boundaries.
pub fn resolve_span(
    graph: &Graph,
    span: &SourceSpan,
    context_lines: usize,
) -> Result<ResolvedSpan, SpanError> {
    let doc = graph
        .documents
        .get(&span.doc_id)
        .ok_or_else(|| SpanError::MissingDocument(span.doc_id.clone()))?;
    let content = &doc.content;
    if span.start > span.end || span.end > content.len() {
        return Err(SpanError::OutOfRange {
            start: span.start,
            end: span.end,
            len: content.len(),
        });
    }
    if !content.is_char_boundary(span.start) || !content.is_char_boundary(span.end) {
        return Err(SpanError::InvalidUtf8Boundary {
            start: span.start,
            end: span.end,
        });
    }
    let Some(matched) = content.get(span.start..span.end) else {
        return Err(SpanError::OutOfRange {
            start: span.start,
            end: span.end,
            len: content.len(),
        });
    };
    if matched != span.excerpt {
        return Err(SpanError::ExcerptMismatch {
            expected: span.excerpt.clone(),
            actual: matched.to_string(),
        });
    }
    let line = content[..span.start].matches('\n').count() + 1;
    let before = if context_lines == 0 {
        String::new()
    } else {
        let line_start = content[..span.start].rfind('\n').map_or(0, |i| i + 1);
        let prefix_lines: Vec<&str> = content[..line_start].lines().collect();
        let keep = prefix_lines.len().saturating_sub(context_lines);
        let mut s = prefix_lines[keep..].join("\n");
        if !s.is_empty() {
            s.push('\n');
        }
        s.push_str(&content[line_start..span.start]);
        s
    };
    let after = if context_lines == 0 {
        String::new()
    } else {
        let rest = &content[span.end..];
        let mut taken = Vec::new();
        for (idx, l) in rest.split('\n').enumerate() {
            if idx > context_lines {
                break;
            }
            taken.push(l);
        }
        taken.join("\n")
    };
    Ok(ResolvedSpan {
        before,
        matched: matched.to_string(),
        after,
        line,
    })
}

impl Graph {
    /// Verifies every attribution span against stored document contents, and that every edge
    /// joins two nodes that exist.
    pub fn verify(&self) -> (usize, Vec<String>) {
        let mut checked = 0usize;
        let mut errors = Vec::new();
        let problem = |span: &SourceSpan| match resolve_span(self, span, 0) {
            Err(e) => Some(format!("{e:?}")),
            Ok(r) if r.line != span.line => Some(format!(
                "cites line {} but is on line {}",
                span.line, r.line
            )),
            Ok(_) => None,
        };
        for node in &self.nodes {
            for span in &node.attributions {
                checked += 1;
                if let Some(e) = problem(span) {
                    errors.push(format!("node '{}': {}", node.label, e));
                }
            }
        }
        let ids: HashSet<&str> = self.nodes.iter().map(|n| n.id.as_str()).collect();
        for edge in &self.edges {
            for end in [&edge.from, &edge.to] {
                if !ids.contains(end.as_str()) {
                    errors.push(format!(
                        "edge '{} -> {}': no entity '{}'",
                        edge.from, edge.to, end
                    ));
                }
            }
            for span in &edge.attributions {
                checked += 1;
                if let Some(e) = problem(span) {
                    errors.push(format!("edge '{} -> {}': {}", edge.from, edge.to, e));
                }
            }
        }
        (checked, errors)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_graph_roundtrip_and_deduplication() {
        let mut graph = Graph::new();
        let data1 = GraphData {
            entities: vec![
                Entity {
                    name: "Knowledge Mapper".to_string(),
                    entity_type: "Artifact".to_string(),
                    attribution: SourceSpan::new(1, 4, 20, "Knowledge Mapper"),
                },
                Entity {
                    name: "Jane Doe".to_string(),
                    entity_type: "Person".to_string(),
                    attribution: SourceSpan::new(1, 38, 46, "Jane Doe"),
                },
            ],
            relationships: vec![Relationship {
                source: "Jane Doe".to_string(),
                target: "Knowledge Mapper".to_string(),
                rel_type: "CONCEIVED".to_string(),
                attribution: SourceSpan::new(1, 25, 46, "conceived by Jane Doe"),
            }],
        };

        graph.upsert_document_data(
            "doc-1",
            "Intro",
            "The Knowledge Mapper was conceived by Jane Doe.",
            data1,
        );

        let data2 = GraphData {
            entities: vec![Entity {
                name: "Knowledge Mapper".to_string(),
                entity_type: "Application".to_string(),
                attribution: SourceSpan::new(1, 0, 16, "Knowledge Mapper"),
            }],
            relationships: vec![],
        };
        graph.upsert_document_data("doc-2", "Details", "Knowledge Mapper runs locally.", data2);

        let km = graph.find_node("knowledge mapper").expect("node exists");
        assert_eq!(km.kind.as_deref(), Some("Application"));
        assert_eq!(km.attributions.len(), 2);

        let json = graph.to_json().expect("serialize");
        let restored = Graph::from_json(&json).expect("deserialize");
        assert_eq!(graph, restored);

        assert!(graph.remove_document("doc-2"));
        let km_after = graph.find_node("knowledge mapper").expect("still in doc-1");
        assert_eq!(km_after.attributions.len(), 1);
        assert_eq!(km_after.attributions[0].doc_id, "doc-1");

        let tmp_path = std::env::temp_dir().join("knowledge_mapper_test_graph.json");
        graph.save_to_file(&tmp_path).expect("save to file");
        let loaded = Graph::load_from_file(&tmp_path).expect("load from file");
        let _ = std::fs::remove_file(&tmp_path);
        assert_eq!(graph, loaded);
    }

    #[test]
    fn test_resolve_span_unicode_crlf_and_bounds() {
        let raw = "Line 1: café 🎹\r\nLine 2: 東京 e\u{0301} test\r\nLine 3: end";
        let norm = normalize_text(raw);
        let mut g = Graph::new();
        g.documents.insert(
            "d1".into(),
            DocumentRecord {
                id: "d1".into(),
                title: "Test".into(),
                content: norm.clone(),
            },
        );
        let needle = "東京";
        let start = norm.find(needle).unwrap();
        let end = start + needle.len();
        let span = SourceSpan::new(2, start, end, needle).with_doc_id("d1");
        let resolved = resolve_span(&g, &span, 1).expect("unicode span resolves");
        assert_eq!(resolved.matched, "東京");
        assert_eq!(resolved.line, 2);
        assert!(resolved.before.contains("café"));

        // Bad UTF-8 boundary must return Err, never panic
        let bad_utf8 = SourceSpan::new(2, start + 1, end, needle).with_doc_id("d1");
        assert!(matches!(
            resolve_span(&g, &bad_utf8, 0),
            Err(SpanError::InvalidUtf8Boundary { .. })
        ));

        // Out-of-range must return Err, never panic
        let oob = SourceSpan::new(1, 0, norm.len() + 10, needle).with_doc_id("d1");
        assert!(matches!(
            resolve_span(&g, &oob, 0),
            Err(SpanError::OutOfRange { .. })
        ));
    }
}

#[cfg(test)]
mod naming_tests {
    use super::*;

    #[test]
    fn symbols_that_are_part_of_a_name_are_kept() {
        assert_eq!(
            ["C", "C++", "C#", "#1 Fan"].map(normalize_id),
            ["c", "c++", "c#", "1_fan"]
        );
    }

    #[test]
    fn a_new_document_does_not_rename_another_documents_entity() {
        let data = |names: &[&str]| GraphData {
            entities: names
                .iter()
                .map(|n| Entity {
                    name: (*n).to_string(),
                    entity_type: "Concept".into(),
                    attribution: SourceSpan::new(1, 0, 0, *n),
                })
                .collect(),
            relationships: Vec::new(),
        };
        let mut graph = Graph::new();
        graph.upsert_document_data("os", "os", "x", data(&["Windows"]));
        graph.upsert_document_data(
            "house",
            "house",
            "a window, two windows",
            data(&["window", "Windows"]),
        );
        assert!(graph.nodes.iter().any(|n| n.id == "windows"));
    }
}
