#!/bin/bash
set -euo pipefail
revision="$(awk '/^    revision: / { print $2 }' project.yml)"
if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]] ||
   ! grep -Fq "rev = \"$revision\"" Cargo.toml ||
   ! grep -Fq "revision = $revision;" Hancho.xcodeproj/project.pbxproj; then
  echo "Pin Fritz's Swift and Rust libraries to the same commit and regenerate Hancho.xcodeproj." >&2
  exit 1
fi
cargo fmt --all --check
cargo clippy --locked --all-targets -- -D warnings
