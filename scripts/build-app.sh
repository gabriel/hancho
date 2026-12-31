#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HANCHO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/build-app.sh "$@"
fi

app="$PWD/dist/Hancho.app"
tool="$MACOS_RELEASE_ROOT/macos-release"
profile() {
  if [[ "${HANCHO_BUILD_PROFILE:-}" == 1 ]]; then echo "hancho-profile $1" >&2; fi
}
profile prepare
bundle_id=dev.fritz.Hancho
case "${CONFIGURATION:-debug}" in
  debug) config=Debug ;;
  release) config=Release ;;
  *) echo "CONFIGURATION must be debug or release" >&2; exit 1 ;;
esac
# Even an optimized test host must never take the installed app's identity.
if [[ "$config" == Debug || "${1:-}" == --test || "${1:-}" == --build-tests || "${1:-}" == --test-built ]]; then
  bundle_id+=.debug
fi

if [[ "${1:-}" == --quit ]]; then
  if [[ "$config" == Release ]]; then exec "$tool" debug-app quit-release; fi
  exec "$tool" debug-app quit
fi

# Setup, app builds and test hosts must select the same package directory.
default_manager=xcode
if [[ "$config" == Debug ]]; then default_manager=swiftdepot; fi
manager="${HANCHO_SWIFT_PM:-$default_manager}"
# Updates, beta dependencies and distribution always use native resolution.
if [[ -n "${HANCHO_BETA_LIBRARIES:-}" || "${1:-}" == --resolve || "${1:-}" == --distribution ]]; then
  manager=xcode
fi
case "$manager" in
  xcode) ;;
  swiftdepot) export HANCHO_DERIVED_DATA="$HANCHO_DERIVED_DATA-swiftdepot" ;;
  *) echo "HANCHO_SWIFT_PM must be xcode or swiftdepot" >&2; exit 1 ;;
esac

xcode=(xcodebuild -project Hancho.xcodeproj -scheme Hancho -configuration "$config"
       -derivedDataPath "$HANCHO_DERIVED_DATA" -destination "platform=macOS,arch=$(uname -m)")
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then xcode+=(-packageAuthorizationProvider netrc); fi
if [[ "${1:-}" == --resolve ]]; then
  # Keep unrelated package versions locked when updating Fritz and its catalog.
  cargo fetch
  exec "${xcode[@]}" -resolvePackageDependencies
fi
if [[ -n "${HANCHO_BETA_LIBRARIES:-}" ]]; then
  xcode+=(HANCHO_BETA_LIBRARIES="$HANCHO_BETA_LIBRARIES")
fi
xcode+=(-onlyUsePackageVersionsFromResolvedFile HANCHO_BUILD_ACTIVE="$PWD"
        CARGO_TARGET_DIR="$CARGO_TARGET_DIR" HANCHO_BUNDLE_ID="$bundle_id" ONLY_ACTIVE_ARCH=YES)

if [[ "${1:-}" == --setup ]]; then cargo fetch --locked; fi
if [[ "$manager" == swiftdepot ]]; then
  profile restore
  HANCHO_SOURCE_PACKAGES="$(python3 -B scripts/swiftdepot_restore.py)"
  xcode+=(-clonedSourcePackagesDirPath "$HANCHO_SOURCE_PACKAGES" -skipPackageUpdates
          COMPILATION_CACHE_ENABLE_CACHING=YES
          COMPILATION_CACHE_CAS_PATH="$HANCHO_SWIFTDEPOT_CACHE/CompilationCache.noindex")
  if [[ "${1:-}" == --setup ]]; then exit 0; fi
else
  HANCHO_SOURCE_PACKAGES="$HANCHO_DERIVED_DATA/SourcePackages"
  if [[ "${1:-}" == --setup ]]; then exec "${xcode[@]}" -resolvePackageDependencies; fi
fi
export HANCHO_SOURCE_PACKAGES
product="$HANCHO_DERIVED_DATA/Build/Products/$config/Hancho.app"
report=(python3 -B scripts/libraries.py)

