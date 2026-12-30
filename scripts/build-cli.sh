#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/build-cli.sh
fi

profile="${CONFIGURATION:-debug}"
args=(build --locked --bin hancho)
case "$profile" in
  debug) ;;
  release) args+=(--release) ;;
  *) echo "CONFIGURATION must be debug or release" >&2; exit 1 ;;
esac
cargo "${args[@]}"
mkdir -p dist
install -m 755 "$CARGO_TARGET_DIR/$profile/hancho" dist/hancho
xcrun swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx$MACOSX_DEPLOYMENT_TARGET" \
  scripts/memory.swift -o dist/hancho-memory
echo "Built dist/hancho and dist/hancho-memory"
