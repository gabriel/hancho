#!/bin/bash
# Keep the Xcode and native artifacts for a checkout under one lock.
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HANCHO_BUILD_ACTIVE:-}" == "$PWD" ]]; then exec "$@"; fi
root="${HANCHO_BUILD_ROOT:-${BUILDS_ROOT:-$HOME/Builds}/Machine/Hancho}"
key="$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16)"
build="$root/worktrees/$key"
mkdir -p "$build"
touch "$build/.active"
export HANCHO_SWIFTDEPOT_CACHE="${HANCHO_SWIFTDEPOT_CACHE:-$root/swiftdepot}"
export HANCHO_BUILD_ACTIVE="$PWD"
export HANCHO_DERIVED_DATA="$build/DerivedData"
export CARGO_TARGET_DIR="$build/Cargo"
export MACOSX_DEPLOYMENT_TARGET=15.0
exec /usr/bin/lockf -k "$build/build.lock" "$@"