case "${1:-}" in
  --build-tests|--test|--test-built)
    if [[ "$1" == --test ]]; then
      python3 -B -m unittest discover -s scripts -p 'test_*.py'
      cargo test --locked
    fi
    identity="$("$tool" debug-identity)"
    products="$HANCHO_DERIVED_DATA/Build/TestProducts"
    xcode+=(OBJROOT="$HANCHO_DERIVED_DATA/Build/TestIntermediates.noindex"
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" -parallel-testing-enabled NO)
    if [[ "$1" != --test-built ]]; then
      "${xcode[@]}" SYMROOT="$products" build-for-testing
    fi
    host="$products/$config/Hancho.app"
    test -d "$host/Contents/PlugIns/HanchoTests.xctest"
    codesign --verify --deep --strict "$host"
    if [[ "$1" == --test-built ]]; then
      [[ "${GITHUB_ACTIONS:-}" == true && "$(id -un)" == runner-ci ]] || {
        echo "Use mise test for the Mac mini or mise test-local for a local run." >&2
        exit 1
      }
      "$tool" debug-app smoke --ready-file '{data_id}-chat.sqlite'
    fi
    if [[ "$1" == --build-tests ]]; then
      python3 -B scripts/libraries.py
    else
      debug_app="$("$tool" debug-app path)"
      if [[ "$1" == --test-built ]]; then
        # Bound a hung test and Xcode's own teardown inside the staging
        # helper so it can swap the Debug app back before releasing the GUI.
        xcode=(/usr/bin/timeout -v -k 30s 5m "${xcode[@]}"
               -test-timeouts-enabled YES -default-test-execution-time-allowance 120)
      fi
      "$tool" debug-app test "$host" "${xcode[@]}" \
        CONFIGURATION_BUILD_DIR="${debug_app%/*}" test-without-building
    fi
    exit ;;
  ""|--open|--distribution)
    xcode+=(-quiet CODE_SIGNING_ALLOWED=NO build)
    if [[ "$manager" == swiftdepot && "$config" == Debug && "${HANCHO_SWIFTDEPOT_BUILD:-}" != xcode ]]; then
      profile swiftdepot
      product="$(python3 -B scripts/swiftdepot_build.py "${xcode[@]}")"
      report+=(--swiftdepot-debug)
    else
      profile xcode
      "${xcode[@]}"
    fi ;;
  *) echo "Unknown option: $1" >&2; exit 1 ;;
esac

profile stage
test -x "$product/Contents/MacOS/Hancho"
test ! -d "$product/Contents/PlugIns"
if [[ "${1:-}" == --open && "$config" == Release ]]; then
  "$tool" debug-app quit-release
fi
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/stage.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$product" "$stage/Hancho.app"
licenses="$stage/Hancho.app/Contents/Resources/Licenses"
packages="$HANCHO_SOURCE_PACKAGES/checkouts"
mkdir -p "$licenses"
cp LICENSE "$licenses/AGPL-3.0.txt"
cp Resources/Nuvec.txt "$licenses/"
shared="${HANCHO_BETA_LIBRARIES:-$packages}"
cp "$shared/swift-component-catalog/Packages/Bonsplit/LICENSE" "$licenses/Bonsplit.txt"
cp "$packages/model-catalog/Epoch-AI.txt" "$licenses/"
cp "$packages/model-catalog/Kingy-AI.txt" "$licenses/"
cp "$shared/fritz"/resources/licenses/llama.cpp-*.txt "$licenses/"
cp "$shared/swift-component-catalog/LICENSE" "$licenses/swift-component-catalog.txt"
for package in model-catalog textual swiftui-math swift-concurrency-extras swift-forms-ui swift-settings-ui; do
  cp "$packages/$package/LICENSE" "$licenses/$package.txt"
done
cp "$HANCHO_SOURCE_PACKAGES/artifacts/sparkle/Sparkle/LICENSE" "$licenses/Sparkle.txt"
cp "$packages/textual/LICENSE-3rdparty.csv" "$licenses/"
cp "$packages/swiftui-math/Sources/SwiftUIMath/mathFonts.bundle/LICENSE" "$licenses/math-fonts.txt"

