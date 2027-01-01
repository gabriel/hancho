#!/bin/bash
set -euo pipefail
mkdir -p dist
target="${CARGO_TARGET_DIR:-$PWD/dist/eval-build}"
cargo build --locked --release --manifest-path scripts/evals/Cargo.toml --target-dir "$target"
cp "$target/release/eval-remote" "dist/eval-remote.$$"
mv -f "dist/eval-remote.$$" dist/eval-remote
