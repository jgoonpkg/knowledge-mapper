use crate::graph::{Entity, GraphData, Relationship, SourceSpan};
use crate::query::{mentions_exactly, prose_sentences};
use std::io::{BufRead, BufReader, Write};
use std::ops::Range;
use std::os::unix::net::UnixStream;
use std::sync::Mutex;
use std::time::Duration;

/// Resolves a substring `needle` inside `chunk` (starting from byte 0) into a [`SourceSpan`].
pub fn resolve_span(chunk: &str, needle: &str, base_line: usize) -> SourceSpan {
    resolve_span_in_range(chunk, 0..chunk.len(), needle, "", base_line)
}

/// Resolves `needle` inside `chunk[range]` so repeated phrases map to the exact clause occurrence.
pub fn resolve_span_in_range(
    chunk: &str,
    range: Range<usize>,
    needle: &str,
    doc_id: &str,
    base_line: usize,
) -> SourceSpan {
    let slice = &chunk[range.clone()];
    if !needle.is_empty() {
        if let Some(rel_start) = find_name(slice, needle) {
            let abs_start = range.start + rel_start;
            let abs_end = abs_start + needle.len();
            let line = base_line + chunk[..abs_start].matches('\n').count();
            return SourceSpan {
                doc_id: doc_id.to_string(),
                line,
                start: abs_start,
                end: abs_end,
                excerpt: chunk[abs_start..abs_end].to_string(),
            };
        }

        // Fallback: case-insensitive ASCII search inside the same range.
        let slice_lower = slice.to_ascii_lowercase();
        let needle_lower = needle.to_ascii_lowercase();
        if let Some(rel_start) = find_name(&slice_lower, &needle_lower) {
            let abs_start = range.start + rel_start;
            let abs_end = (abs_start + needle.len()).min(range.end);
            if chunk.is_char_boundary(abs_start) && chunk.is_char_boundary(abs_end) {
                let line = base_line + chunk[..abs_start].matches('\n').count();
                return SourceSpan {
                    doc_id: doc_id.to_string(),
                    line,
                    start: abs_start,
                    end: abs_end,
                    excerpt: chunk[abs_start..abs_end].to_string(),
                };
            }
        }
    }

    // Last resort: span of the trimmed range itself so offsets stay valid.
    let trimmed = slice.trim();
    let trim_offset = slice.find(trimmed).unwrap_or(0);
    let abs_start = range.start + trim_offset;
    let abs_end = abs_start + trimmed.len();
    let line = base_line + chunk[..abs_start].matches('\n').count();
    SourceSpan {
        doc_id: doc_id.to_string(),
        line,
        start: abs_start,
        end: abs_end,
        excerpt: trimmed.to_string(),
    }
}

use serde::{Deserialize, Serialize};
use std::process::{Command, Stdio};

/// Extractor backends supported by CognitiveMediator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum ExtractorBackend {
    #[default]
    Deterministic,
    PureMlx,
    Ollama,
}

/// Configuration for CognitiveMediator's multi-tier extraction pipeline.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExtractorConfig {
    pub backend: ExtractorBackend,
    pub use_ollama: bool, // backwards compatibility
    pub endpoint: String,
    pub model: String,
    pub mlx_model_path: String,
}

impl ExtractorConfig {
    /// Auto-detects standard local MLX model directories on macOS
    pub fn auto_detect_mlx_path() -> Option<String> {
        let candidates = [
            std::env::var("HOME")
                .map(|h| format!("{}/Documents/mlxmodel", h))
                .ok(),
            std::env::var("HOME")
                .map(|h| format!("{}/models/mlx", h))
                .ok(),
            std::env::var("HOME")
                .map(|h| format!("{}/.cache/mlx_models", h))
                .ok(),
        ];
        for cand in candidates.into_iter().flatten() {
            let p = std::path::Path::new(&cand);
            if p.is_dir() && p.join("config.json").exists() {
                return Some(cand);
            }
        }
        None
    }
}

impl Default for ExtractorConfig {
    fn default() -> Self {
        let detected = Self::auto_detect_mlx_path();
        let (backend, mlx_path) = if let Some(ref path) = detected {
            (ExtractorBackend::PureMlx, path.clone())
        } else {
            (ExtractorBackend::PureMlx, String::new())
        };

        Self {
            backend,
            use_ollama: false,
            endpoint: "http://localhost:11434/api/generate".to_string(),
            model: "llama3.2".to_string(),
            mlx_model_path: mlx_path,
        }
    }
}

/// Attempts extraction via the active backend (Pure MLX on Apple Silicon Metal, Ollama, or Deterministic),
/// falling back cleanly to the deterministic local extractor if LLMs are unavailable.
pub fn extract_with_config(
    chunk: &str,
    doc_id: &str,
    base_line: usize,
    config: &ExtractorConfig,
) -> ExtractionReport {
    let active_backend = if config.backend == ExtractorBackend::Deterministic && config.use_ollama {
        ExtractorBackend::Ollama
    } else {
        config.backend
    };

    if chunk.trim().is_empty() {
        return extract_graph_data_diagnosed(chunk, doc_id, base_line);
    }

    match active_backend {
        ExtractorBackend::PureMlx => {
            let model_path = config.mlx_model_path.trim();
            let mut why = "no model is configured".to_string();
            if !model_path.is_empty() {
                // Try the persistent sidecar first (model stays hot in memory)
                match ensure_sidecar(model_path) {
                    Ok(socket_path) => {
                        match call_sidecar(&socket_path, chunk) {
                            Ok(parsed) => {
                                why = parsed["error"]
                                    .as_str()
                                    .unwrap_or("it named nothing found in the text")
                                    .to_string();
                                if let Some(report) = parse_structured_json_to_report(
                                    parsed, chunk, doc_id, base_line,
                                ) {
                                    return report;
                                }
                            }
                            Err(e) => {
                                // Sidecar may have crashed — reset it and fall through
                                shutdown_sidecar();
                                why = e;
                            }
                        }
                    }
                    Err(e) => {
                        why = e;
                    }
                }
            }
            let mut fallback = extract_graph_data_diagnosed(chunk, doc_id, base_line);
            fallback.warnings.push(format!(
                "MLX model not used ({why}); used local deterministic extractor."
            ));
            fallback
        }
        ExtractorBackend::Ollama => {
            let prompt = format!(
                "Extract entities and relationships as JSON {{\"entities\":[{{\"name\":\"...\",\"type\":\"...\"}}],\"relationships\":[{{\"source\":\"...\",\"target\":\"...\",\"type\":\"...\"}}]}} from:\n{}",
                chunk
            );
            let body = serde_json::json!({
                "model": config.model,
                "prompt": prompt,
                "stream": false,
                "format": "json"
            });

            let output = Command::new("curl")
                .args([
                    "-s",
                    "-m",
                    "15",
                    "-X",
                    "POST",
                    &config.endpoint,
                    "-d",
                    &body.to_string(),
                ])
                .output();

            if let Ok(out) = output {
                if out.status.success() {
                    if let Ok(resp) = serde_json::from_slice::<serde_json::Value>(&out.stdout) {
                        if let Some(raw_json) = resp.get("response").and_then(|v| v.as_str()) {
                            if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(raw_json)
                            {
                                if let Some(report) = parse_structured_json_to_report(
                                    parsed, chunk, doc_id, base_line,
                                ) {
                                    return report;
                                }
                            }
                        }
                    }
                }
            }

            let mut fallback = extract_graph_data_diagnosed(chunk, doc_id, base_line);
            fallback
                .warnings
                .push("Ollama unavailable; used local deterministic extractor.".to_string());
            fallback
        }
        ExtractorBackend::Deterministic => extract_graph_data_diagnosed(chunk, doc_id, base_line),
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Persistent MLX Sidecar — keeps the model hot in Unified Memory
// ─────────────────────────────────────────────────────────────────────────────

/// State tracked for the persistent Python sidecar process.
struct SidecarProcess {
    child: std::process::Child,
    socket_path: String,
    model_path: String,
}

impl Drop for SidecarProcess {
    fn drop(&mut self) {
        let _ = self.child.kill();
    }
}

/// Global sidecar handle — initialised lazily on first ingest, lives until app exits.
static SIDECAR: std::sync::OnceLock<Mutex<Option<SidecarProcess>>> = std::sync::OnceLock::new();

fn sidecar_mutex() -> &'static Mutex<Option<SidecarProcess>> {
    SIDECAR.get_or_init(|| Mutex::new(None))
}

/// Returns a unique socket path for this process.
fn sidecar_socket_path() -> String {
    format!("/tmp/cognitive_mediator_mlx_{}.sock", std::process::id())
}

/// Returns the absolute path to `scripts/mlx_sidecar.py`.
fn find_sidecar_script() -> Option<String> {
    let candidates: Vec<std::path::PathBuf> = {
        let mut v = vec![std::path::PathBuf::from("scripts/mlx_sidecar.py")];
        if let Ok(exe) = std::env::current_exe() {
            if let Some(contents) = exe.parent().and_then(|p| p.parent()) {
                v.push(contents.join("Resources/scripts/mlx_sidecar.py"));
            }
        }
        v.push(std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("scripts/mlx_sidecar.py"));
        v
    };
    candidates
        .into_iter()
        .find(|p| p.exists())
        .map(|p| p.to_string_lossy().to_string())
}

/// Ensures the sidecar is running for `model_path`. Spawns it if needed.
/// Returns `Ok(socket_path)` when the sidecar is ready, `Err(msg)` on failure.
fn ensure_sidecar(model_path: &str) -> Result<String, String> {
    let mut guard = sidecar_mutex()
        .lock()
        .map_err(|e| format!("Sidecar lock poisoned: {e}"))?;

    // If we already have a live sidecar for the same model, return immediately
    if let Some(ref mut proc) = *guard {
        if proc.model_path == model_path {
            // Quick health check: can we connect?
            if UnixStream::connect(&proc.socket_path).is_ok() {
                return Ok(proc.socket_path.clone());
            }
        }
        // Model changed or sidecar died — kill old one
        let _ = proc.child.kill();
        *guard = None;
    }

    let sidecar_script = find_sidecar_script()
        .ok_or_else(|| "Could not locate scripts/mlx_sidecar.py".to_string())?;

    let socket_path = sidecar_socket_path();

    let uv_bin = std::env::var("HOME")
        .map(|h| format!("{}/Library/Python/3.9/bin/uv", h))
        .unwrap_or_else(|_| "uv".to_string());

    let mut cmd = if std::path::Path::new(&uv_bin).exists() {
        let mut c = std::process::Command::new(&uv_bin);
        c.args([
            "run",
            "--with",
            "mlx-lm",
            "python",
            &sidecar_script,
            "--model",
            model_path,
            "--socket",
            &socket_path,
        ]);
        c
    } else {
        let mut c = std::process::Command::new("python3");
        c.args([
            &sidecar_script,
            "--model",
            model_path,
            "--socket",
            &socket_path,
        ]);
        c
    };

    cmd.stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to spawn MLX sidecar: {e}"))?;

    // Read stdout until we see SIDECAR_READY or SIDECAR_ERROR
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "No stdout from sidecar".to_string())?;
    // Read on another thread: a silent script would otherwise block past the deadline.
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(90);
    loop {
        let failure =
            match rx.recv_timeout(deadline.saturating_duration_since(std::time::Instant::now())) {
                Ok(Ok(line)) if line.trim() == "SIDECAR_READY" => break,
                Ok(Ok(line)) => match line.trim().strip_prefix("SIDECAR_ERROR:") {
                    Some(err) => format!("Sidecar startup error: {err}"),
                    None => continue,
                },
                Ok(Err(e)) => format!("Error reading sidecar stdout: {e}"),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    "Sidecar startup timed out after 90 s. Is the model path correct?".to_string()
                }
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                    "Sidecar exited before signalling ready".to_string()
                }
            };
        let _ = child.kill();
        return Err(failure);
    }

    // Verify socket is accepting connections
    let mut connected = false;
    for _ in 0..20 {
        if UnixStream::connect(&socket_path).is_ok() {
            connected = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if !connected {
        let _ = child.kill();
        return Err("Sidecar started but socket not accepting connections".to_string());
    }

    *guard = Some(SidecarProcess {
        child,
        socket_path: socket_path.clone(),
        model_path: model_path.to_string(),
    });

    Ok(socket_path)
}

/// Sends one extraction request to the running sidecar and returns parsed JSON.
fn call_sidecar(socket_path: &str, text: &str) -> Result<serde_json::Value, String> {
    let mut stream = UnixStream::connect(socket_path)
        .map_err(|e| format!("Could not connect to sidecar socket: {e}"))?;

    stream.set_read_timeout(Some(Duration::from_secs(120))).ok();
    stream.set_write_timeout(Some(Duration::from_secs(10))).ok();

    let request = serde_json::json!({ "text": text });
    let mut payload =
        serde_json::to_string(&request).map_err(|e| format!("Serialization error: {e}"))?;
    payload.push('\n');

    stream
        .write_all(payload.as_bytes())
        .map_err(|e| format!("Write to sidecar failed: {e}"))?;

    let reader = BufReader::new(stream);
    let line = reader
        .lines()
        .next()
        .ok_or_else(|| "Sidecar returned no response".to_string())?
        .map_err(|e| format!("Read from sidecar failed: {e}"))?;

    serde_json::from_str(&line).map_err(|e| format!("Invalid JSON from sidecar: {e} — raw: {line}"))
}

/// Kills the sidecar if running. Called when model path changes or app exits.
pub fn shutdown_sidecar() {
    if let Ok(mut guard) = sidecar_mutex().lock() {
        *guard = None; // Drop triggers child.kill()
    }
}

/// Invokes the native Apple Silicon MLX runner script via uv or python (fallback, test-only).
#[allow(dead_code)]
fn extract_with_mlx_runner(
    chunk: &str,
    doc_id: &str,
    base_line: usize,
    model_path: &str,
) -> Option<ExtractionReport> {
    let script_path = find_mlx_runner_script()?;

    // Try `uv run python scripts/mlx_runner.py` first, then direct python
    let uv_bin = std::env::var("HOME")
        .map(|h| format!("{}/Library/Python/3.9/bin/uv", h))
        .unwrap_or_else(|_| "uv".to_string());

    let mut cmd = if std::path::Path::new(&uv_bin).exists() {
        let mut c = Command::new(&uv_bin);
        c.args([
            "run",
            "--with",
            "mlx-lm",
            "python",
            &script_path,
            "--model",
            model_path,
        ]);
        c
    } else {
        let mut c = Command::new("python3");
        c.args([&script_path, "--model", model_path]);
        c
    };

    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn().ok()?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(chunk.as_bytes());
    }

    let output = child.wait_with_output().ok()?;
    if output.status.success() {
        if let Ok(parsed) = serde_json::from_slice::<serde_json::Value>(&output.stdout) {
            return parse_structured_json_to_report(parsed, chunk, doc_id, base_line);
        }
    }
    None
}