identity="${HANCHO_CODE_SIGN_IDENTITY:--}"
info="$stage/Hancho.app/Contents/Info.plist"
if [[ "$config" == Debug ]]; then
  identity="$("$tool" debug-identity)"
  # Keep existing checkout databases and catalog caches independent of the TCC identity.
  data_id="$("$tool" debug-app data-id)"
  plutil -insert HanchoDataIdentifier -string "$data_id" "$info"
  plutil -replace CFBundleDisplayName -string "Hancho Debug" "$info"
fi
options=(--sign "$identity")
if [[ "$identity" != - ]]; then options+=(--options runtime); fi
if [[ "${1:-}" == --distribution ]]; then
  [[ "$config" == Release && "$identity" == "Developer ID Application: "* ]]
  [[ "$HANCHO_CHANNEL" == beta || "$HANCHO_CHANNEL" == release ]]
  options+=(--timestamp)
  # The keychain may have locked again while Xcode was building.
  if [[ -n "${HANCHO_RELEASE_CREDENTIALS_DIR:-}" ]]; then
    "$tool" keychain unlock "$HANCHO_RELEASE_CREDENTIALS_DIR"
    options+=(--keychain "$HANCHO_RELEASE_CREDENTIALS_DIR/signing.keychain-db")
  elif [[ -n "${HANCHO_SIGNING_KEYCHAIN:-}" ]]; then
    options+=(--keychain "$HANCHO_SIGNING_KEYCHAIN")
  fi
  plutil -replace CFBundleVersion -string "$HANCHO_BUILD_NUMBER" "$info"
  plutil -replace CFBundleShortVersionString -string "$HANCHO_VERSION" "$info"
  plutil -insert HanchoUpdateChannel -string "$HANCHO_CHANNEL" "$info"
  plutil -insert SUFeedURL -string "$HANCHO_SPARKLE_FEED_URL" "$info"
  plutil -insert SUPublicEDKey -string "$HANCHO_SPARKLE_PUBLIC_ED_KEY" "$info"
  plutil -insert SUEnableAutomaticChecks -bool true "$info"
  plutil -insert SUVerifyUpdateBeforeExtraction -bool true "$info"
  plutil -insert SUAllowsPackageUpdates -bool false "$info"
  plutil -insert SURequireSignedFeed -bool true "$info"
  plutil -insert SURequireFeedBundleIdentifier -bool true "$info"
fi

profile libraries
"${report[@]}" > "$stage/Hancho.app/Contents/Resources/Libraries.txt"
# The optional terminal command reads Mach and Metal directly. It works
# without running Hancho, installing Xcode or starting a background service.
helper="$stage/Hancho.app/Contents/Helpers/hancho-memory"
mkdir -p "$(dirname "$helper")"
# Standalone swiftc defaults to the build Mac's OS version.
minimum=$(plutil -extract LSMinimumSystemVersion raw "$info")
xcrun swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx$minimum" scripts/memory.swift -o "$helper"
profile sign
codesign --force --identifier "$bundle_id.cli" "${options[@]}" "$stage/Hancho.app/Contents/Helpers/hancho"
codesign --force --identifier "$bundle_id.memory" "${options[@]}" "$helper"
"$tool" sign-sparkle "$stage/Hancho.app" "${options[@]}"
codesign --force "${options[@]}" "$stage/Hancho.app"
profile verify
codesign --verify --deep --strict "$stage/Hancho.app"
profile publish
if [[ -d "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$stage/Hancho.app" "$app"
if [[ -z "${HANCHO_BETA_LIBRARIES:-}" ]]; then
  echo "Built $app"
  if [[ "${1:-}" != --distribution ]]; then cat "$app/Contents/Resources/Libraries.txt"; fi
fi
if [[ "${1:-}" == --open ]]; then
  if [[ "$config" == Debug ]]; then
    "$tool" debug-app open
    exit
  fi
  args=(-n)
  for name in HANCHO_DATA_DIR HANCHO_MODELS_DIR; do
    if [[ -n "${!name:-}" ]]; then args+=(--env "$name=${!name}"); fi
  done
  /usr/bin/open "${args[@]}" "$app"
fi
