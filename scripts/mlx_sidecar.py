#!/usr/bin/env python3
"""
Cognitive Mediator — Persistent MLX Sidecar
Loads the model ONCE and keeps it hot in Unified Memory for the app session.
Listens on a Unix domain socket; each request is a newline-delimited JSON line.

Request format:  {"text": "...", "doc_id": "...", "base_line": 1}
Response format: {"entities": [...], "relationships": [...]}   or {"error": "..."}

Startup signals (written to stdout, read by Rust before connecting):
  SIDECAR_LOADING\n   — model loading has started
  SIDECAR_READY\n     — model is loaded, socket is accepting connections
  SIDECAR_ERROR:<msg>\n — fatal startup failure
"""

import sys
import os
import json
import socket
import threading
import argparse
import signal
import time
from pathlib import Path

IDLE_TIMEOUT_SECONDS = 1800  # auto-exit after 30 min of inactivity


def resolve_model_path(path_str: str) -> str:
    p = Path(path_str).expanduser().resolve()
    if p.is_file():
        return str(p.parent)
    return str(p)


def build_prompt(text: str) -> str:
    return (
        "You are a knowledge graph extractor. Extract entities and relationships from the provided text.\n"
        "Return ONLY a valid JSON object matching this schema, with no markdown code blocks and no surrounding commentary:\n"
        "{\n"
        '  "entities": [{"name": "string", "type": "Person|Organization|Technology|Location|Date|Concept|Artifact"}],\n'
        '  "relationships": [{"source": "string", "target": "string", "type": "string"}]\n'
        "}\n\n"
        f"Input text:\n{text}\n\n"
        "JSON output:"
    )


def clean_and_parse(response: str) -> dict:
    cleaned = response.strip()
    if cleaned.startswith("```json"):
        cleaned = cleaned[7:]
    elif cleaned.startswith("```"):
        cleaned = cleaned[3:]
    if cleaned.endswith("```"):
        cleaned = cleaned[:-3]
    cleaned = cleaned.strip()
    return json.loads(cleaned)


class SidecarServer:
    def __init__(self, model, tokenizer, socket_path: str):
        self.model = model
        self.tokenizer = tokenizer
        self.socket_path = socket_path
        self.last_request_time = time.time()
        self._lock = threading.Lock()

    def handle_client(self, conn: socket.socket):
        with conn:
            try:
                # Read until newline
                data = b""
                while b"\n" not in data:
                    chunk = conn.recv(65536)
                    if not chunk:
                        return
                    data += chunk

                req = json.loads(data.strip())
                text = req.get("text", "").strip()

                if not text:
                    conn.sendall((json.dumps({"entities": [], "relationships": []}) + "\n").encode())
                    return

                from mlx_lm import generate

                prompt = build_prompt(text)
                with self._lock:
                    self.last_request_time = time.time()
                    response = generate(
                        self.model,
                        self.tokenizer,
                        prompt=prompt,
                        max_tokens=1200,
                        verbose=False,
                    )
                    self.last_request_time = time.time()

                try:
                    parsed = clean_and_parse(response)
                    result = {
                        "entities": parsed.get("entities", []),
                        "relationships": parsed.get("relationships", []),
                    }
                except Exception as parse_err:
                    result = {"error": f"JSON parse failed: {parse_err}", "raw": response[:500]}

                conn.sendall((json.dumps(result) + "\n").encode())

            except Exception as e:
                try:
                    conn.sendall((json.dumps({"error": str(e)}) + "\n").encode())
                except Exception:
                    pass

    def run(self):
        # Clean up stale socket
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)

        os.makedirs(os.path.dirname(self.socket_path), exist_ok=True)

        server_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server_sock.bind(self.socket_path)
        server_sock.listen(8)
        server_sock.settimeout(10.0)  # check idle every 10s

        # Signal Rust that we're ready
        print("SIDECAR_READY", flush=True)

        while True:
            try:
                conn, _ = server_sock.accept()
                t = threading.Thread(target=self.handle_client, args=(conn,), daemon=True)
                t.start()
            except socket.timeout:
                # Check idle timeout
                if time.time() - self.last_request_time > IDLE_TIMEOUT_SECONDS:
                    print("SIDECAR_IDLE_EXIT", flush=True)
                    break
            except OSError:
                break

        server_sock.close()
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)


def main():
    parser = argparse.ArgumentParser(description="Cognitive Mediator MLX Persistent Sidecar")
    parser.add_argument("--model", required=True, help="Path to MLX model directory")
    parser.add_argument("--socket", required=True, help="Unix socket path to listen on")
    args = parser.parse_args()

    # Suppress MLX verbose output to stderr during load
    resolved = resolve_model_path(args.model)

    print("SIDECAR_LOADING", flush=True)

    try:
        from mlx_lm import load

        model, tokenizer = load(resolved)
    except Exception as e:
        print(f"SIDECAR_ERROR:{e}", flush=True)
        sys.exit(1)

    # Graceful shutdown on SIGTERM/SIGINT
    def _shutdown(sig, frame):
        if os.path.exists(args.socket):
            os.unlink(args.socket)
        sys.exit(0)

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    server = SidecarServer(model, tokenizer, args.socket)
    server.run()


if __name__ == "__main__":
    main()