/// "written in C++" names a language, not a place.
fn is_code_language(name: &str) -> bool {
    matches!(
        name,
        "C" | "C++"
            | "C#"
            | "Rust"
            | "Python"
            | "Swift"
            | "Java"
            | "Go"
            | "Ruby"
            | "Kotlin"
            | "JavaScript"
            | "TypeScript"
    )
}

/// Where `name` stands as whole words, else its first appearance: "Art" is not cited inside "Artful".
fn find_name(text: &str, name: &str) -> Option<usize> {
    let word = |c: Option<char>| c.is_some_and(char::is_alphanumeric);
    text.match_indices(name)
        .map(|(at, _)| at)
        .find(|&at| {
            !(word(text[..at].chars().next_back()) && word(name.chars().next())
                || word(text[at + name.len()..].chars().next()) && word(name.chars().next_back()))
        })
        .or_else(|| text.find(name))
}

/// Whether `before` ends in a blank line, with either kind of line ending.
fn follows_blank_line(before: &str) -> bool {
    let gap = &before[before.trim_end().len()..];
    gap.ends_with('\n') && gap.matches('\n').count() > 1
}

/// Whether the text really contains `name`; a model can return names it invented.
fn mentioned(chunk: &str, name: &str) -> bool {
    // Hard-wrapped text can split a name across lines.
    let flat = |s: &str| {
        s.split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_ascii_lowercase()
    };
    mentions_exactly(&flat(chunk), &flat(name))
}

/// Helper to parse standard structured JSON entity/relationship output into an [`ExtractionReport`].
fn parse_structured_json_to_report(
    parsed: serde_json::Value,
    chunk: &str,
    doc_id: &str,
    base_line: usize,
) -> Option<ExtractionReport> {
    let mut entities = Vec::new();
    let mut relationships = Vec::new();
    let mut unsupported = 0usize;
    let sentences = prose_sentences(chunk);

    if let Some(arr) = parsed.get("entities").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(name) = item.get("name").and_then(|v| v.as_str()) {
                if is_invalid_entity_fragment(name) || !mentioned(chunk, name) {
                    continue;
                }
                let kind = item
                    .get("type")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Entity");
                entities.push(Entity {
                    name: name.to_string(),
                    entity_type: kind.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        0..chunk.len(),
                        name,
                        doc_id,
                        base_line,
                    ),
                });
            }
        }
    }

    if let Some(arr) = parsed.get("relationships").and_then(|v| v.as_array()) {
        for item in arr {
            if let (Some(s), Some(t), Some(r)) = (
                item.get("source").and_then(|v| v.as_str()),
                item.get("target").and_then(|v| v.as_str()),
                item.get("type").and_then(|v| v.as_str()),
            ) {
                if is_invalid_entity_fragment(s)
                    || is_invalid_entity_fragment(t)
                    || !mentioned(chunk, s)
                    || !mentioned(chunk, t)
                {
                    continue;
                }
                let Some(stated) = sentences.iter().find(|r| {
                    mentioned(&chunk[(*r).clone()], s) && mentioned(&chunk[(*r).clone()], t)
                }) else {
                    unsupported += 1;
                    continue;
                };
                relationships.push(Relationship {
                    source: s.to_string(),
                    target: t.to_string(),
                    rel_type: r.to_ascii_uppercase().replace(' ', "_"),
                    attribution: SourceSpan {
                        doc_id: doc_id.to_string(),
                        line: base_line + chunk[..stated.start].matches('\n').count(),
                        start: stated.start,
                        end: stated.end,
                        excerpt: chunk[stated.clone()].to_string(),
                    },
                });
            }
        }
    }

    if !entities.is_empty() {
        Some(ExtractionReport {
            graph_data: GraphData {
                entities,
                relationships,
            },
            warnings: (unsupported > 0)
                .then(|| {
                    format!("Left out {unsupported} model relationship(s): no sentence names both ends.")
                })
                .into_iter()
                .collect(),
            sentence_count: split_sentences(chunk).len(),
            clause_count: 1,
        })
    } else {
        None
    }
}

/// Resolves the absolute path to `scripts/mlx_runner.py` from app bundle or local directory.
pub fn find_mlx_runner_script() -> Option<String> {
    // 1. Current working directory / relative
    let candidate = std::path::Path::new("scripts/mlx_runner.py");
    if candidate.exists() {
        return candidate
            .canonicalize()
            .ok()
            .map(|p| p.to_string_lossy().to_string());
    }

    // 2. Relative to current executable (inside .app/Contents/MacOS/ -> ../Resources/)
    if let Ok(exe_path) = std::env::current_exe() {
        if let Some(app_contents) = exe_path.parent().and_then(|p| p.parent()) {
            let res_script = app_contents.join("Resources/scripts/mlx_runner.py");
            if res_script.exists() {
                return Some(res_script.to_string_lossy().to_string());
            }
            let direct_script = app_contents.join("Resources/mlx_runner.py");
            if direct_script.exists() {
                return Some(direct_script.to_string_lossy().to_string());
            }
        }
    }

    // 3. Fallback absolute project path
    let project_fallback =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("scripts/mlx_runner.py");
    if project_fallback.exists() {
        return Some(project_fallback.to_string_lossy().to_string());
    }

    None
}

/// Tests whether an Apple Silicon MLX model can be loaded by `scripts/mlx_runner.py`.
pub fn test_mlx_model(model_path: &str) -> Result<String, String> {
    let script_path = find_mlx_runner_script()
        .ok_or_else(|| "Could not locate scripts/mlx_runner.py".to_string())?;

    let uv_bin = std::env::var("HOME")
        .map(|h| format!("{}/Library/Python/3.9/bin/uv", h))
        .unwrap_or_else(|_| "uv".to_string());

    let mut cmd = if std::path::Path::new(&uv_bin).exists() {
        let mut c = Command::new(&uv_bin);
        c.args([
            "run",
            "--with",
            "mlx-lm",
            "python",
            &script_path,
            "--model",
            model_path,
            "--test",
        ]);
        c
    } else {
        let mut c = Command::new("python3");
        c.args([&script_path, "--model", model_path, "--test"]);
        c
    };

    let output = cmd
        .output()
        .map_err(|e| format!("Failed to spawn MLX test runner: {}", e))?;
    if output.status.success() {
        let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
        Ok(if stdout.is_empty() {
            "MLX model loaded successfully onto Apple Silicon Metal GPU.".to_string()
        } else {
            stdout
        })
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        Err(if stderr.is_empty() {
            "Failed to load MLX model.".to_string()
        } else {
            stderr
        })
    }
}

/// Detailed extraction result including stage diagnostics for the Cognitive Mediator loop.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ExtractionReport {
    pub graph_data: GraphData,
    pub warnings: Vec<String>,
    pub sentence_count: usize,
    pub clause_count: usize,
}

/// Tests whether an Ollama endpoint is reachable and returns available model tags if any.
pub fn test_ollama_endpoint(endpoint: &str) -> Result<Vec<String>, String> {
    let base_url = if let Some(stripped) = endpoint.strip_suffix("/api/generate") {
        stripped
    } else {
        endpoint.trim_end_matches('/')
    };
    let tags_url = format!("{}/api/tags", base_url);

    let output = std::process::Command::new("curl")
        .args(["-s", "-m", "3", &tags_url])
        .output()
        .map_err(|e| format!("Failed to run curl: {}", e))?;

    if !output.status.success() {
        return Err("Ollama connection failed (non-zero exit). Is Ollama running?".to_string());
    }

    let resp = serde_json::from_slice::<serde_json::Value>(&output.stdout)
        .map_err(|_| "Ollama responded with invalid JSON".to_string())?;

    let mut models = Vec::new();
    if let Some(arr) = resp.get("models").and_then(|v| v.as_array()) {
        for m in arr {
            if let Some(name) = m.get("name").and_then(|v| v.as_str()) {
                models.push(name.to_string());
            }
        }
    }
    Ok(models)
}

/// Extracts structured [`GraphData`] from a raw text chunk with exact source attribution spans.
pub fn extract_graph_data(chunk: &str, base_line: usize) -> GraphData {
    extract_graph_data_with_doc(chunk, "", base_line)
}

/// Extracts structured [`GraphData`] from `chunk`, tagging every [`SourceSpan`] with `doc_id`.
pub fn extract_graph_data_with_doc(chunk: &str, doc_id: &str, base_line: usize) -> GraphData {
    extract_graph_data_diagnosed(chunk, doc_id, base_line).graph_data
}

/// Splits a large document into coherent chunks (approx 2,000 to 3,500 characters each)
/// along paragraph boundaries (\n\n) or sentence boundaries, so each chunk fits comfortably
/// within local LLM context limits and can be extracted incrementally.
pub fn chunk_text_for_ingestion(
    text: &str,
    target_chars: usize,
) -> Vec<(std::ops::Range<usize>, usize)> {
    let target = if target_chars == 0 {
        3000
    } else {
        target_chars
    };
    let mut chunks = Vec::new();
    if text.trim().is_empty() {
        return chunks;
    }

    let mut buf: Option<(usize, usize, usize)> = None; // (start, end, base_line)
    let mut line = 1usize;
    let mut cursor = 0usize;

    for para in text.split("\n\n") {
        let para_start = cursor;
        let para_end = cursor + para.len();
        if !para.trim().is_empty() {
            if para.trim().len() > target.saturating_mul(3) / 2 {
                if let Some((bs, be, bl)) = buf.take() {
                    chunks.push((bs..be, bl));
                }
                let sents = split_sentences(para);
                if sents.is_empty() {
                    chunks.push((para_start..para_end, line));
                } else {
                    let mut sub_buf: Option<(usize, usize, usize)> = None;
                    for s_range in sents {
                        let s_start = para_start + s_range.start;
                        let s_end = para_start + s_range.end;
                        let s_line = line + para[..s_range.start].matches('\n').count();
                        match sub_buf {
                            Some((bs, be, bl)) if s_end - bs > target => {
                                chunks.push((bs..be, bl));
                                sub_buf = Some((s_start, s_end, s_line));
                            }
                            Some((bs, _, bl)) => {
                                sub_buf = Some((bs, s_end, bl));
                            }
                            None => {
                                sub_buf = Some((s_start, s_end, s_line));
                            }
                        }
                    }
                    if let Some((bs, be, bl)) = sub_buf {
                        chunks.push((bs..be, bl));
                    }
                }
            } else {
                match buf {
                    Some((bs, be, bl)) if para_end - bs > target => {
                        chunks.push((bs..be, bl));
                        buf = Some((para_start, para_end, line));
                    }
                    Some((bs, _, bl)) => {
                        buf = Some((bs, para_end, bl));
                    }
                    None => {
                        buf = Some((para_start, para_end, line));
                    }
                }
            }
        }
        line += para.matches('\n').count() + 2;
        cursor = para_end + 2;
    }

    if let Some((bs, be, bl)) = buf {
        chunks.push((bs..be, bl));
    }
    chunks
}

pub fn extract_graph_data_diagnosed(
    chunk: &str,
    doc_id: &str,
    base_line: usize,
) -> ExtractionReport {
    extract_graph_data_diagnosed_inner(chunk, doc_id, base_line)
}

fn extract_graph_data_diagnosed_inner(
    chunk: &str,
    doc_id: &str,
    base_line: usize,
) -> ExtractionReport {
    let mut entities: Vec<Entity> = Vec::new();
    let mut relationships: Vec<Relationship> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();

    if chunk.trim().is_empty() {
        warnings.push("Ingestion received empty source text.".to_string());
        return ExtractionReport {
            graph_data: GraphData::default(),
            warnings,
            sentence_count: 0,
            clause_count: 0,
        };
    }

    let sentences = split_sentences(chunk);
    let sentence_count = sentences.len();
    let mut clause_count = 0usize;
    let mut last_subject: Option<String> = None;
    let mut last_person: Option<String> = None;
    let mut anchored_entities: std::collections::HashSet<String> = std::collections::HashSet::new();

    let legal = legal_ranges(chunk);
    for sent_range in sentences {
        if legal
            .iter()
            .any(|l| l.start < sent_range.end && sent_range.start < l.end)
        {
            continue;
        }
        let sent_text = chunk[sent_range.clone()].trim();
        if sent_text.is_empty() {
            continue;
        }
        // Reset antecedents across paragraph breaks (blank line before sentence).
        if follows_blank_line(&chunk[..sent_range.start]) {
            last_subject = None;
            last_person = None;
        }

        // Extract implied relationships (parentheticals, appositives, possessives) at sentence level.
        let implied = extract_implied_relations(chunk, sent_range.clone(), doc_id, base_line);
        for ent in implied.entities {
            if ent.entity_type == "Person" {
                last_person = Some(ent.name.clone());
            }
            anchored_entities.insert(normalize_entity_name(&ent.name).to_ascii_lowercase());
            push_entity_unique(&mut entities, ent);
        }
        for rel in implied.relationships {
            push_relationship_unique(&mut relationships, rel);
        }

        let clauses = split_clauses(chunk, sent_range.clone());
        clause_count += clauses.len();
        for clause_range in clauses {
            let clause_raw = chunk[clause_range.clone()].trim();
            if clause_raw.is_empty() {
                continue;
            }

            let antecedent =
                select_antecedent(clause_raw, last_person.as_deref(), last_subject.as_deref());
            let extracted = extract_clause_relations(
                chunk,
                clause_range.clone(),
                doc_id,
                base_line,
                antecedent,
            );

            if let Some(subj) = extracted.primary_subject {
                if infer_entity_type(&subj, None) == "Person" {
                    last_person = Some(subj.clone());
                }
                last_subject = Some(subj);
            }

            for ent in extracted.entities {
                if ent.entity_type == "Person" {
                    last_person = Some(ent.name.clone());
                }
                anchored_entities.insert(normalize_entity_name(&ent.name).to_ascii_lowercase());
                push_entity_unique(&mut entities, ent);
            }
            for rel in extracted.relationships {
                push_relationship_unique(&mut relationships, rel);
            }
        }

        // Also capture any salient proper-noun phrases or technical acronyms in the sentence
        // that weren't already emitted by relation patterns.
        for (phrase, kind) in extract_salient_entities(sent_text) {
            if kind == "Person" && last_person.is_none() {
                last_person = Some(phrase.clone());
            }
            if !is_noisy_entity(&phrase, NoiseProfile::Strict) {
                let attribution =
                    resolve_span_in_range(chunk, sent_range.clone(), &phrase, doc_id, base_line);
                let entity = Entity {
                    name: phrase,
                    entity_type: kind.to_string(),
                    attribution,
                };
                if !same_mention(&entities, &entity) {
                    entities.push(entity);
                }
            }
        }
    }

    // Fallback for short fragments with no extracted relations or proper nouns.
    if entities.is_empty()
        && !chunk.trim().is_empty()
        && legal.is_empty()
        && !has_handling_notice(chunk)
    {
        let name = chunk
            .split_whitespace()
            .take(4)
            .collect::<Vec<_>>()
            .join(" ");
        warnings.push(format!(
            "No explicit entities or relations matched; fell back to concept '{}'.",
            name
        ));
        entities.push(Entity {
            name: name.clone(),
            entity_type: infer_entity_type(&name, None).to_string(),
            attribution: resolve_span_in_range(chunk, 0..chunk.len(), &name, doc_id, base_line),
        });
    } else if relationships.is_empty() {
        warnings.push(
            "Extracted entities, but no explicit or implied relationships were found.".to_string(),
        );
    }

    let mut dedup_entities: Vec<Entity> = Vec::with_capacity(entities.len());
    for mut e in entities {
        e.name = normalize_entity_name(&e.name);
        let profile = if anchored_entities.contains(&e.name.to_ascii_lowercase()) {
            NoiseProfile::Anchored
        } else {
            NoiseProfile::Strict
        };
        if !is_noisy_entity(&e.name, profile) && !same_mention(&dedup_entities, &e) {
            dedup_entities.push(e);
        }
    }
    let entities = dedup_entities;

    let mut dedup_rels: Vec<Relationship> = Vec::with_capacity(relationships.len());
    for mut r in relationships {
        r.source = normalize_entity_name(&r.source);
        r.target = normalize_entity_name(&r.target);
        if !is_noisy_entity(&r.source, NoiseProfile::Anchored)
            && !is_noisy_entity(&r.target, NoiseProfile::Anchored)
        {
            push_relationship_unique(&mut dedup_rels, r);
        }
    }
    let relationships = dedup_rels;

    ExtractionReport {
        graph_data: GraphData {
            entities,
            relationships,
        },
        warnings,
        sentence_count,
        clause_count,
    }
}

