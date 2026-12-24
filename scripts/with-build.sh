#!/bin/bash
# Keep the Xcode and native artifacts for a checkout under one lock.
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HONDO_BUILD_ACTIVE:-}" == "$PWD" ]]; then exec "$@"; fi
root="${HONDO_BUILD_ROOT:-${BUILDS_ROOT:-$HOME/Builds}/Machine/Hondo}"
key="$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16)"
build="$root/worktrees/$key"
mkdir -p "$build"
touch "$build/.active"
export HONDO_BUILD_ACTIVE="$PWD"
export HONDO_DERIVED_DATA="$build/DerivedData"
export CARGO_TARGET_DIR="$build/Cargo"
export MACOSX_DEPLOYMENT_TARGET=15.0
exec /usr/bin/lockf -k "$build/build.lock" "$@"
