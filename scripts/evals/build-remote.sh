#!/bin/bash
set -euo pipefail
mkdir -p dist
rustc --edition=2024 -O scripts/evals/remote.rs -o dist/eval-remote