struct ClauseExtraction {
    primary_subject: Option<String>,
    entities: Vec<Entity>,
    relationships: Vec<Relationship>,
}

#[derive(Clone, Copy)]
enum PatternDirection {
    /// Left phrase is source, right phrase is target.
    Active,
    /// Left phrase is target, right phrase is source (e.g., "X was conceived by Y" -> Y CONCEIVED X).
    PassiveAgentAsSource,
}

struct RelationPattern {
    phrase: &'static str,
    rel_type: &'static str,
    direction: PatternDirection,
    source_hint: Option<&'static str>,
    target_hint: Option<&'static str>,
}

const RELATION_PATTERNS: &[RelationPattern] = &[
    // Passive patterns (longest first)
    RelationPattern {
        phrase: "was conceived by",
        rel_type: "CONCEIVED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "were conceived by",
        rel_type: "CONCEIVED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "conceived by",
        rel_type: "CONCEIVED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was created by",
        rel_type: "CREATED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "were created by",
        rel_type: "CREATED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "created by",
        rel_type: "CREATED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was developed by",
        rel_type: "DEVELOPED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "developed by",
        rel_type: "DEVELOPED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "was built by",
        rel_type: "BUILT",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "built by",
        rel_type: "BUILT",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was designed by",
        rel_type: "DESIGNED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "designed by",
        rel_type: "DESIGNED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was founded by",
        rel_type: "FOUNDED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Organization"),
    },
    RelationPattern {
        phrase: "founded by",
        rel_type: "FOUNDED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Organization"),
    },
    RelationPattern {
        phrase: "was authored by",
        rel_type: "AUTHORED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "authored by",
        rel_type: "AUTHORED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was written by",
        rel_type: "WROTE",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "written by",
        rel_type: "WROTE",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was invented by",
        rel_type: "INVENTED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "is maintained by",
        rel_type: "MAINTAINS",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "is powered by",
        rel_type: "POWERS",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Technology"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "is used by",
        rel_type: "USES",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: None,
        target_hint: None,
    },
    // Multi-word active / prepositional patterns
    RelationPattern {
        phrase: "is located in",
        rel_type: "LOCATED_IN",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "located in",
        rel_type: "LOCATED_IN",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "was published by",
        rel_type: "PUBLISHED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Organization"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "published by",
        rel_type: "PUBLISHED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Organization"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "was engineered by",
        rel_type: "ENGINEERED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "engineered by",
        rel_type: "ENGINEERED",
        direction: PatternDirection::PassiveAgentAsSource,
        source_hint: Some("Person"),
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "is headquartered in",
        rel_type: "HEADQUARTERED_IN",
        direction: PatternDirection::Active,
        source_hint: Some("Organization"),
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "headquartered in",
        rel_type: "HEADQUARTERED_IN",
        direction: PatternDirection::Active,
        source_hint: Some("Organization"),
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "is based in",
        rel_type: "BASED_IN",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "based in",
        rel_type: "BASED_IN",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Location"),
    },
    RelationPattern {
        phrase: "is part of",
        rel_type: "PART_OF",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "belongs to",
        rel_type: "BELONGS_TO",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "integrates with",
        rel_type: "INTEGRATES_WITH",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "communicates with",
        rel_type: "COMMUNICATES_WITH",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "connects to",
        rel_type: "CONNECTS_TO",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "depends on",
        rel_type: "DEPENDS_ON",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "relies on",
        rel_type: "RELIES_ON",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "works for",
        rel_type: "WORKS_FOR",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Organization"),
    },
    RelationPattern {
        phrase: "works at",
        rel_type: "WORKS_AT",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Organization"),
    },
    RelationPattern {
        phrase: "works on",
        rel_type: "WORKS_ON",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "is an",
        rel_type: "IS_A",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    RelationPattern {
        phrase: "is a",
        rel_type: "IS_A",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    // Single-verb active patterns
    RelationPattern {
        phrase: "conceived",
        rel_type: "CONCEIVED",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "created",
        rel_type: "CREATED",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "developed",
        rel_type: "DEVELOPED",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "develops",
        rel_type: "DEVELOPS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "founded",
        rel_type: "FOUNDED",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Organization"),
    },
    RelationPattern {
        phrase: "built",
        rel_type: "BUILT",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "builds",
        rel_type: "BUILDS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "designed",
        rel_type: "DESIGNED",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "authored",
        rel_type: "AUTHORED",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "wrote",
        rel_type: "WROTE",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Artifact"),
    },
    RelationPattern {
        phrase: "invented",
        rel_type: "INVENTED",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "addresses",
        rel_type: "ADDRESSES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    RelationPattern {
        phrase: "solves",
        rel_type: "SOLVES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    RelationPattern {
        phrase: "mitigates",
        rel_type: "MITIGATES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    RelationPattern {
        phrase: "prevents",
        rel_type: "PREVENTS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Concept"),
    },
    RelationPattern {
        phrase: "supports",
        rel_type: "SUPPORTS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "enables",
        rel_type: "ENABLES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "powers",
        rel_type: "POWERS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "uses",
        rel_type: "USES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "utilizes",
        rel_type: "UTILIZES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: Some("Technology"),
    },
    RelationPattern {
        phrase: "connects",
        rel_type: "CONNECTS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "generates",
        rel_type: "GENERATES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "produces",
        rel_type: "PRODUCES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "transforms",
        rel_type: "TRANSFORMS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "extracts",
        rel_type: "EXTRACTS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "stores",
        rel_type: "STORES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "indexes",
        rel_type: "INDEXES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "queries",
        rel_type: "QUERIES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "maintains",
        rel_type: "MAINTAINS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "manages",
        rel_type: "MANAGES",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "leads",
        rel_type: "LEADS",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: None,
    },
    RelationPattern {
        phrase: "owns",
        rel_type: "OWNS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "contains",
        rel_type: "CONTAINS",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "includes",
        rel_type: "INCLUDES",
        direction: PatternDirection::Active,
        source_hint: None,
        target_hint: None,
    },
    RelationPattern {
        phrase: "lives in",
        rel_type: "LIVES_IN",
        direction: PatternDirection::Active,
        source_hint: Some("Person"),
        target_hint: Some("Location"),
    },
];

fn extract_clause_relations(
    chunk: &str,
    clause_range: Range<usize>,
    doc_id: &str,
    base_line: usize,
    antecedent: Option<&str>,
) -> ClauseExtraction {
    let mut out = ClauseExtraction {
        primary_subject: None,
        entities: Vec::new(),
        relationships: Vec::new(),
    };

    let clause_raw = chunk[clause_range.clone()].trim();
    let clause = strip_leading_connectors(clause_raw);
    if clause.is_empty() {
        return out;
    }

    // 1. Try known relation patterns on word boundaries.
    for pat in RELATION_PATTERNS {
        if let Some((left_raw, match_start, match_end, right_raw)) =
            find_phrase_boundary(clause, pat.phrase)
        {
            let left_stripped = strip_leading_appositive(left_raw);
            let mut left_clean = clean_noun_phrase(left_stripped);
            let mut used_pronoun = false;
            if is_pronoun(&left_clean) {
                if let Some(ant) = antecedent {
                    left_clean = ant.to_string();
                    used_pronoun = true;
                } else {
                    continue;
                }
            }

            let (right_core, modifiers) = split_trailing_modifiers(right_raw);
            let right_clean = trim_object(&clean_noun_phrase(right_core));
            if left_clean.is_empty() || right_clean.is_empty() {
                continue;
            }

            let (src_name, tgt_name, src_hint, tgt_hint) = match pat.direction {
                PatternDirection::Active => (
                    left_clean.clone(),
                    right_clean.clone(),
                    pat.source_hint,
                    pat.target_hint,
                ),
                PatternDirection::PassiveAgentAsSource => (
                    right_clean.clone(),
                    left_clean.clone(),
                    pat.source_hint,
                    pat.target_hint,
                ),
            };

            if is_invalid_entity_fragment(&src_name) || is_invalid_entity_fragment(&tgt_name) {
                continue;
            }

            let src_type = infer_entity_type(&src_name, src_hint);
            let tgt_type = infer_entity_type(&tgt_name, tgt_hint);

            if !used_pronoun || matches!(pat.direction, PatternDirection::PassiveAgentAsSource) {
                let src_needle = match pat.direction {
                    PatternDirection::Active => left_clean.as_str(),
                    PatternDirection::PassiveAgentAsSource => right_clean.as_str(),
                };
                out.entities.push(Entity {
                    name: src_name.clone(),
                    entity_type: src_type.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        src_needle,
                        doc_id,
                        base_line,
                    ),
                });
            }

            if !used_pronoun || matches!(pat.direction, PatternDirection::Active) {
                let tgt_needle = match pat.direction {
                    PatternDirection::Active => right_clean.as_str(),
                    PatternDirection::PassiveAgentAsSource => left_clean.as_str(),
                };
                out.entities.push(Entity {
                    name: tgt_name.clone(),
                    entity_type: tgt_type.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        tgt_needle,
                        doc_id,
                        base_line,
                    ),
                });
            }

            let rel_snippet = build_relation_snippet(clause, match_start, match_end, right_core);
            out.relationships.push(Relationship {
                source: src_name.clone(),
                target: tgt_name.clone(),
                rel_type: pat.rel_type.to_string(),
                attribution: resolve_span_in_range(
                    chunk,
                    clause_range.clone(),
                    rel_snippet,
                    doc_id,
                    base_line,
                ),
            });

            // Subject for downstream pronoun coreference is the grammatical subject (left_clean).
            out.primary_subject = Some(left_clean.clone());

            // Attach temporal/spatial trailing modifiers (e.g. "on Nov 1st", "in Zurich").
            for (prep, mod_val, mod_raw) in modifiers {
                let mod_clean = clean_noun_phrase(&mod_val);
                if mod_clean.is_empty() {
                    continue;
                }
                let mod_kind = infer_entity_type(
                    &mod_clean,
                    if prep == "in" && !looks_like_date(&mod_clean) {
                        Some("Location")
                    } else if prep == "on" || prep == "since" {
                        Some("Date")
                    } else {
                        None
                    },
                );
                out.entities.push(Entity {
                    name: mod_clean.clone(),
                    entity_type: mod_kind.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &mod_clean,
                        doc_id,
                        base_line,
                    ),
                });

                let mod_rel = match prep {
                    "on" => format!("{}_ON", pat.rel_type),
                    "since" => format!("{}_SINCE", pat.rel_type),
                    "in" if mod_kind == "Date" => format!("{}_IN", pat.rel_type),
                    "in" if is_code_language(&mod_clean) => "WRITTEN_IN".to_string(),
                    "in" => "LOCATED_IN".to_string(),
                    "at" => "AT".to_string(),
                    _ => "ASSOCIATED_WITH".to_string(),
                };
                // The language belongs to the thing made, not to its maker.
                let mod_subject = if mod_rel == "WRITTEN_IN"
                    || (mod_rel == "LOCATED_IN"
                        && matches!(
                            pat.rel_type,
                            "FOUNDED" | "CREATED" | "BUILT" | "DEVELOPED" | "DESIGNED"
                        )) {
                    tgt_name.clone()
                } else {
                    left_clean.clone()
                };
                out.relationships.push(Relationship {
                    source: mod_subject,
                    target: mod_clean,
                    rel_type: mod_rel,
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &mod_raw,
                        doc_id,
                        base_line,
                    ),
                });
            }

            // If object contains a clear embedded "of <Entity>" proper noun / tech phrase
            // (e.g., "limitation of black-box LLMs"), also index the inner entity.
            if let Some(inner) = extract_of_embedded_entity(&right_clean) {
                let inner_kind = infer_entity_type(&inner, None);
                out.entities.push(Entity {
                    name: inner.clone(),
                    entity_type: inner_kind.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &inner,
                        doc_id,
                        base_line,
                    ),
                });
            }

            return out;
        }
    }

    // 2. Generic SVO fallback for arbitrary English verbs (e.g., "Alice mentors Bob", "Apollo 11 launched from ...").
    if let Some((subj_raw, verb_phrase, obj_raw)) = extract_generic_svo(clause) {
        let mut subj = clean_noun_phrase(subj_raw);
        let mut used_pronoun = false;
        if is_pronoun(&subj) {
            if let Some(ant) = antecedent {
                subj = ant.to_string();
                used_pronoun = true;
            } else {
                return out;
            }
        }
        let (obj_core, modifiers) = split_trailing_modifiers(obj_raw);
        let obj_truncated = truncate_noun_phrase(&trim_object(obj_core));
        let obj = clean_noun_phrase(&obj_truncated);
        let subj_truncated = truncate_noun_phrase(&subj);
        let subj_final = clean_noun_phrase(&subj_truncated);
        if !subj_final.is_empty()
            && !obj.is_empty()
            && !is_invalid_entity_fragment(&subj_final)
            && !is_invalid_entity_fragment(&obj)
        {
            if !used_pronoun {
                out.entities.push(Entity {
                    name: subj_final.clone(),
                    entity_type: infer_entity_type(&subj_final, None).to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &subj_final,
                        doc_id,
                        base_line,
                    ),
                });
            }
            out.entities.push(Entity {
                name: obj.clone(),
                entity_type: infer_entity_type(&obj, None).to_string(),
                attribution: resolve_span_in_range(
                    chunk,
                    clause_range.clone(),
                    &obj,
                    doc_id,
                    base_line,
                ),
            });
            out.relationships.push(Relationship {
                source: subj_final.clone(),
                target: obj,
                rel_type: verb_phrase.to_ascii_uppercase().replace(' ', "_"),
                attribution: resolve_span_in_range(
                    chunk,
                    clause_range.clone(),
                    clause,
                    doc_id,
                    base_line,
                ),
            });
            out.primary_subject = Some(subj_final.clone());

            for (prep, mod_val, mod_raw) in modifiers {
                let mod_clean = clean_noun_phrase(&mod_val);
                if mod_clean.is_empty() {
                    continue;
                }
                let mod_kind =
                    infer_entity_type(&mod_clean, if prep == "on" { Some("Date") } else { None });
                out.entities.push(Entity {
                    name: mod_clean.clone(),
                    entity_type: mod_kind.to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &mod_clean,
                        doc_id,
                        base_line,
                    ),
                });
                let mod_rel = match prep {
                    "on" => format!("{}_ON", verb_phrase.to_ascii_uppercase().replace(' ', "_")),
                    "in" if mod_kind == "Date" => {
                        format!("{}_IN", verb_phrase.to_ascii_uppercase().replace(' ', "_"))
                    }
                    "in" if is_code_language(&mod_clean) => "WRITTEN_IN".to_string(),
                    "in" => "LOCATED_IN".to_string(),
                    _ => "ASSOCIATED_WITH".to_string(),
                };
                out.relationships.push(Relationship {
                    source: subj.clone(),
                    target: mod_clean,
                    rel_type: mod_rel,
                    attribution: resolve_span_in_range(
                        chunk,
                        clause_range.clone(),
                        &mod_raw,
                        doc_id,
                        base_line,
                    ),
                });
            }
        }
    }

    out
}

