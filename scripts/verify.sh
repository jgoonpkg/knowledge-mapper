#!/usr/bin/env bash
# Builds, lints and tests everything. Pass --package to also assemble the .app
# (a full release build that replaces target/release/CognitiveMediator.app).
set -euo pipefail

package=0
for arg in "$@"; do
    case "$arg" in
        --package) package=1 ;;
        *) echo "usage: $0 [--package]" >&2; exit 2 ;;
    esac
done

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Quiet when passing; prints the whole output of the step that fails.
quiet() {
    local out
    out=$("$@" 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
}

quiet cargo clippy --quiet --message-format=short --all-targets -- -D warnings
quiet swiftlint lint --quiet --no-cache --strict --config packages/CognitiveMediatorApp/.swiftlint.yml \
    packages/CognitiveMediatorApp/Sources packages/CognitiveMediatorApp/Tests
quiet cargo test --quiet
# The Swift targets link the release library, which cargo test does not build.
quiet cargo build --quiet --release --lib
quiet swift test --package-path packages/CognitiveMediatorCore
quiet swift test --package-path packages/CognitiveMediatorApp

if [[ $package -eq 1 ]]; then
    echo "==> package app"
    bash scripts/package_swiftui_app.sh
fi

