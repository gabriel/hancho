#!/bin/bash
set -euo pipefail
python3 scripts/check-pins.py
xcrun swiftc -swift-version 6 -typecheck scripts/memory.swift
if [[ "$(cargo tree --locked -p model-catalog --depth 0 --prefix none --format '{f}')" != chat ]]; then
  echo "Hancho must link only the chat feature of model-catalog." >&2
  exit 1
fi
cargo fmt --all --check
rustfmt --edition 2024 --check scripts/evals/remote.rs
cargo clippy --locked --all-targets -- -D warnings