fn build_relation_snippet<'a>(
    clause: &'a str,
    match_start: usize,
    match_end: usize,
    right_core: &'a str,
) -> &'a str {
    let trimmed_right = right_core.trim();
    if trimmed_right.is_empty() {
        return clause[match_start..match_end].trim();
    }
    // Try returning `<verb phrase> <object>` slice directly from `clause`.
    if let Some(rel_off) = clause[match_end..].find(trimmed_right) {
        let end = match_end + rel_off + trimmed_right.len();
        return clause[match_start..end].trim();
    }
    clause[match_start..match_end].trim()
}

/// Whether a sentence is a legal notice (ownership of marks, copyright, licensing), which
/// states nothing about what the document is about. "A trademark is a sign" is not one.
pub(crate) fn is_legal_notice(sentence: &str) -> bool {
    const MARKERS: &[&str] = &[
        "trademarks of",
        "trademark of",
        "registered trademark",
        "are trademarks",
        "all rights reserved",
        "copyright ©",
        "copyright (c)",
        "used under license",
    ];
    let flat = sentence
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
    MARKERS.iter().any(|m| flat.contains(m))
}

/// "Confidential - Do Not Distribute" and the like: page footers, not names.
fn has_handling_notice(text: &str) -> bool {
    const NOTICES: &[&str] = &[
        "do not distribute",
        "do not copy",
        "do not duplicate",
        "do not circulate",
        "do not reproduce",
        "not for distribution",
        "internal use only",
        "strictly confidential",
    ];
    let lower = text.to_ascii_lowercase();
    NOTICES.iter().any(|n| lower.contains(n))
}

/// The byte ranges of legal notices. A notice may wrap over several lines, so this reads
/// whole sentences: up to a full stop or a blank line.
fn legal_ranges(text: &str) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let mut start = 0usize;
    let bytes = text.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        let stop = matches!(b, b'.' | b'!' | b'?')
            && bytes.get(i + 1).is_none_or(u8::is_ascii_whitespace)
            && !ends_with_abbreviation(&text[start..=i]);
        let blank =
            b == b'\n' && (text[i + 1..].starts_with('\n') || text[i + 1..].starts_with("\r\n"));
        if stop || blank || i + 1 == bytes.len() {
            let end = if text.is_char_boundary(i + 1) {
                i + 1
            } else {
                text.len()
            };
            if is_legal_notice(&text[start..end]) {
                out.push(start..end);
            }
            start = end;
        }
    }
    out
}

/// Ends an object where another clause begins ("the audio you have recorded", "data that
/// tells ..."), drops a dangling conjunction or article, and rejects one that only points
/// back at something else ("it easy to ...").
fn trim_object(object: &str) -> String {
    let mut words: Vec<&str> = object.split_whitespace().collect();
    if words
        .first()
        .is_some_and(|w| matches!(*w, "it" | "them" | "as"))
    {
        return String::new();
    }
    let clause_start = |w: &str| {
        matches!(
            w,
            "you" | "we" | "they" | "he" | "she" | "that" | "which" | "who" | "where" | "when"
        )
    };
    // An opening bracket that never closes starts an aside the object was cut inside.
    // The closing bracket at the very end is stripped later, so it does not count.
    let unclosed = !object
        .trim_end_matches(['.', ',', ';', ':', ')'])
        .contains(')');
    if let Some(at) = words
        .iter()
        .skip(1)
        .position(|w| clause_start(w) || (unclosed && w.starts_with('(')))
    {
        words.truncate(at + 1);
    }
    while words.last().is_some_and(|w| {
        matches!(
            w.trim_matches(|c: char| !c.is_alphanumeric()),
            "" | "and"
                | "or"
                | "but"
                | "nor"
                | "of"
                | "to"
                | "into"
                | "from"
                | "the"
                | "a"
                | "an"
                | "with"
                | "for"
                | "although"
        )
    }) {
        words.pop();
    }
    words
        .join(" ")
        .trim_end_matches([',', ';', ':'])
        .to_string()
}

fn split_sentences(text: &str) -> Vec<Range<usize>> {
    let mut ranges = Vec::new();
    let bytes = text.as_bytes();
    let mut start = 0usize;
    let mut i = 0usize;

    while i < bytes.len() {
        let b = bytes[i];
        if b == b'\n' {
            let segment = text[start..i].trim();
            if !segment.is_empty() {
                ranges.push(start..i);
            }
            i += 1;
            start = i;
            continue;
        }

        if b == b'.' || b == b'!' || b == b'?' {
            let next_is_boundary = i + 1 >= bytes.len()
                || bytes[i + 1].is_ascii_whitespace()
                || bytes[i + 1] == b'"'
                || bytes[i + 1] == b')';

            let is_decimal = b == b'.'
                && i > 0
                && i + 1 < bytes.len()
                && bytes[i - 1].is_ascii_digit()
                && bytes[i + 1].is_ascii_digit();

            let is_abbrev = b == b'.' && ends_with_abbreviation(&text[start..=i]);

            if next_is_boundary && !is_decimal && !is_abbrev {
                let end = i + 1;
                if !text[start..end].trim().is_empty() {
                    ranges.push(start..end);
                }
                i = end;
                while i < bytes.len() && bytes[i].is_ascii_whitespace() && bytes[i] != b'\n' {
                    i += 1;
                }
                start = i;
                continue;
            }
        }
        i += 1;
    }

    if start < bytes.len() && !text[start..].trim().is_empty() {
        ranges.push(start..bytes.len());
    }
    ranges
}

fn ends_with_abbreviation(prefix: &str) -> bool {
    let trimmed = prefix.trim_end();
    let lower = trimmed.to_ascii_lowercase();
    const ABBREVS: &[&str] = &[
        "dr.", "mr.", "mrs.", "ms.", "prof.", "sr.", "jr.", "st.", "vs.", "etc.", "inc.", "ltd.",
        "corp.", "e.g.", "i.e.", "fig.", "no.", "vol.", "jan.", "feb.", "mar.", "apr.", "aug.",
        "sept.", "sep.", "oct.", "nov.", "dec.",
    ];
    // Whole words only: "list." is not "st.".
    ABBREVS.iter().any(|a| {
        lower.strip_suffix(a).is_some_and(|before| {
            !before
                .chars()
                .next_back()
                .is_some_and(char::is_alphanumeric)
        })
    })
}

fn split_clauses(chunk: &str, sent_range: Range<usize>) -> Vec<Range<usize>> {
    let slice = &chunk[sent_range.clone()];
    let mut out = Vec::new();
    let mut start = 0usize;
    let separators = ["; ", ", and ", ", but ", ", while ", ", whereas "];

    let mut pos = 0usize;
    while pos < slice.len() {
        if !slice.is_char_boundary(pos) {
            pos += 1;
            continue;
        }
        let rest = &slice[pos..];
        let matched = separators.iter().any(|sep| {
            rest.len() >= sep.len()
                && rest.is_char_boundary(sep.len())
                && rest[..sep.len()].eq_ignore_ascii_case(sep)
        });
        if matched {
            let end = pos;
            if !slice[start..end].trim().is_empty() {
                out.push((sent_range.start + start)..(sent_range.start + end));
            }
            // Skip only the "; " or ", "; strip_leading_connectors drops any conjunction left behind.
            start = pos + 2;
            pos = start;
        } else {
            pos += rest.chars().next().map(|c| c.len_utf8()).unwrap_or(1);
        }
    }

    if start < slice.len() && !slice[start..].trim().is_empty() {
        out.push((sent_range.start + start)..(sent_range.start + slice.len()));
    }
    if out.is_empty() {
        out.push(sent_range);
    }
    out
}

fn strip_leading_connectors(s: &str) -> &str {
    let mut cur = s.trim();
    let connectors = [
        "and ",
        "but ",
        "while ",
        "whereas ",
        "however, ",
        "additionally, ",
        "moreover, ",
        "furthermore, ",
        "also, ",
        "then ",
    ];
    loop {
        let mut stripped = false;
        for conn in connectors {
            if cur.len() >= conn.len()
                && cur.is_char_boundary(conn.len())
                && cur[..conn.len()].eq_ignore_ascii_case(conn)
            {
                cur = cur[conn.len()..].trim_start();
                stripped = true;
                break;
            }
        }
        if !stripped {
            break;
        }
    }
    cur
}

/// Cleans raw text extracted from documents or PDFs by re-joining words broken
/// across line-wraps with hyphens (e.g., "modula- \n tion" -> "modulation").
pub fn dehyphenate_text(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let lines: Vec<&str> = text.lines().collect();
    for (i, line) in lines.iter().enumerate() {
        let trimmed_line = line.trim_end();
        if trimmed_line.ends_with('-') && i + 1 < lines.len() {
            let next_line = lines[i + 1].trim_start();
            // Check if next line starts with lowercase letters (continuation of broken word)
            if let Some(first_word) = next_line.split_whitespace().next() {
                if first_word.chars().all(|c| c.is_ascii_alphabetic())
                    && first_word
                        .chars()
                        .next()
                        .map(|c| c.is_ascii_lowercase())
                        .unwrap_or(false)
                {
                    out.push_str(&trimmed_line[..trimmed_line.len() - 1]);
                    continue;
                }
            }
        }
        out.push_str(line);
        out.push('\n');
    }
    // Also handle inline broken syllables like "modula- tion"
    out.lines()
        .map(join_broken_syllables)
        .collect::<Vec<_>>()
        .join("\n")
        .trim_end()
        .to_string()
}

fn join_broken_syllables(line: &str) -> String {
    let mut result = String::with_capacity(line.len());
    let tokens: Vec<&str> = line.split_whitespace().collect();
    let mut i = 0;
    while i < tokens.len() {
        let tok = tokens[i];
        if tok.ends_with('-') && tok.len() > 2 && i + 1 < tokens.len() {
            let next = tokens[i + 1];
            let clean_tok = &tok[..tok.len() - 1];
            if clean_tok.chars().all(|c| c.is_ascii_alphabetic())
                && next.trim_end_matches(|c: char| c.is_ascii_punctuation()).chars().all(|c| c.is_ascii_alphabetic())
                // "pre- and post-" is not a broken word.
                && !matches!(next, "and" | "or")
                && next.chars().next().map(|c| c.is_ascii_lowercase()).unwrap_or(false)
            {
                result.push_str(clean_tok);
                result.push_str(next);
                result.push(' ');
                i += 2;
                continue;
            }
        }
        result.push_str(tok);
        result.push(' ');
        i += 1;
    }
    result.trim_end().to_string()
}

