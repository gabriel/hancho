#!/bin/bash
# Opt-in native integration test. No app launch, Keychain or user data.
set -euo pipefail
cd -P "$(dirname "$0")/../.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
if [[ -z "${HANCHO_SDK_DIR:-}" ]]; then
  export HANCHO_SDK_DIR="$temp"
  python3 -m venv "$temp/.venv"
  "$temp/.venv/bin/python" -m pip install --quiet openai==3.76.1 ollama==0.6.5
  npm install --prefix "$temp" --no-fund --no-audit --ignore-scripts openai@7.82.1 ollama@0.6.4
fi
export HANCHO_TEST_DIR="$temp"
if [[ $# == 0 ]]; then
  export HANCHO_TEST_GGUF="$temp/fixture.gguf"
  export HANCHO_TEST_TOOL_FIXTURE=1
  cat Tests/HanchoTests/TinyModel.swift > "$temp/fixture.swift"
  echo 'try TinyModel.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), contextLength: 4096, toolCalling: true)' >> "$temp/fixture.swift"
  xcrun swift "$temp/fixture.swift" "$HANCHO_TEST_GGUF"
else
  export HANCHO_TEST_GGUF="$1"
fi
cp Tests/Clients/clients.mjs "$temp/clients.mjs"
if [[ "$HANCHO_SDK_DIR" != "$temp" ]]; then ln -s "$HANCHO_SDK_DIR/node_modules" "$temp/node_modules"; fi
export HANCHO_TEST_OPENAI="$(openssl rand -hex 32)"
export HANCHO_TEST_OLLAMA="$(openssl rand -hex 32)"
scripts/with-build.sh cargo test --locked api::tests::official_clients -- --ignored --nocapture
