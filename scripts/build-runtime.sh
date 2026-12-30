#!/bin/bash
# Xcode also invokes this script directly when building the checked-in scheme.
set -euo pipefail
cd -P "$SRCROOT"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/build-runtime.sh
fi

profile=debug
args=(build --locked --lib)
# Stage the command with the unsigned app so SwiftDepot also caches and
# verifies it. Test hosts signed directly by Xcode only need the library.
if [[ "${CODE_SIGNING_ALLOWED:-}" == NO ]]; then args+=(--bin hancho); fi
if [[ "$CONFIGURATION" == Release ]]; then
  profile=release
  args+=(--release)
fi
# Use rustup's library search paths even in Xcode's build environment.
rustc="$(mise exec -- rustup which rustc)"
toolchain="$(mise exec -- printenv RUSTUP_TOOLCHAIN)"
runtime_env=(RUSTC="$rustc")
# Set the beta checkout after mise injects the normal pinned archive.
if [[ -n "${HANCHO_BETA_LIBRARIES:-}" ]]; then
  runtime_env+=(FRITZ_LLAMA_SOURCE="$HANCHO_BETA_LIBRARIES/llama.cpp")
fi
mise exec -- env "${runtime_env[@]}" rustup run "$toolchain" cargo "${args[@]}"
mkdir -p "$DERIVED_FILE_DIR"
if ! cmp -s "$CARGO_TARGET_DIR/$profile/libhancho.a" "$DERIVED_FILE_DIR/libhancho.a"; then
  cp "$CARGO_TARGET_DIR/$profile/libhancho.a" "$DERIVED_FILE_DIR/libhancho.a"
fi
if [[ "${CODE_SIGNING_ALLOWED:-}" == NO ]]; then
  helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$helpers"
  install -m 755 "$CARGO_TARGET_DIR/$profile/hancho" "$helpers/hancho"
fi