/// Checks whether a candidate string is an invalid orphan fragment or grammatical suffix
/// (e.g. "tion", "ing", "ment", "ed", single letters, or broken symbols).
pub fn is_invalid_entity_fragment(name: &str) -> bool {
    let trimmed = name.trim();
    let s = trimmed.to_ascii_lowercase();
    if s.len() < 2 {
        return true;
    }
    // Reject leaked Markdown formatting or colon-terminated heading artifacts (e.g. "Clarify the MCP Path:** Remind")
    if s.contains("**") || s.contains("__") || s.contains('`') || s.contains(':') {
        return true;
    }
    // Discard interrogatives, prepositions, articles, pronouns, and keyboard/UI modifiers erroneously parsed as entities
    const STOP_AND_INTERROGATIVES: &[&str] = &[
        "what",
        "what's",
        "whats",
        "who",
        "who's",
        "whos",
        "where",
        "where's",
        "when",
        "when's",
        "why",
        "how",
        "which",
        "whose",
        "whom",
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
        "into",
        "onto",
        "upon",
        "about",
        "the",
        "a",
        "an",
        "and",
        "or",
        "but",
        "nor",
        "so",
        "yet",
        "this",
        "that",
        "these",
        "those",
        "there",
        "here",
        "its",
        "their",
        "our",
        "your",
        "my",
        "ctrl",
        "alt",
        "cmd",
        "command",
        "shift",
        "opt",
        "option",
        "esc",
        "tab",
        "pc",
        "mac",
        "possible",
        "approaches",
        // Filler words.
        "all",
        "only",
        "each",
        "every",
        "any",
        "some",
        "one",
        "more",
        "most",
        "other",
        "such",
        "also",
        "if",
        "not",
        "no",
        "off",
        "watch out",
        "heads up",
        "next steps",
        "key takeaways",
        "bottom line",
        "short answer",
    ];
    if STOP_AND_INTERROGATIVES.contains(&s.as_str()) {
        return true;
    }
    // Reject phrases starting with interrogatives, prepositions, or filler adverbs
    const INVALID_PREFIXES: &[&str] = &[
        "what ", "what's ", "whats ", "who ", "where ", "when ", "why ", "how ", "which ", "on ",
        "in ", "at ", "to ", "for ", "with ", "from ", "by ", "into ", "onto ", "about ",
        "already ", "really ", "very ", "still ", "just ", "if ", "once ", "only ", "you ", "its ",
    ];
    for prefix in INVALID_PREFIXES {
        if s.starts_with(prefix) {
            return true;
        }
    }
    // Reject English negative contractions inside fragment labels (e.g. "Wall Don't Fight It")
    const CONTRACTIONS: &[&str] = &[
        "don't",
        "won't",
        "can't",
        "isn't",
        "aren't",
        "wasn't",
        "weren't",
        "doesn't",
        "didn't",
        "haven't",
        "hasn't",
        "hadn't",
        "shouldn't",
        "couldn't",
        "wouldn't",
    ];
    if s.split_whitespace().any(|w| {
        let clean = w.trim_matches(|c: char| !c.is_ascii_alphabetic() && c != '\'');
        CONTRACTIONS.contains(&clean)
    }) {
        return true;
    }
    // Reject dangling auxiliary/participle endings (e.g. "Ship Over Collecting Having")
    if let Some(last_word) = s.split_whitespace().last() {
        let last_clean = last_word.trim_matches(|c: char| !c.is_alphanumeric());
        if matches!(last_clean, "having" | "being" | "doing" | "getting") {
            return true;
        }
    }
    // Reject lowercase-starting gerund verb phrases (e.g. "losing game of whack-a-mole")
    if trimmed
        .chars()
        .next()
        .is_some_and(|c| c.is_ascii_lowercase())
    {
        if let Some(first_word) = s.split_whitespace().next() {
            let first_clean = first_word.trim_matches(|c: char| !c.is_alphanumeric());
            if first_clean.len() > 4 && first_clean.ends_with("ing") && !is_ing_compound(&s) {
                return true;
            }
        }
    }

    const SUFFIX_FRAGMENTS: &[&str] = &[
        "tion", "tions", "sion", "sions", "ing", "ings", "ment", "ments", "able", "ible", "ness",
        "nesses", "ity", "ities", "ive", "ives", "ous", "ful", "less", "ship", "ships", "ance",
        "ence", "ally", "ately", "edly", "ingly",
    ];
    if SUFFIX_FRAGMENTS.contains(&s.as_str()) {
        return true;
    }
    // Reject phrases where the first word is an orphan suffix fragment (e.g. "tion approaches zero")
    if let Some(first_word) = s.split_whitespace().next() {
        let first_clean = first_word.trim_matches(|c: char| !c.is_alphanumeric());
        if SUFFIX_FRAGMENTS.contains(&first_clean) {
            return true;
        }
    }
    !s.chars().any(|c| c.is_alphanumeric())
}

/// "rigging kit", "mixing desk": a lone singular thing after an "-ing" word names an object.
/// As an action it would need an article ("rigging the kit").
fn is_ing_compound(lower: &str) -> bool {
    const HEADS: &[&str] = &[
        "area", "board", "desk", "engine", "guide", "kit", "line", "machine", "manual", "plant",
        "room", "station", "system", "table", "tool",
    ];
    let mut words = lower.split_whitespace();
    words.next().is_some()
        && words.next().is_some_and(|w| HEADS.contains(&w))
        && words.next().is_none()
}

/// Truncates a candidate noun phrase at the boundary before auxiliary/modal verbs,
/// prepositions, or punctuation to prevent capturing fragments like "warping engine has",
/// "interface can be", or "Library is now".
pub fn truncate_noun_phrase(phrase: &str) -> String {
    const VERB_CUTOFFS: &[&str] = &[
        "is", "are", "was", "were", "has", "have", "had", "can", "could", "will", "would", "may",
        "might", "shall", "should", "must", "does", "do", "did", "now", "also", "then", "which",
        "that", "where", "when", "while", "as", "offers", "offer", "creates", "create", "features",
        "feature",
    ];

    let mut words = Vec::new();
    for word in phrase.split_whitespace() {
        let clean = word
            .trim_matches(|c: char| !c.is_alphanumeric())
            .to_ascii_lowercase();
        if VERB_CUTOFFS.contains(&clean.as_str()) {
            break;
        }
        words.push(word.trim_matches(|c: char| matches!(c, ',' | ';' | ':' | '.')));
    }

    while let Some(last) = words.last() {
        let l_clean = last.to_ascii_lowercase();
        if matches!(
            l_clean.as_str(),
            "of" | "in"
                | "on"
                | "at"
                | "to"
                | "for"
                | "with"
                | "by"
                | "and"
                | "or"
                | "the"
                | "a"
                | "an"
                | "even"
        ) {
            words.pop();
        } else {
            break;
        }
    }

    words.join(" ")
}

fn clean_noun_phrase(raw: &str) -> String {
    let mut s = raw.trim().trim_matches(|c: char| {
        matches!(
            c,
            '.' | ',' | ';' | ':' | '!' | '?' | '"' | '\'' | '(' | ')'
        )
    });
    let articles = ["the ", "a ", "an "];
    loop {
        let mut changed = false;
        for art in articles {
            if s.len() >= art.len()
                && s.is_char_boundary(art.len())
                && s[..art.len()].eq_ignore_ascii_case(art)
            {
                s = s[art.len()..].trim_start();
                changed = true;
                break;
            }
        }
        if !changed {
            break;
        }
    }
    s.trim_matches(|c: char| matches!(c, '.' | ',' | ';' | ':' | '!' | '?' | '"' | '\''))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn find_phrase_boundary<'a>(
    clause: &'a str,
    phrase: &str,
) -> Option<(&'a str, usize, usize, &'a str)> {
    let lower = clause.to_ascii_lowercase();
    let pat = phrase.to_ascii_lowercase();
    let mut search_from = 0usize;

    while let Some(rel) = lower[search_from..].find(&pat) {
        let start = search_from + rel;
        let end = start + pat.len();
        let left_ok = start == 0
            || !clause[..start]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_alphanumeric());
        let right_ok = end == clause.len()
            || !clause[end..]
                .chars()
                .next()
                .is_some_and(|c| c.is_alphanumeric());
        if left_ok && right_ok && clause.is_char_boundary(start) && clause.is_char_boundary(end) {
            return Some((clause[..start].trim(), start, end, clause[end..].trim()));
        }
        search_from = start + 1;
        while search_from < lower.len() && !lower.is_char_boundary(search_from) {
            search_from += 1;
        }
    }
    None
}

fn split_trailing_modifiers(right: &str) -> (&str, Vec<(&'static str, String, String)>) {
    let mut core = right.trim();
    let mut mods = Vec::new();
    let preps: &[&str] = &[" on ", " since ", " in ", " at "];

    // Repeatedly peel trailing prepositional date/location modifiers from right to left.
    loop {
        let mut best: Option<(usize, &'static str)> = None;
        let lower = core.to_ascii_lowercase();
        for &prep in preps {
            if let Some(idx) = lower.rfind(prep) {
                let candidate = core[idx + prep.len()..].trim();
                let is_valid_mod = match prep.trim() {
                    "on" | "since" => looks_like_date(candidate),
                    "in" => looks_like_date(candidate) || looks_like_proper_noun(candidate),
                    "at" => looks_like_proper_noun(candidate),
                    _ => false,
                };
                if is_valid_mod && idx > 0 && best.is_none_or(|(b_idx, _)| idx > b_idx) {
                    best = Some((idx, prep.trim()));
                }
            }
        }

        if let Some((idx, prep)) = best {
            let mod_raw = core[idx..].trim().to_string();
            let mod_val = core[idx + prep.len() + 2..].trim().to_string();
            mods.push((prep, mod_val, mod_raw));
            core = core[..idx].trim();
        } else {
            break;
        }
    }

    mods.reverse();
    (core, mods)
}

/// Words that are nearly always verbs in this form. Anything else never becomes a relation:
/// guessing from a trailing "s" or "ed" turned nouns ("species") and possessives into verbs.
/// Words that are as often nouns or adjectives ("samples", "effects", "selected") stay out.
const COMMON_VERBS: &[&str] = &[
    "accepts",
    "achieves",
    "acquires",
    "activates",
    "adds",
    "affects",
    "allows",
    "applies",
    "appears",
    "attracts",
    "avoids",
    "becomes",
    "begins",
    "belongs",
    "borders",
    "brings",
    "builds",
    "carries",
    "causes",
    "collects",
    "combines",
    "compares",
    "completes",
    "comprises",
    "connects",
    "consists",
    "consumes",
    "contains",
    "controls",
    "converts",
    "covers",
    "creates",
    "defines",
    "delivers",
    "depends",
    "describes",
    "destroys",
    "determines",
    "develops",
    "eats",
    "emits",
    "enables",
    "encodes",
    "enhances",
    "ensures",
    "establishes",
    "exceeds",
    "explains",
    "exposes",
    "extends",
    "feeds",
    "follows",
    "forms",
    "generates",
    "gives",
    "governs",
    "grows",
    "guides",
    "handles",
    "helps",
    "hosts",
    "identifies",
    "illustrates",
    "implements",
    "improves",
    "includes",
    "increases",
    "indicates",
    "influences",
    "inherits",
    "introduces",
    "involves",
    "invokes",
    "keeps",
    "leads",
    "lets",
    "makes",
    "manages",
    "maps",
    "measures",
    "mentors",
    "modifies",
    "monitors",
    "needs",
    "occupies",
    "occurs",
    "offers",
    "operates",
    "opens",
    "owns",
    "performs",
    "permits",
    "plays",
    "pollinates",
    "precedes",
    "prepares",
    "prevents",
    "produces",
    "protects",
    "provides",
    "publishes",
    "raises",
    "reaches",
    "receives",
    "recognizes",
    "reduces",
    "refers",
    "reflects",
    "regulates",
    "relates",
    "relies",
    "removes",
    "replaces",
    "represents",
    "requires",
    "resembles",
    "resets",
    "resides",
    "responds",
    "restores",
    "retains",
    "returns",
    "reveals",
    "runs",
    "sells",
    "sends",
    "serves",
    "shares",
    "shows",
    "specifies",
    "stores",
    "supports",
    "surrounds",
    "synchronizes",
    "takes",
    "teaches",
    "treats",
    "uses",
    "varies",
    "writes",
    // Past forms that are rarely used as adjectives.
    "acquired",
    "announced",
    "joined",
    "purchased",
    "became",
    "began",
    "brought",
    "built",
    "developed",
    "discovered",
    "established",
    "founded",
    "gave",
    "introduced",
    "invented",
    "launched",
    "led",
    "made",
    "proposed",
    "published",
    "ran",
    "took",
    "won",
    "wrote",
    // Supply and upkeep verbs. See `NO_PASSIVE_VERBS`; "supplies" is handled on its own.
    "commissioned",
    "funded",
    "hired",
    "manufactured",
    "manufactures",
    "repaired",
    "sponsored",
    "supplied",
];

/// Read only in the active voice: "was repaired by" would otherwise give a subject ending in "was".
const NO_PASSIVE_VERBS: &[&str] = &[
    "commissioned",
    "funded",
    "hired",
    "manufactured",
    "repaired",
    "sponsored",
    "supplied",
];

const UPKEEP_ADVERBS: &[&str] = &[
    "newly", "recently", "freshly", "partly", "fully", "poorly", "badly", "hastily",
];

/// Verbs as they follow a plural, with the form the relation is stored under, so "grommets
/// contain" and "the kit contains" agree. Words that are as often nouns stay out.
const PLURAL_VERBS: &[(&str, &str)] = &[
    ("contain", "contains"),
    ("create", "creates"),
    ("describe", "describes"),
    ("enable", "enables"),
    ("generate", "generates"),
    ("improve", "improves"),
    ("include", "includes"),
    ("prevent", "prevents"),
    ("produce", "produces"),
    ("protect", "protects"),
    ("provide", "provides"),
    ("receive", "receives"),
    ("reduce", "reduces"),
    ("require", "requires"),
];

/// The stored form of a plural verb at `idx`, when a plain plural of one or two words opens the
/// clause before it. Anything longer may hide another verb ("Ada says boxes contain ...") or a
/// negation, and a quantifier ("few boxes contain ...") would change the fact.
fn plural_verb(words: &[(usize, usize, &str)], idx: usize) -> Option<&'static str> {
    const NOT_A_SUBJECT: &[&str] = &[
        "all", "any", "both", "can", "could", "did", "do", "does", "ensure", "few", "fewer",
        "help", "helps", "her", "his", "if", "its", "lets", "let", "make", "makes", "many", "may",
        "might", "most", "must", "my", "no", "not", "other", "our", "should", "some", "such",
        "their", "these", "those", "to", "what", "when", "where", "which", "will", "would", "your",
    ];
    const NOT_PLURAL: &[&str] = &[
        "across",
        "always",
        "as",
        "besides",
        "has",
        "is",
        "perhaps",
        "sometimes",
        "this",
        "thus",
        "towards",
        "unless",
        "us",
        "was",
        "yes",
    ];
    let stored = PLURAL_VERBS
        .iter()
        .find(|(plural, _)| *plural == words[idx].2)?
        .1;
    let lower = |i: usize| words[i].2.to_ascii_lowercase();
    let first = usize::from(["a", "an", "the"].contains(&lower(0).as_str()));
    let noun = lower(idx - 1);
    let object = lower(idx + 1);
    let plain = (first..idx).all(|i| {
        let w = lower(i);
        w.chars().all(|c| c.is_alphanumeric() || c == '-') && !NOT_A_SUBJECT.contains(&w.as_str())
    });
    (first < idx
        && idx - first <= 2
        && plain
        && noun.ends_with('s')
        && !noun.ends_with("ss")
        && !NOT_PLURAL.contains(&noun.as_str())
        && !["no", "not", "neither", "nothing", "none"].contains(&object.as_str()))
    .then_some(stored)
}

/// "supplies" is as often a noun. It is read as a verb between two names, or after a subject that
/// opens with an article or is a full name: before another article, or as "the mill supplies flour".
fn supplies_reads_as_verb(words: &[(usize, usize, &str)], idx: usize) -> bool {
    const ARTICLES: &[&str] = &["a", "an", "the"];
    const AUXILIARIES: &[&str] = &["is", "are", "was", "were", "has", "have", "had"];
    // "the office supplies": words that usually qualify the noun.
    const MODIFIERS: &[&str] = &[
        "art",
        "cleaning",
        "craft",
        "emergency",
        "food",
        "fuel",
        "kitchen",
        "medical",
        "office",
        "party",
        "power",
        "relief",
        "school",
        "water",
    ];
    const NOT_AN_OBJECT: &[&str] = &[
        "about", "after", "again", "and", "as", "at", "before", "but", "can", "for", "from",
        "here", "in", "may", "might", "must", "of", "on", "or", "so", "than", "that", "there",
        "to", "today", "tomorrow", "will", "with",
        "would", // Past forms not in `COMMON_VERBS`.
        "came", "cost", "fell", "got", "grew", "kept", "lay", "left", "sat", "sold", "stood",
        "went",
    ];
    let lower: Vec<String> = words
        .iter()
        .map(|w| {
            w.2.trim_matches(|c: char| !c.is_alphanumeric())
                .to_ascii_lowercase()
        })
        .collect();
    let capitalised = |s: &str| s.starts_with(char::is_uppercase);
    let Some(object) = (idx + 1..words.len()).find(|&i| !ARTICLES.contains(&lower[i].as_str()))
    else {
        return false;
    };
    if capitalised(words[idx - 1].2) && capitalised(words[object].2) {
        return true;
    }
    let (prev, next) = (lower[idx - 1].as_str(), lower[idx + 1].as_str());
    let verb = |w: &str| COMMON_VERBS.contains(&w) || (w.ends_with("ed") && !w.ends_with("eed"));
    let plural_verb = |w: &str| PLURAL_VERBS.iter().any(|(p, _)| *p == w);
    let article = ARTICLES.contains(&lower[0].as_str());
    // "Hollis Reed supplies flanges": two or three capitalised words.
    let full_name = (2..=3).contains(&idx) && words[..idx].iter().all(|w| capitalised(w.2));
    if idx < 2 || !(article || full_name) || verb(prev) || prev == "bought" {
        return false;
    }
    if object > idx + 1 {
        return !lower[object..]
            .iter()
            .any(|w| AUXILIARIES.contains(&w.as_str()));
    }
    // A bare object ends the clause or hands over to a preposition; "supplies list grew" does not.
    let ends_there = lower
        .get(idx + 2)
        .is_none_or(|w| ["for", "from", "in", "to", "with", "daily"].contains(&w.as_str()));
    (idx == 2 || full_name)
        && ends_there
        && !MODIFIERS.contains(&prev)
        && !verb(next)
        && !plural_verb(next)
        && !next.ends_with("ly")
        && !AUXILIARIES.contains(&next)
        && !NOT_AN_OBJECT.contains(&next)
}

fn extract_generic_svo(clause: &str) -> Option<(&str, String, &str)> {
    let words: Vec<(usize, usize, &str)> = word_spans(clause);
    if words.len() < 3 {
        return None;
    }

    const TRAILING_PREPS: &[&str] = &["from", "into", "to", "with", "for", "by", "through", "over"];

    for idx in 1..words.len() - 1 {
        let (_, _, w) = words[idx];
        let w_lower = w.to_ascii_lowercase();
        // Lowercase only, so a capitalised name is not read as a verb. An exact match also
        // rules out possessives and contractions, straight or curly.
        let starts_lower = w.chars().next().is_some_and(|c| c.is_ascii_lowercase());
        let supplies = w_lower == "supplies" && supplies_reads_as_verb(&words, idx);
        let plural = plural_verb(&words, idx);
        if !starts_lower
            || !(COMMON_VERBS.contains(&w_lower.as_str()) || supplies || plural.is_some())
        {
            continue;
        }
        let prev = words[idx - 1].2.to_ascii_lowercase();
        if NO_PASSIVE_VERBS.contains(&w_lower.as_str())
            && ["am", "are", "be", "been", "being", "is", "was", "were"].contains(&prev.as_str())
        {
            continue;
        }

        let mut subj_words = idx;
        if NO_PASSIVE_VERBS.contains(&w_lower.as_str()) {
            while subj_words > 1
                && UPKEEP_ADVERBS.contains(&words[subj_words - 1].2.to_ascii_lowercase().as_str())
            {
                subj_words -= 1;
            }
            // "the newly repaired engine": only an article is left, so this is an adjective.
            if subj_words < idx
                && ["a", "an", "the"]
                    .contains(&words[subj_words - 1].2.to_ascii_lowercase().as_str())
            {
                continue;
            }
        }
        let subj_end = words[subj_words - 1].1;
        let mut verb_tokens = vec![plural.unwrap_or(w_lower.as_str())];
        let mut obj_word_idx = idx + 1;

        if obj_word_idx + 1 < words.len() {
            let next_lower = words[obj_word_idx].2.to_ascii_lowercase();
            if TRAILING_PREPS.contains(&next_lower.as_str()) {
                verb_tokens.push(words[obj_word_idx].2);
                obj_word_idx += 1;
            }
        }

        if obj_word_idx >= words.len() {
            continue;
        }
        let obj_start = words[obj_word_idx].0;
        let subj = clause[..subj_end].trim();
        let mut obj = clause[obj_start..].trim();
        // "supplies flanges to Lantern House": the thing supplied, not who gets it.
        if w_lower.starts_with("suppl") {
            obj = obj.split(" to ").next().unwrap_or(obj);
        }
        if !subj.is_empty() && !obj.is_empty() && subj.split_whitespace().count() <= 5 {
            return Some((subj, verb_tokens.join("_"), obj));
        }
    }
    None
}

fn word_spans(s: &str) -> Vec<(usize, usize, &str)> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in s.char_indices() {
        if ch.is_whitespace() {
            if let Some(st) = start.take() {
                out.push((st, idx, &s[st..idx]));
            }
        } else if start.is_none() {
            start = Some(idx);
        }
    }
    if let Some(st) = start {
        out.push((st, s.len(), &s[st..]));
    }
    out
}

