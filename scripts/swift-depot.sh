#!/bin/bash
# Bootstrap once per tool source and compiler, even across fresh worktrees.
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/swift-depot.sh "$@"
fi

mkdir -p -m 700 "$HANCHO_DEPOT_CACHE"
tool=tools/swift-depot
key="$({ rustc -Vv && shasum -a 256 "$tool"/Cargo.{toml,lock} "$tool"/src/*.rs; } | shasum -a 256 | cut -d' ' -f1)"
bin="$HANCHO_DEPOT_CACHE/bin/$key"
if [[ ! -x "$bin" ]]; then
  cargo build --quiet --locked --manifest-path "$tool/Cargo.toml"
  mkdir -p "$HANCHO_DEPOT_CACHE/bin"
  tmp="$(mktemp "$bin.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  install -m 700 "$CARGO_TARGET_DIR/debug/swift-depot" "$tmp"
  mv -f "$tmp" "$bin"
fi
exec "$bin" --cache "$HANCHO_DEPOT_CACHE" "$@"
