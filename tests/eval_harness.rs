//! Retrieval and citation evals: drive the real `--mcp` server over a suite's `corpus` and compare
//! the scores with its `baseline.json`. No model, no network. `evals` holds ordinary questions,
//! `evals/adversarial` conflicts, repeats, broken files, plurals and boilerplate.
//! Rewrite the baseline with `EVAL_UPDATE=1 cargo test --test eval_harness -- --nocapture`.

use serde_json::{json, Map, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::Instant;

struct Server {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    dir: PathBuf,
}

impl Server {
    fn start(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("km-eval-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut child = Command::new(env!("CARGO_BIN_EXE_knowledge-mapper"))
            .arg("--mcp")
            .env("KM_DATA_DIR", &dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let stdout = BufReader::new(child.stdout.take().unwrap());
        Server {
            child,
            stdin,
            stdout,
            dir,
        }
    }

    fn call(&mut self, tool: &str, args: Value) -> Value {
        let request = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": tool, "arguments": args } });
        writeln!(self.stdin, "{request}").unwrap();
        let mut line = String::new();
        self.stdout.read_line(&mut line).unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        let text = reply["result"]["content"][0]["text"].as_str().unwrap();
        assert_eq!(reply["result"]["isError"], false, "{tool}: {text}");
        serde_json::from_str(text).unwrap()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn evals() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("evals")
}

fn source_line(suite: &Path, at: &str) -> Option<String> {
    let (doc, line) = at.rsplit_once(':')?;
    let text = std::fs::read_to_string(suite.join("corpus").join(format!("{doc}.md"))).ok()?;
    text.lines()
        .nth(line.parse::<usize>().ok()?.checked_sub(1)?)
        .map(str::to_string)
}

fn list<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value[key].as_array().map_or(&[], Vec::as_slice)
}

fn same(a: &Value, b: &Value) -> bool {
    a.as_str().unwrap().to_lowercase() == b.as_str().unwrap().to_lowercase()
}

/// A cite is grounded when its quoted evidence is on that line of the fixture file, the line names
/// one of `names`, and it stays inside the `doc_id` scope.
fn grounded(suite: &Path, out: &Value, at: &str, names: &[&Value], scope: Option<&str>) -> bool {
    let (Some(line), Some(quote)) = (source_line(suite, at), out["evidence"][at].as_str()) else {
        return false;
    };
    let lower = line.to_lowercase();
    line.contains(quote.trim_matches('…'))
        && names
            .iter()
            .any(|n| lower.contains(&n.as_str().unwrap().to_lowercase()))
        && scope.is_none_or(|d| at.rsplit_once(':').is_some_and(|(doc, _)| doc == d))
}

#[derive(Default)]
struct Ratio(usize, usize);

impl Ratio {
    fn add(&mut self, ok: bool) -> bool {
        self.0 += usize::from(ok);
        self.1 += 1;
        ok
    }
    fn value(&self) -> f64 {
        (self.0 as f64 / self.1.max(1) as f64 * 1000.0).round() / 1000.0
    }
}

/// Runs every case once and returns (scores, sorted latencies in ms).
fn run(suite: &Path, name: &str, cases: &[Value]) -> (Value, Vec<f64>) {
    let mut server = Server::start(name);
    let mut files: Vec<PathBuf> = std::fs::read_dir(suite.join("corpus"))
        .unwrap()
        .map(|f| f.unwrap().path())
        .collect();
    files.sort();
    for path in files {
        let doc = path.file_stem().unwrap().to_str().unwrap();
        server.call(
            "ingest_document",
            json!({ "path_or_text": path, "doc_id": doc }),
        );
    }
    let (mut hits, mut lines) = (Ratio::default(), Ratio::default());
    let (mut ungrounded, mut latencies, mut results) = (0, Vec::new(), Map::new());
    for case in cases {
        let id = case["id"].as_str().unwrap();
        let scope = case["doc_id"].as_str();
        let mut args = json!({ "question": case["question"], "max_paths": case["max_paths"] });
        if let Some(d) = scope {
            args["doc_id"] = json!(d);
        }
        let started = Instant::now();
        let out = server.call("query_graph", args);
        latencies.push(started.elapsed().as_secs_f64() * 1000.0);

        let (matches, edges) = (list(&out, "matches"), list(&out, "edges"));
        let mut missed = Vec::new();
        // A tool answer is its ranked matches plus their relationships, so either one can carry it.
        let answers = |name: &Value| {
            matches.iter().any(|m| same(&m["label"], name))
                || edges
                    .iter()
                    .any(|e| same(&e["from"], name) || same(&e["to"], name))
        };
        for want in list(case, "entities") {
            if !hits.add(answers(want)) {
                missed.push(format!("entity {want}"));
            }
        }
        // Edge direction is the extractor's choice; only the connection is scored.
        for want in list(case, "edges") {
            let found = edges.iter().any(|e| {
                (same(&e["from"], &want[0]) && same(&e["to"], &want[1]))
                    || (same(&e["from"], &want[1]) && same(&e["to"], &want[0]))
            });
            if !hits.add(found) {
                missed.push(format!("edge {want}"));
            }
        }
        for want in list(case, "cites") {
            let at = want["at"].as_str().unwrap();
            let label = want["label"].as_str().unwrap().to_lowercase();
            assert!(
                source_line(suite, at).is_some_and(|l| l.to_lowercase().contains(&label)),
                "bad golden cite in {id}: {want}"
            );
            let names_it = |i: &&Value| {
                ["label", "from", "to"]
                    .iter()
                    .any(|k| i[*k].is_string() && same(&i[*k], &want["label"]))
            };
            let found = matches
                .iter()
                .chain(edges)
                .filter(names_it)
                .any(|i| list(i, "cite").contains(&want["at"]));
            if !lines.add(found) {
                missed.push(format!("cite {label} at {at}"));
            }
        }
        for unwanted in list(case, "absent") {
            if answers(unwanted) {
                missed.push(format!("unwanted {unwanted}"));
            }
        }
        for name in list(case, "more_cites") {
            let told = |m: &Value| same(&m["label"], name) && m["more_cites"].as_u64() > Some(0);
            if !matches.iter().any(told) {
                missed.push(format!("no word of further citations for {name}"));
            }
        }
        let expects_nothing = ["entities", "edges", "cites", "absent"]
            .iter()
            .all(|k| list(case, k).is_empty());
        if expects_nothing && !matches.is_empty() {
            let labels: Vec<_> = matches
                .iter()
                .map(|m| m["label"].as_str().unwrap())
                .collect();
            missed.push(format!("expected no match, got {labels:?}"));
        }

        let cited = matches
            .iter()
            .map(|m| (m, vec![&m["label"]]))
            .chain(edges.iter().map(|e| (e, vec![&e["from"], &e["to"]])));
        for (item, names) in cited {
            let cites = list(item, "cite");
            let bad = cites
                .iter()
                .filter(|c| !grounded(suite, &out, c.as_str().unwrap(), &names, scope))
                .count();
            // An answer with no citation at all is ungrounded too.
            let bad = bad + usize::from(cites.is_empty());
            if bad > 0 {
                missed.push(format!("{bad} ungrounded: {item}"));
            }
            ungrounded += bad;
        }
        ungrounded += out["unverified_spans_omitted"].as_u64().unwrap_or(0) as usize;
        results.insert(id.to_string(), json!(missed));
    }
    assert_eq!(server.call("verify_graph", json!({}))["ok"], true);
    latencies.sort_by(f64::total_cmp);
    let scores = json!({ "hit_at_k": hits.value(), "citation_line_accuracy": lines.value(), "ungrounded_citations": ungrounded, "cases": results });
    (scores, latencies)
}

fn regressions(base: &Value, now: &Value) -> Vec<String> {
    let mut found = Vec::new();
    for key in ["hit_at_k", "citation_line_accuracy"] {
        if now[key].as_f64() < base[key].as_f64() {
            found.push(format!("{key}: {} -> {}", base[key], now[key]));
        }
    }
    if now["ungrounded_citations"].as_u64() > base["ungrounded_citations"].as_u64() {
        found.push(format!(
            "ungrounded_citations: {} -> {}",
            base["ungrounded_citations"], now["ungrounded_citations"]
        ));
    }
    for (id, missed) in now["cases"].as_object().unwrap() {
        for miss in missed.as_array().unwrap() {
            if !list(&base["cases"], id).contains(miss) {
                found.push(format!("{id}: new failure: {miss}"));
            }
        }
    }
    found
}

#[test]
fn retrieval_and_citations_do_not_regress() {
    check(&evals(), "plain");
}

#[test]
fn adversarial_documents_do_not_regress() {
    check(&evals().join("adversarial"), "adversarial");
}

fn check(suite: &Path, name: &str) {
    let cases: Vec<Value> =
        serde_json::from_str(&std::fs::read_to_string(suite.join("cases.json")).unwrap()).unwrap();
    let (scores, latencies) = run(suite, &format!("{name}-1"), &cases);
    assert_eq!(
        run(suite, &format!("{name}-2"), &cases).0,
        scores,
        "two runs over the same corpus differ"
    );

    let percentile =
        |p: f64| latencies[((latencies.len() as f64 * p).ceil() as usize).saturating_sub(1)];
    let (p50, p95) = (percentile(0.50), percentile(0.95));
    println!(
        "{}\nlatency_ms p50={p50:.2} p95={p95:.2}",
        serde_json::to_string_pretty(&scores).unwrap()
    );

    let path = suite.join("baseline.json");
    if std::env::var_os("EVAL_UPDATE").is_some() {
        // Latency is recorded for reference only: it depends on the machine, so it never fails a run.
        let mut saved = scores.clone();
        saved["latency_ms"] =
            json!({ "p50": (p50 * 100.0).round() / 100.0, "p95": (p95 * 100.0).round() / 100.0 });
        std::fs::write(path, serde_json::to_string_pretty(&saved).unwrap() + "\n").unwrap();
        return;
    }
    let base: Value =
        serde_json::from_str(&std::fs::read_to_string(path).expect("no baseline.json")).unwrap();
    let found = regressions(&base, &scores);
    assert!(
        found.is_empty(),
        "regressions against {name} baseline.json:\n{}",
        found.join("\n")
    );
}

#[test]
fn comparison_flags_each_kind_of_regression() {
    let base = json!({ "hit_at_k": 1.0, "citation_line_accuracy": 1.0, "ungrounded_citations": 0, "cases": { "a": [] } });
    assert!(regressions(&base, &base).is_empty());
    let worse = json!({ "hit_at_k": 0.5, "citation_line_accuracy": 0.5, "ungrounded_citations": 1, "cases": { "a": ["x"] } });
    assert_eq!(regressions(&base, &worse).len(), 4);
}
