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

echo "==> cargo test"
cargo test

echo "==> cargo clippy"
cargo clippy --all-targets

# The Swift targets link the release library, which cargo test does not build.
echo "==> cargo build --release --lib"
cargo build --release --lib

echo "==> swift test"
swift test --package-path packages/CognitiveMediatorApp

if [[ $package -eq 1 ]]; then
    echo "==> package app"
    bash scripts/package_swiftui_app.sh
fi

echo "==> All checks passed."