fn extract_of_embedded_entity(phrase: &str) -> Option<String> {
    let lower = phrase.to_ascii_lowercase();
    let idx = lower.find(" of ")?;
    let tail = clean_noun_phrase(&phrase[idx + 4..]);
    if tail.is_empty() {
        return None;
    }
    if looks_like_proper_noun(&tail) || tail.split_whitespace().any(looks_like_acronym) {
        Some(tail)
    } else {
        None
    }
}

fn extract_salient_entities(sentence: &str) -> Vec<(String, &'static str)> {
    let mut out = Vec::new();
    let tokens: Vec<&str> = sentence.split_whitespace().collect();
    let mut i = 0usize;

    while i < tokens.len() {
        let tok = trim_token_punct(tokens[i]);
        if tok.is_empty() {
            i += 1;
            continue;
        }

        // Capture consecutive capitalized words (skipping sentence-initial stopwords like "The").
        if is_capitalized_entity_start(tok, i == 0) {
            let mut span_words = vec![tok];
            let mut j = i + 1;
            while j < tokens.len() {
                let next = trim_token_punct(tokens[j]);
                if !next.is_empty() && is_capitalized_entity_cont(next) {
                    span_words.push(next);
                    j += 1;
                } else {
                    break;
                }
            }

            if span_words.len() >= 2 || looks_like_acronym(span_words[0]) {
                let phrase = span_words.join(" ");
                let kind = infer_entity_type(&phrase, None);
                out.push((phrase, kind));
            }
            i = j;
        } else {
            i += 1;
        }
    }

    out
}

fn trim_token_punct(tok: &str) -> &str {
    tok.trim_matches(|c: char| !c.is_alphanumeric() && c != '-' && c != '.')
        .trim_end_matches('.')
}

fn is_capitalized_entity_start(tok: &str, is_first_word: bool) -> bool {
    let Some(first) = tok.chars().next() else {
        return false;
    };
    if !first.is_ascii_uppercase() {
        return false;
    }
    if is_first_word {
        let lower = tok.to_ascii_lowercase();
        !matches!(
            lower.as_str(),
            "the"
                | "a"
                | "an"
                | "it"
                | "this"
                | "that"
                | "these"
                | "those"
                | "he"
                | "she"
                | "they"
                | "we"
                | "in"
                | "on"
                | "at"
                | "when"
                | "while"
        )
    } else {
        true
    }
}

fn is_capitalized_entity_cont(tok: &str) -> bool {
    let Some(first) = tok.chars().next() else {
        return false;
    };
    first.is_ascii_uppercase() || tok.chars().all(|c| c.is_ascii_digit())
}

fn is_pronoun(s: &str) -> bool {
    let first = s.split_whitespace().next().unwrap_or("");
    matches!(
        first.to_ascii_lowercase().as_str(),
        "it" | "they" | "he" | "she" | "this" | "that"
    )
}

fn looks_like_acronym(word: &str) -> bool {
    let trimmed = word.strip_suffix('s').unwrap_or(word);
    let letters: Vec<char> = trimmed
        .chars()
        .filter(|c| c.is_ascii_alphabetic())
        .collect();
    letters.len() >= 2 && letters.iter().all(|c| c.is_ascii_uppercase())
}

fn looks_like_proper_noun(s: &str) -> bool {
    s.split_whitespace()
        .next()
        .and_then(|w| w.chars().next())
        .is_some_and(|c| c.is_ascii_uppercase())
}

fn looks_like_date(s: &str) -> bool {
    let lower = s.trim().to_ascii_lowercase();
    const MONTHS: &[&str] = &[
        "jan",
        "january",
        "feb",
        "february",
        "mar",
        "march",
        "apr",
        "april",
        "may",
        "jun",
        "june",
        "jul",
        "july",
        "aug",
        "august",
        "sep",
        "sept",
        "september",
        "oct",
        "october",
        "nov",
        "november",
        "dec",
        "december",
    ];
    if MONTHS
        .iter()
        .any(|m| lower.split_whitespace().any(|w| w.trim_matches(',') == *m))
    {
        return true;
    }
    // 4-digit year or ordinal day like "1st", "2nd", "3rd", "14th" or ISO date.
    lower.split_whitespace().any(|w| {
        let w = w.trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != '-');
        (w.len() == 4 && w.parse::<u16>().is_ok_and(|y| (1900..=2100).contains(&y)))
            || w.ends_with("st") && w[..w.len() - 2].chars().all(|c| c.is_ascii_digit())
            || w.ends_with("nd") && w[..w.len() - 2].chars().all(|c| c.is_ascii_digit())
            || w.ends_with("rd") && w[..w.len() - 2].chars().all(|c| c.is_ascii_digit())
            || w.ends_with("th") && w[..w.len() - 2].chars().all(|c| c.is_ascii_digit())
            || (w.len() == 10 && w.as_bytes()[4] == b'-' && w.as_bytes()[7] == b'-')
    })
}

/// Infers a semantic entity type from the surface phrase and an optional contextual role hint.
pub fn infer_entity_type(name: &str, role_hint: Option<&str>) -> &'static str {
    let lower = name.to_ascii_lowercase();
    if looks_like_date(name) {
        return "Date";
    }

    const ORG_MARKERS: &[&str] = &[
        "inc",
        "corp",
        "llc",
        "ltd",
        "gmbh",
        "ag",
        "sa",
        "sarl",
        "labs",
        "lab",
        "university",
        "institute",
        "foundation",
        "company",
        "association",
        "org",
    ];
    if !lower.contains("group track")
        && lower
            .split(|c: char| !c.is_alphanumeric())
            .any(|w| ORG_MARKERS.contains(&w))
    {
        return "Organization";
    }

    const LOCATION_MARKERS: &[&str] = &[
        "allee",
        "strasse",
        "avenue",
        "boulevard",
        "berlin",
        "germany",
        "london",
        "tokyo",
        "munich",
        "zurich",
        "austin",
        "boston",
        "uk",
        "japan",
        "france",
        "switzerland",
        "california",
        "texas",
        "york",
        "francisco",
    ];
    const LOCATION_PHRASES: &[&str] = &[
        "united states",
        "united kingdom",
        "new york",
        "san francisco",
        "los angeles",
    ];
    if LOCATION_PHRASES.iter().any(|p| lower.contains(p))
        || lower
            .split(|c: char| !c.is_alphanumeric())
            .any(|w| LOCATION_MARKERS.contains(&w))
    {
        return "Location";
    }

    const TECH_MARKERS: &[&str] = &[
        "llm",
        "llms",
        "api",
        "sdk",
        "cli",
        "gui",
        "nlp",
        "rag",
        "sql",
        "json",
        "rust",
        "python",
        "database",
        "engine",
        "system",
        "service",
        "application",
        "mapper",
        "protocol",
        "framework",
        "model",
        "transformer",
        "graph",
        "search",
        "cloud",
        "audio",
        "midi",
        "synth",
        "synthesizer",
        "plugin",
        "units",
        "editor",
        "player",
        "chooser",
        "surface",
        "fx",
        "logic",
        "mac",
        "macos",
        "siri",
        "track",
        "tracks",
        "mixer",
    ];
    if lower
        .split(|c: char| !c.is_alphanumeric())
        .any(|w| TECH_MARKERS.contains(&w))
    {
        return "Technology";
    }

    if let Some(hint) = role_hint {
        if !matches!(hint, "Concept" | "Artifact" | "Entity") {
            return match hint {
                "Person" => "Person",
                "Organization" => "Organization",
                "Location" => "Location",
                "Technology" => "Technology",
                "Date" => "Date",
                _ => "Entity",
            };
        }
    }

    if lower.starts_with("dr.")
        || lower.starts_with("prof.")
        || lower.starts_with("mr.")
        || lower.starts_with("ms.")
        || lower.starts_with("mrs.")
    {
        return "Person";
    }

    if let Some(hint) = role_hint {
        return match hint {
            "Artifact" => "Artifact",
            "Concept" => "Concept",
            _ => "Concept",
        };
    }

    "Concept"
}

/// The same name at the same place. A later mention is separate evidence, so it is kept.
fn same_mention(entities: &[Entity], ent: &Entity) -> bool {
    entities
        .iter()
        .any(|e| e.attribution == ent.attribution && e.name.eq_ignore_ascii_case(&ent.name))
}

