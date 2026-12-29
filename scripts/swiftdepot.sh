#!/bin/bash
# Bootstrap once per tool source and compiler, even across fresh worktrees.
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/swiftdepot.sh "$@"
fi

mkdir -p -m 700 "$HANCHO_SWIFTDEPOT_CACHE"
tool=tools/swiftdepot
key="$({ rustc -Vv && shasum -a 256 "$tool"/Cargo.{toml,lock} "$tool"/src/*.rs; } | shasum -a 256 | cut -d' ' -f1)"
bin="$HANCHO_SWIFTDEPOT_CACHE/bin/$key/swiftdepot"
if [[ ! -x "$bin" ]]; then
  cargo build --quiet --locked --manifest-path "$tool/Cargo.toml"
  mkdir -p "${bin%/*}"
  tmp="$(mktemp "$bin.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  install -m 700 "$CARGO_TARGET_DIR/debug/swiftdepot" "$tmp"
  mv -f "$tmp" "$bin"
fi
exec "$bin" --cache "$HANCHO_SWIFTDEPOT_CACHE" "$@"
