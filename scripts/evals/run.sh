#!/bin/bash
# Run from the repo root with mise exec -- scripts/evals/run.sh /path/to/model.gguf
set -euo pipefail
if [[ "${1:-}" == "--smoke" ]]; then
  for arg in "$@"; do
    if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
      exec python3 -B scripts/evals/smoke.py --help
    fi
  done
fi
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec scripts/with-build.sh scripts/evals/run.sh "$@"
fi
if [[ "${1:-}" == "--smoke" ]]; then
  cargo build --locked --release --lib --features eval-host
else
  cargo build --locked --release --lib
fi
mkdir -p dist
xcrun swiftc -O -import-objc-header Sources/Hancho/HanchoBridge.h \
  scripts/evals/host.swift "$CARGO_TARGET_DIR/release/libhancho.a" \
  -lc++ -framework Accelerate -framework MetalKit -framework Metal \
  -framework Security -framework SystemConfiguration -o dist/eval-host
xcrun swiftc -O scripts/memory.swift -o dist/eval-memory
if [[ "${1:-}" == "--smoke" ]]; then
  shift
  for arg in "$@"; do
    if [[ "$arg" == "--remote" || "$arg" == --remote=* ]]; then
      scripts/evals/build-remote.sh
      break
    fi
  done
  exec python3 -B scripts/evals/smoke.py "$@"
fi
exec python3 -B scripts/evals/compare.py "$@"