fn select_antecedent<'a>(
    clause: &str,
    last_person: Option<&'a str>,
    last_subject: Option<&'a str>,
) -> Option<&'a str> {
    let trimmed = strip_leading_connectors(clause);
    let first_word = trimmed
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(first_word.as_str(), "he" | "she" | "they") {
        last_person.or(last_subject)
    } else {
        last_subject.or(last_person)
    }
}

fn extract_implied_relations(
    chunk: &str,
    sent_range: Range<usize>,
    doc_id: &str,
    base_line: usize,
) -> ClauseExtraction {
    let mut out = ClauseExtraction {
        primary_subject: None,
        entities: Vec::new(),
        relationships: Vec::new(),
    };
    let sent = &chunk[sent_range.clone()];

    // 1. Parenthetical definitions: "Entity (a description)"
    if let (Some(open), Some(close)) = (sent.find('('), sent.find(')')) {
        if open > 0 && close > open + 2 {
            let left = clean_noun_phrase(&sent[..open]);
            let inner = clean_noun_phrase(&sent[open + 1..close]);
            // Discard platform annotations like (PC), (Mac), (iOS), (Windows)
            let is_platform_tag = matches!(
                inner.to_ascii_lowercase().as_str(),
                "pc" | "mac" | "win" | "windows" | "ios" | "linux" | "android" | "osx"
            );
            // "(as chosen by you)" comments on the subject rather than saying what it is.
            let is_aside = inner.split_whitespace().next().is_some_and(|w| {
                matches!(
                    w.to_ascii_lowercase().as_str(),
                    "as" | "or"
                        | "and"
                        | "see"
                        | "for"
                        | "if"
                        | "when"
                        | "which"
                        | "although"
                        | "not"
                        | "with"
                        | "e.g"
                        | "e.g."
                        | "i.e"
                        | "i.e."
                )
            });
            let subj_words: Vec<&str> = left
                .split_whitespace()
                .rev()
                .take_while(|w| w.chars().next().is_some_and(|c| c.is_ascii_uppercase()))
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect();
            let subj = subj_words.join(" ");
            if !is_platform_tag
                && !is_aside
                && !subj.is_empty()
                && !inner.is_empty()
                && looks_like_proper_noun(&subj)
                && !is_invalid_entity_fragment(&subj)
                && !is_invalid_entity_fragment(&inner)
            {
                let snippet = sent[..=close].trim();
                out.entities.push(Entity {
                    name: subj.clone(),
                    entity_type: infer_entity_type(&subj, None).to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        sent_range.clone(),
                        &subj,
                        doc_id,
                        base_line,
                    ),
                });
                out.entities.push(Entity {
                    name: inner.clone(),
                    entity_type: infer_entity_type(&inner, Some("Concept")).to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        sent_range.clone(),
                        &inner,
                        doc_id,
                        base_line,
                    ),
                });
                out.relationships.push(Relationship {
                    source: subj,
                    target: inner,
                    rel_type: "IS_A".to_string(),
                    attribution: resolve_span_in_range(
                        chunk,
                        sent_range.clone(),
                        snippet,
                        doc_id,
                        base_line,
                    ),
                });
            }
        }
    }

    // 2. Appositives: "Jane Doe, the lead architect of Meridian Labs, ..."
    if let Some(first_comma) = sent.find(", ") {
        let head = clean_noun_phrase(&sent[..first_comma]);
        let after = &sent[first_comma + 2..];
        if let Some(second_comma) = after.find(", ") {
            let appositive_raw = after[..second_comma].trim();
            let app_lower = appositive_raw.to_ascii_lowercase();
            let starts_with_article = app_lower.starts_with("the ")
                || app_lower.starts_with("a ")
                || app_lower.starts_with("an ");
            // "A, the B, the C and others" is a list of names, not A described.
            let rest = after[second_comma + 2..].trim_start().to_ascii_lowercase();
            let is_list = ["the ", "a ", "an ", "and "]
                .iter()
                .any(|w| rest.starts_with(w));
            if starts_with_article && !is_list && !head.is_empty() && looks_like_proper_noun(&head)
            {
                let app_clean = clean_noun_phrase(appositive_raw);
                if !app_clean.is_empty() {
                    let full_app = &sent[..first_comma + 2 + second_comma];
                    out.entities.push(Entity {
                        name: head.clone(),
                        entity_type: infer_entity_type(&head, None).to_string(),
                        attribution: resolve_span_in_range(
                            chunk,
                            sent_range.clone(),
                            &head,
                            doc_id,
                            base_line,
                        ),
                    });

                    // Split "lead architect of Meridian Labs" into role + org if present.
                    if let Some(of_idx) = app_clean.to_ascii_lowercase().find(" of ") {
                        let role = clean_noun_phrase(&app_clean[..of_idx]);
                        let org = clean_noun_phrase(&app_clean[of_idx + 4..]);
                        if !role.is_empty() {
                            out.entities.push(Entity {
                                name: role.clone(),
                                entity_type: "Concept".to_string(),
                                attribution: resolve_span_in_range(
                                    chunk,
                                    sent_range.clone(),
                                    &role,
                                    doc_id,
                                    base_line,
                                ),
                            });
                            out.relationships.push(Relationship {
                                source: head.clone(),
                                target: role,
                                rel_type: "IS_A".to_string(),
                                attribution: resolve_span_in_range(
                                    chunk,
                                    sent_range.clone(),
                                    full_app,
                                    doc_id,
                                    base_line,
                                ),
                            });
                        }
                        if !org.is_empty() {
                            out.entities.push(Entity {
                                name: org.clone(),
                                entity_type: infer_entity_type(&org, Some("Organization"))
                                    .to_string(),
                                attribution: resolve_span_in_range(
                                    chunk,
                                    sent_range.clone(),
                                    &org,
                                    doc_id,
                                    base_line,
                                ),
                            });
                            out.relationships.push(Relationship {
                                source: head,
                                target: org,
                                rel_type: "PART_OF".to_string(),
                                attribution: resolve_span_in_range(
                                    chunk,
                                    sent_range.clone(),
                                    full_app,
                                    doc_id,
                                    base_line,
                                ),
                            });
                        }
                    } else {
                        out.entities.push(Entity {
                            name: app_clean.clone(),
                            entity_type: "Concept".to_string(),
                            attribution: resolve_span_in_range(
                                chunk,
                                sent_range.clone(),
                                &app_clean,
                                doc_id,
                                base_line,
                            ),
                        });
                        out.relationships.push(Relationship {
                            source: head,
                            target: app_clean,
                            rel_type: "IS_A".to_string(),
                            attribution: resolve_span_in_range(
                                chunk,
                                sent_range.clone(),
                                full_app,
                                doc_id,
                                base_line,
                            ),
                        });
                    }
                }
            }
        }
    }

    // 3. Possessive relations: "Jane Doe's prototype" or "Meridian Labs's Knowledge Mapper"
    if let Some(poss_idx) = sent.find("'s ") {
        let left = clean_noun_phrase(&sent[..poss_idx]);
        let right = clean_noun_phrase(&sent[poss_idx + 3..]);
        let owner = left
            .split_whitespace()
            .rev()
            .take_while(|w| w.chars().next().is_some_and(|c| c.is_ascii_uppercase()))
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect::<Vec<_>>()
            .join(" ");
        let raw_owned = right
            .split_whitespace()
            .take(4)
            .collect::<Vec<_>>()
            .join(" ");
        let owned = truncate_noun_phrase(&raw_owned);
        let clean_owned = clean_noun_phrase(&owned);
        if !owner.is_empty()
            && !clean_owned.is_empty()
            && looks_like_proper_noun(&owner)
            && !is_invalid_entity_fragment(&owner)
            && !is_invalid_entity_fragment(&clean_owned)
        {
            let snippet = format!("{}'s {}", owner, clean_owned);
            out.entities.push(Entity {
                name: owner.clone(),
                entity_type: infer_entity_type(&owner, None).to_string(),
                attribution: resolve_span_in_range(
                    chunk,
                    sent_range.clone(),
                    &owner,
                    doc_id,
                    base_line,
                ),
            });
            out.entities.push(Entity {
                name: clean_owned.clone(),
                entity_type: infer_entity_type(&clean_owned, None).to_string(),
                attribution: resolve_span_in_range(
                    chunk,
                    sent_range.clone(),
                    &clean_owned,
                    doc_id,
                    base_line,
                ),
            });
            out.relationships.push(Relationship {
                source: owner,
                target: clean_owned,
                rel_type: "OWNS".to_string(),
                attribution: resolve_span_in_range(
                    chunk,
                    sent_range.clone(),
                    &snippet,
                    doc_id,
                    base_line,
                ),
            });
        }
    }

    out
}

