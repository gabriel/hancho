#!/bin/bash
# App-specific checks run on both the Mac mini and GitHub-hosted macOS.
set -euo pipefail
cd -P "$(dirname "$0")/.."

select_xcode() {
  for xcode in "$(xcode-select -p)" /Applications/Xcode*.app/Contents/Developer; do
    export DEVELOPER_DIR="$xcode"
    if xcrun swift --version | grep -Eq 'Swift version (6\.([3-9]|[1-9][0-9]+)|[7-9]\.|[1-9][0-9]+\.)'; then
      xcodebuild -version
      if [[ -n "${GITHUB_ENV:-}" ]]; then echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"; fi
      return 0
    fi
  done
  echo "Swift 6.3 or later is required" >&2
  exit 1
}

select_xcode
xcodegen generate
mise setup
git diff --exit-code -- Hancho.xcodeproj Resources/Info.plist Cargo.lock
mise check
mise test-release

mise build
app=dist/Hancho.app
codesign --verify --deep --strict "$app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = dev.fritz.Hancho.debug
checkout=$(printf '%s' "$PWD" | shasum -a 256 | cut -c 1-8)
test "$(plutil -extract HanchoDataIdentifier raw "$app/Contents/Info.plist")" = "dev.fritz.Hancho.debug.$checkout"
test "$(ls -1 "$app/Contents/MacOS")" = Hancho
helper="$app/Contents/Helpers/hancho-memory"
cli="$app/Contents/Helpers/hancho"
minimum=$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")
codesign --verify --strict "$cli"
test "$(xcrun vtool -show-build "$cli" | awk '$1 == "minos" { print $2 }')" = "$minimum"
"$cli" --version
codesign --verify --strict "$helper"
test "$(xcrun vtool -show-build "$helper" | awk '$1 == "minos" { print $2 }')" = "$minimum"
"$helper" --help
if [[ "${MACOS_RELEASE_RUNNER:-}" == self-hosted ]]; then
  scripts/with-build.sh python3 -B Tests/Clients/cli.py "$cli"
  "$helper" --json | python3 -c '
import json, sys
row = json.load(sys.stdin)
assert 0 <= row["freeAndCached"] <= row["available"] <= row["total"]
assert row["freeAndCached"] + row["pageable"] == row["available"]
'
fi
test ! -d "$app/Contents/PlugIns"
grep -q '^llama.cpp ' "$app/Contents/Resources/Libraries.txt"
grep -q '^fritz ' "$app/Contents/Resources/Libraries.txt"
test -f "$app/Contents/Resources/Licenses/swift-component-catalog.txt"
test -f "$app/Contents/Resources/Licenses/Bonsplit.txt"
test -f "$app/Contents/Resources/Licenses/Epoch-AI.txt"
test -f "$app/Contents/Resources/Licenses/Kingy-AI.txt"
test -f "$app/Contents/Resources/Licenses/model-catalog.txt"
test -f "$app/Contents/Resources/Licenses/Nuvec.txt"
# The offline chat selection comes from Rust. Live SQLite updates also need
# the shared projection queries and field allowlist in the Swift bundle.
for resource in v1.sql native.sql chat-fields.json catalog-key.bin; do
  test -n "$(find "$app" -name "$resource" -print -quit)"
done
test -z "$(find "$app" \( -name ModelCatalog.json -o -name catalog-v2.sqlite \) -print -quit)"
test -x "$app/Contents/Frameworks/Sparkle.framework/Sparkle"
if plutil -extract SUFeedURL raw "$app/Contents/Info.plist"; then
  echo "Development builds must not check the production update feed." >&2
  exit 1
fi
nm -gU "$app/Contents/MacOS/Hancho" > dist/exported-symbols.txt
grep -q ' _hancho_request$' dist/exported-symbols.txt

mise build-tests
if [[ "${MACOS_RELEASE_RUNNER:-}" == self-hosted ]]; then
  scripts/with-build.sh cargo test --locked
  scripts/with-build.sh cargo test --locked --lib --features eval-host
fi
