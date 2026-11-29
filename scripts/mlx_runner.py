#!/usr/bin/env python3
"""
Apple Silicon Native MLX Extraction Runner for CognitiveMediator.
Uses Apple's MLX framework and Metal GPU execution units for maximum performance.
"""

import sys
import os
import json
import argparse
from pathlib import Path

def resolve_model_path(path_str: str) -> str:
    p = Path(path_str).expanduser().resolve()
    if p.is_file():
        # If user dropped a specific file (e.g. model.safetensors), use its parent directory
        return str(p.parent)
    return str(p)

def run_test(model_path: str):
    try:
        from mlx_lm import load
        resolved = resolve_model_path(model_path)
        print(f"STATUS: Loading MLX model from {resolved}...", file=sys.stderr)
        model, tokenizer = load(resolved)
        print("OK: Model and tokenizer loaded successfully onto Apple Silicon Metal GPU.")
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)

def run_extraction(model_path: str):
    resolved = resolve_model_path(model_path)
    
    # Read text chunk from stdin
    input_text = sys.stdin.read().strip()
    if not input_text:
        print(json.dumps({"entities": [], "relationships": []}))
        return

    try:
        from mlx_lm import load, generate
        model, tokenizer = load(resolved)

        prompt = (
            "You are a knowledge graph extractor. Extract entities and relationships from the provided text.\n"
            "Return ONLY a valid JSON object matching this schema, with no markdown code blocks and no surrounding commentary:\n"
            "{\n"
            '  "entities": [{"name": "string", "type": "Person|Organization|Technology|Location|Date|Concept|Artifact"}],\n'
            '  "relationships": [{"source": "string", "target": "string", "type": "string"}]\n'
            "}\n\n"
            f"Input text:\n{input_text}\n\n"
            "JSON output:"
        )

        response = generate(
            model,
            tokenizer,
            prompt=prompt,
            max_tokens=1200,
            verbose=False,
        )

        # Clean response if wrapped in markdown
        cleaned = response.strip()
        if cleaned.startswith("```json"):
            cleaned = cleaned[7:]
        elif cleaned.startswith("```"):
            cleaned = cleaned[3:]
        if cleaned.endswith("```"):
            cleaned = cleaned[:-3]
        cleaned = cleaned.strip()

        # Parse to guarantee valid JSON structure
        parsed = json.loads(cleaned)
        print(json.dumps(parsed))
    except Exception as e:
        print(f"ERROR: MLX extraction failed: {e}", file=sys.stderr)
        sys.exit(2)

def main():
    parser = argparse.ArgumentParser(description="CognitiveMediator MLX Metal Runner")
    parser.add_argument("--model", required=True, help="Path to model directory or safetensors")
    parser.add_argument("--test", action="store_true", help="Test if model can be loaded")
    args = parser.parse_args()

    if args.test:
        run_test(args.model)
    else:
        run_extraction(args.model)

if __name__ == "__main__":
    main()