fn normalize_entity_name(raw: &str) -> String {
    raw.trim_matches(|c: char| {
        c.is_whitespace() || matches!(c, '*' | '-' | '•' | '`' | '#' | '"' | '\'' | ':')
    })
    .split_whitespace()
    .collect::<Vec<_>>()
    .join(" ")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum NoiseProfile {
    Strict,
    Anchored,
}

/// Strips a single inline appositive phrase from a clause subject when the head is a
/// proper noun and the comma-delimited middle opens with a determiner ("the", "a", "an")
/// and closes right before the verb.
///
/// Leaves coordination lists ("Alice, Bob, and Carol") and date/prepositional lead-ins
/// ("In 2019, Jane Doe") untouched.
fn strip_leading_appositive(raw: &str) -> &str {
    let trimmed = raw.trim();
    let Some(without_trailing) = trimmed.strip_suffix(',') else {
        return raw;
    };
    let Some((head_raw, middle_raw)) = without_trailing.split_once(',') else {
        return raw;
    };
    // Ensure there isn't a second comma inside the appositive tail mismatching the clause.
    if middle_raw.contains(',') {
        return raw;
    }
    let head = head_raw.trim();
    let middle = middle_raw.trim();
    if head.is_empty() || middle.is_empty() {
        return raw;
    }
    let head_starts_upper = head.chars().next().is_some_and(|c| c.is_ascii_uppercase());
    let head_has_digit = head.chars().any(|c| c.is_ascii_digit());
    let head_words: Vec<&str> = head.split_whitespace().collect();
    let head_first_lower = head_words[0].to_ascii_lowercase();
    let is_lead_prep = matches!(
        head_first_lower.as_str(),
        "in" | "on"
            | "at"
            | "by"
            | "for"
            | "during"
            | "after"
            | "before"
            | "since"
            | "from"
            | "under"
            | "over"
            | "between"
    );
    if !head_starts_upper || head_has_digit || head_words.len() > 4 || is_lead_prep {
        return raw;
    }
    let middle_lower = middle.to_ascii_lowercase();
    if middle_lower.starts_with("the ")
        || middle_lower.starts_with("a ")
        || middle_lower.starts_with("an ")
    {
        return head;
    }
    raw
}

fn is_noisy_entity(name: &str, profile: NoiseProfile) -> bool {
    let trimmed = name.trim();
    if trimmed.len() < 2 || trimmed.len() > 42 {
        return true;
    }
    let words: Vec<&str> = trimmed.split_whitespace().collect();
    if trimmed
        .chars()
        .all(|c| c.is_ascii_digit() || c == '.' || c == ',')
    {
        return true;
    }
    // Drop PDF TOC/page-number artifacts like "Browser 100" or "score 840"
    if words.len() >= 2
        && words
            .last()
            .is_some_and(|w| w.chars().all(|c| c.is_ascii_digit()))
    {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    // Hard rule: citation/figure junk like "see Fig. 3", "Smith et al., 2019", "p. 12", "pp. 12-14"
    if lower.contains("et al")
        || lower.starts_with("fig.")
        || lower.starts_with("fig ")
        || lower.contains(" fig.")
        || lower.contains(" fig ")
        || lower.starts_with("p. ")
        || lower.starts_with("pp. ")
        || lower.starts_with("see ")
        || lower.starts_with("and ")
        || lower.starts_with("or ")
    {
        return true;
    }
    if has_handling_notice(&lower) {
        return true;
    }
    // Hard rule: Markdown/fragment rules shared with is_invalid_entity_fragment
    if is_invalid_entity_fragment(trimmed) {
        return true;
    }
    // Hard rule: bare pronouns / UI verbs / directions
    if matches!(
        lower.as_str(),
        "you"
            | "we"
            | "they"
            | "it"
            | "this"
            | "that"
            | "these"
            | "those"
            | "other"
            | "add"
            | "use"
            | "see"
            | "view"
            | "show"
            | "edit"
            | "open"
            | "click"
            | "save"
            | "note"
            | "left"
            | "right"
            | "top"
            | "bottom"
            | "none"
    ) {
        return true;
    }
    let starts_lower = trimmed
        .chars()
        .next()
        .is_some_and(|c| c.is_ascii_lowercase());
    // Hard rule: pronoun embedded in a lowercase-starting span like "dragging them into the note"
    if starts_lower
        && words.iter().any(|w| {
            let w_clean = w
                .trim_matches(|c: char| !c.is_ascii_alphabetic())
                .to_ascii_lowercase();
            matches!(
                w_clean.as_str(),
                "them" | "their" | "him" | "her" | "ourselves" | "themselves"
            )
        })
    {
        return true;
    }
    // Soft rules: relaxed only for structurally anchored spans (explicit relation / implied patterns)
    match profile {
        NoiseProfile::Strict => {
            if words.len() > 4 || starts_lower {
                return true;
            }
        }
        NoiseProfile::Anchored => {
            if words.len() > 6 {
                return true;
            }
        }
    }
    false
}

fn push_entity_unique(entities: &mut Vec<Entity>, ent: Entity) {
    if is_invalid_entity_fragment(&ent.name) {
        return;
    }
    if !same_mention(entities, &ent) {
        entities.push(ent);
    }
}

fn push_relationship_unique(relationships: &mut Vec<Relationship>, rel: Relationship) {
    if !relationships.iter().any(|r| {
        r.source.eq_ignore_ascii_case(&rel.source)
            && r.target.eq_ignore_ascii_case(&rel.target)
            && r.rel_type == rel.rel_type
            && r.attribution == rel.attribution
    }) {
        relationships.push(rel);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_extract_sample_sentence_with_exact_spans() {
        let text = "The Knowledge Mapper was conceived by Jane Doe on Nov 1st, and it addresses the limitation of black-box LLMs";
        let data = extract_graph_data_with_doc(text, "doc-1", 1);

        assert!(data.entities.iter().any(|e| e.name == "Knowledge Mapper"));
        assert!(data.entities.iter().any(|e| e.name == "Jane Doe"));
        assert!(data
            .entities
            .iter()
            .any(|e| e.name == "Nov 1st" && e.entity_type == "Date"));
        assert!(data.entities.iter().any(|e| e.name == "black-box LLMs"));

        assert!(data.relationships.iter().any(|r| {
            r.source == "Jane Doe" && r.rel_type == "CONCEIVED" && r.target == "Knowledge Mapper"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "Knowledge Mapper" && r.rel_type == "CONCEIVED_ON" && r.target == "Nov 1st"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "Knowledge Mapper"
                && r.rel_type == "ADDRESSES"
                && r.target == "limitation of black-box LLMs"
        }));

        for ent in &data.entities {
            assert_eq!(ent.attribution.doc_id, "doc-1");
            assert_eq!(
                &text[ent.attribution.start..ent.attribution.end],
                ent.attribution.excerpt
            );
        }
        for rel in &data.relationships {
            assert_eq!(rel.attribution.doc_id, "doc-1");
            assert_eq!(
                &text[rel.attribution.start..rel.attribution.end],
                rel.attribution.excerpt
            );
        }
    }

    #[test]
    fn test_extract_arbitrary_unstructured_prose() {
        let text = "Dr. Alice Chen founded GraphCore Labs in Zurich.\nGraphCore Labs develops a Rust engine for semantic search.";
        let data = extract_graph_data(text, 1);

        assert!(data.relationships.iter().any(|r| {
            r.source == "Dr. Alice Chen" && r.rel_type == "FOUNDED" && r.target == "GraphCore Labs"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "GraphCore Labs" && r.rel_type == "LOCATED_IN" && r.target == "Zurich"
        }));
        assert!(data
            .relationships
            .iter()
            .any(|r| { r.source == "GraphCore Labs" && r.rel_type == "DEVELOPS" }));

        // Line 2 spans must report line == 2.
        let dev_rel = data
            .relationships
            .iter()
            .find(|r| r.rel_type == "DEVELOPS")
            .expect("DEVELOPS relation extracted");
        assert_eq!(dev_rel.attribution.line, 2);
        assert_eq!(
            &text[dev_rel.attribution.start..dev_rel.attribution.end],
            dev_rel.attribution.excerpt
        );
    }

    #[test]
    fn test_extract_implied_relations_and_coreference() {
        let text = "Jane Doe, the lead architect of Meridian Labs, built Knowledge Mapper (a local reasoning engine). She also maintains Meridian Labs's prototype.";
        let report = extract_graph_data_diagnosed(text, "doc-imp", 1);
        let data = &report.graph_data;

        assert!(data.relationships.iter().any(|r| {
            r.source == "Jane Doe" && r.rel_type == "IS_A" && r.target == "lead architect"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "Jane Doe" && r.rel_type == "PART_OF" && r.target == "Meridian Labs"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "Knowledge Mapper"
                && r.rel_type == "IS_A"
                && r.target == "local reasoning engine"
        }));
        assert!(data.relationships.iter().any(|r| {
            r.source == "Meridian Labs" && r.rel_type == "OWNS" && r.target == "prototype"
        }));
        assert!(data
            .relationships
            .iter()
            .any(|r| { r.source == "Jane Doe" && r.rel_type == "MAINTAINS" }));
    }

    #[test]
    fn test_noise_filter_hard_rules_reject_junk_under_both_profiles() {
        for junk in [
            "dragging them into the note",
            "Browser 100",
            "score 840",
            "see Fig. 3",
            "Smith et al., 2019",
        ] {
            assert!(
                is_noisy_entity(junk, NoiseProfile::Strict),
                "expected Strict to reject '{junk}'"
            );
            assert!(
                is_noisy_entity(junk, NoiseProfile::Anchored),
                "expected Anchored to reject '{junk}'"
            );
        }
    }

    #[test]
    fn test_strip_leading_appositive_characterization() {
        assert_eq!(
            strip_leading_appositive("Jane Doe, the lead architect of Meridian Labs, "),
            "Jane Doe"
        );
        assert_eq!(
            strip_leading_appositive("Alice, Bob, and Carol "),
            "Alice, Bob, and Carol "
        );
        assert_eq!(
            strip_leading_appositive("In 2019, Jane Doe "),
            "In 2019, Jane Doe "
        );
    }

    #[test]
    fn test_chunk_text_for_ingestion() {
        let short = "Hello world. This is a short text.";
        let chunks = chunk_text_for_ingestion(short, 1000);
        assert_eq!(chunks.len(), 1);
        assert_eq!(&short[chunks[0].0.clone()], short);

        let para1 = "Section 1: Audio Routing.\n\nTracks route audio to master bus.";
        let para2 = "Section 2: MIDI Automation.\n\nMIDI channels send CC automation to plugins.";
        let combined = format!("{}\n\n{}", para1, para2);
        let chunks2 = chunk_text_for_ingestion(&combined, 40);
        assert!(chunks2.len() >= 2);
    }

    #[test]
    fn test_dehyphenate_and_fragment_rejection() {
        let text =
            "This track uses modula-\ntion on electric pianos. Also attenua- tion is applied.";
        let cleaned = dehyphenate_text(text);
        assert!(cleaned.contains("modulation"));
        assert!(cleaned.contains("attenuation"));

        assert!(is_invalid_entity_fragment("tion"));
        assert!(is_invalid_entity_fragment("ings"));
        assert!(!is_invalid_entity_fragment("Modulation"));
        assert!(!is_invalid_entity_fragment("Ableton Live"));
    }

    #[test]
    fn test_truncate_noun_phrase() {
        assert_eq!(truncate_noun_phrase("warping engine has"), "warping engine");
        assert_eq!(truncate_noun_phrase("interface can be"), "interface");
        assert_eq!(truncate_noun_phrase("Library is now"), "Library");
        assert_eq!(
            truncate_noun_phrase("arsenal of distortion"),
            "arsenal of distortion"
        );
        assert_eq!(truncate_noun_phrase("audio tracks to"), "audio tracks");
        assert_eq!(truncate_noun_phrase("more, even the"), "more");
    }

    #[test]
    fn test_filter_noisy_interrogatives_and_preposition_fragments() {
        assert!(is_invalid_entity_fragment("What's New in Live"));
        assert!(is_invalid_entity_fragment("What is going on?"));
        assert!(is_invalid_entity_fragment(
            "on choosers in their chain lists"
        ));
        assert!(is_invalid_entity_fragment("Ctrl"));
        assert!(is_invalid_entity_fragment("Alt"));
        assert!(is_invalid_entity_fragment("To"));
        assert!(is_invalid_entity_fragment("To access context menu"));
        assert!(is_invalid_entity_fragment("tion approaches zero"));
        assert!(!is_invalid_entity_fragment("Ableton Live"));
        assert!(!is_invalid_entity_fragment("Impulse"));
    }

    #[test]
    fn test_filter_markdown_and_note_fragment_noise() {
        for noise in [
            "Clarify the MCP Path:** Remind",
            "Wall Don't Fight It",
            "Watch Out",
            "Ship Over Collecting Having",
            "already solid",
            "What's Already Strong",
            "losing game of whack-a-mole",
        ] {
            assert!(
                is_invalid_entity_fragment(noise),
                "expected fragment filter to reject '{noise}'"
            );
            assert!(
                is_noisy_entity(noise, NoiseProfile::Anchored),
                "expected Anchored noise filter to reject '{noise}'"
            );
        }
        for valid in [
            "Knowledge Mapper",
            "Meridian Labs",
            "Dr. Alice Chen",
            "black-box LLMs",
        ] {
            assert!(
                !is_invalid_entity_fragment(valid),
                "unexpectedly rejected '{valid}'"
            );
        }
    }
}

fn shift_span(mut span: SourceSpan, base_offset: usize) -> SourceSpan {
    span.start += base_offset;
    span.end += base_offset;
    span
}

/// Extracts graph data from `chunk`, which begins at byte `base_offset` of its source document.
/// Every returned span is document-relative: `document[start..end] == excerpt`.
pub fn extract_graph_data_diagnosed_at(
    chunk: &str,
    doc_id: &str,
    base_line: usize,
    base_offset: usize,
) -> ExtractionReport {
    let mut report = extract_graph_data_diagnosed(chunk, doc_id, base_line);
    for e in report.graph_data.entities.iter_mut() {
        e.attribution = shift_span(e.attribution.clone(), base_offset);
    }
    for r in report.graph_data.relationships.iter_mut() {
        r.attribution = shift_span(r.attribution.clone(), base_offset);
    }
    report
}

/// Shifts every attribution in a finished report by `base_offset` bytes.
pub fn shift_report(mut report: ExtractionReport, base_offset: usize) -> ExtractionReport {
    for e in report.graph_data.entities.iter_mut() {
        e.attribution = shift_span(e.attribution.clone(), base_offset);
    }
    for r in report.graph_data.relationships.iter_mut() {
        r.attribution = shift_span(r.attribution.clone(), base_offset);
    }
    report
}

#[cfg(test)]
mod offset_tests {
    use super::*;

    #[test]
    fn spans_are_document_relative_across_chunks() {
        let para = "Alpha Corp acquired Beta Inc in 2020. Gamma café hired Delta Labs.";
        let doc = std::iter::repeat_n(para, 60)
            .collect::<Vec<_>>()
            .join("\n\n");
        let chunks = chunk_text_for_ingestion(&doc, 300);
        assert!(chunks.len() > 1, "document must split into several chunks");

        let mut checked = 0;
        for (range, base_line) in chunks {
            let offset = range.start;
            let report =
                extract_graph_data_diagnosed_at(&doc[range.clone()], "d1", base_line, offset);
            let spans = report
                .graph_data
                .entities
                .iter()
                .map(|e| &e.attribution)
                .chain(
                    report
                        .graph_data
                        .relationships
                        .iter()
                        .map(|r| &r.attribution),
                );
            for s in spans {
                let slice = &doc.as_bytes()[s.start..s.end];
                assert_eq!(
                    slice,
                    s.excerpt.as_bytes(),
                    "span {}..{} does not match excerpt {:?}",
                    s.start,
                    s.end,
                    s.excerpt
                );
                checked += 1;
            }
        }
        assert!(checked > 0, "expected at least one attribution to check");
    }

    #[test]
    fn oversized_paragraph_splits_by_sentences_with_valid_spans() {
        let sent = "Alpha Corp acquired Beta Inc in 2020. ";
        let big_para = std::iter::repeat_n(sent, 30).collect::<String>();
        let doc = format!("Intro paragraph.\n\n{}\n\nClosing paragraph.", big_para);
        let chunks = chunk_text_for_ingestion(&doc, 300);
        assert!(
            chunks.len() >= 3,
            "oversized paragraph must split into multiple sentence chunks, got {}",
            chunks.len()
        );
        for (range, base_line) in &chunks {
            let report =
                extract_graph_data_diagnosed_at(&doc[range.clone()], "d2", *base_line, range.start);
            for e in &report.graph_data.entities {
                assert_eq!(
                    &doc.as_bytes()[e.attribution.start..e.attribution.end],
                    e.attribution.excerpt.as_bytes()
                );
            }
        }
    }

    #[test]
    fn test_entity_type_precision() {
        assert_eq!(infer_entity_type("Acme AG", Some("Person")), "Organization");
        assert_eq!(infer_entity_type("Schönhauser Allee", None), "Location");
        assert_eq!(infer_entity_type("Berlin Germany", None), "Location");
        assert_eq!(infer_entity_type("Port 8080", None), "Concept");
        assert_eq!(infer_entity_type("Nov 30, 2026", None), "Date");
        assert_eq!(infer_entity_type("Group Tracks", None), "Technology");
        assert_eq!(infer_entity_type("MIDI Port", None), "Technology");
        assert_eq!(infer_entity_type("Studio Mode", None), "Concept");
        assert_eq!(
            infer_entity_type("Ableton Cloud", Some("Location")),
            "Technology"
        );

        let sample = "Widget 12 was published by Acme AG. Acme AG is headquartered in Berlin.";
        let rep = extract_graph_data_diagnosed_at(sample, "d-daw", 1, 0);
        assert!(rep
            .graph_data
            .entities
            .iter()
            .any(|e| e.name == "Acme AG" && e.entity_type == "Organization"));
        assert!(rep
            .graph_data
            .entities
            .iter()
            .any(|e| e.name == "Berlin" && e.entity_type == "Location"));
    }
}

#[cfg(test)]
mod model_output_tests {
    use super::*;

    #[test]
    fn a_programming_language_is_not_a_place() {
        let text = "Northwind Labs builds the Harbor engine in C++.";
        let report = extract_graph_data_diagnosed(text, "d", 1);
        let links: Vec<_> = report
            .graph_data
            .relationships
            .iter()
            .map(|r| format!("{} {} {}", r.source, r.rel_type, r.target))
            .collect();
        assert!(
            links.contains(&"Harbor engine WRITTEN_IN C++".to_string()),
            "{links:?}"
        );
    }

    #[test]
    fn names_missing_from_the_text_are_dropped() {
        let parsed = serde_json::json!({
            "entities": [{"name": "Alice"}, {"name": "Mallory"}],
            "relationships": [{"source": "Alice", "target": "Mallory", "type": "knows"}]
        });
        let report = parse_structured_json_to_report(parsed, "alice wrote this.", "d", 1).unwrap();
        assert_eq!(report.graph_data.entities.len(), 1);
        assert!(report.graph_data.relationships.is_empty());
        assert!(mentioned("moved to New\nYork", "New York"));
    }

    #[test]
    fn a_model_relation_cites_the_sentence_that_states_it() {
        let text = "Alice Johnson likes tea.\nIn the spring of last year Bob Smith finally met Alice\nJohnson of Acme Corp.\nCarol Jones left.";
        let parsed = serde_json::json!({
            "entities": [{"name": "Alice Johnson"}, {"name": "Acme Corp"}, {"name": "Carol Jones"}],
            "relationships": [
                {"source": "Alice Johnson", "target": "Acme Corp", "type": "works at"},
                {"source": "Carol Jones", "target": "Acme Corp", "type": "works at"}
            ]
        });
        let report = parse_structured_json_to_report(parsed, text, "d", 1).unwrap();
        let rels = &report.graph_data.relationships;
        assert_eq!(rels.len(), 1, "{rels:?}");
        assert_eq!(rels[0].attribution.line, 2);
        assert!(rels[0].attribution.excerpt.contains("Acme Corp"));
        assert!(report.warnings[0].contains("1 "), "{:?}", report.warnings);
    }

    #[test]
    fn a_model_name_inside_another_word_is_not_a_mention() {
        assert!(!mentioned("The party started.", "Art"));
        assert!(mentioned("Art\nDale started.", "Art Dale"));
    }
}
