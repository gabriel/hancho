#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ "${HONDO_BUILD_ACTIVE:-}" != "$PWD" ]]; then
  exec mise exec -- scripts/with-build.sh scripts/build-app.sh "$@"
fi

app="$PWD/dist/Hondo.app"
bundle_id=dev.fritz.Hondo
case "${CONFIGURATION:-debug}" in
  debug)
    config=Debug
    bundle_id+=".debug.$(printf '%s' "$PWD" | shasum -a 256 | cut -c 1-8)" ;;
  release) config=Release ;;
  *) echo "CONFIGURATION must be debug or release" >&2; exit 1 ;;
esac
if [[ "${1:-}" == --quit ]]; then
  exec swift scripts/quit-staged-app.swift "$app" "$bundle_id"
fi

xcode=(xcodebuild -project Hondo.xcodeproj -scheme Hondo -configuration "$config"
       -derivedDataPath "$HONDO_DERIVED_DATA" -destination "platform=macOS,arch=$(uname -m)")
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then xcode+=(-packageAuthorizationProvider netrc); fi
if [[ "${1:-}" == --resolve ]]; then
  cargo generate-lockfile
  exec "${xcode[@]}" -resolvePackageDependencies
fi
xcode+=(-onlyUsePackageVersionsFromResolvedFile HONDO_BUILD_ACTIVE="$PWD"
        CARGO_TARGET_DIR="$CARGO_TARGET_DIR" HONDO_BUNDLE_ID="$bundle_id" ONLY_ACTIVE_ARCH=YES)

case "${1:-}" in
  --setup)
    cargo fetch --locked
    exec "${xcode[@]}" -resolvePackageDependencies ;;
  --build-tests|--test)
    # Keep test plug-ins out of the staged application.
    action=build-for-testing
    if [[ "$1" == --test ]]; then
      cargo test --locked
      action=test
    fi
    exec "${xcode[@]}" SYMROOT="$HONDO_DERIVED_DATA/Build/TestProducts" \
      OBJROOT="$HONDO_DERIVED_DATA/Build/TestIntermediates.noindex" \
      CODE_SIGN_IDENTITY=- -parallel-testing-enabled NO "$action" ;;
  ""|--open) "${xcode[@]}" -quiet CODE_SIGNING_ALLOWED=NO build ;;
  *) echo "Unknown option: $1" >&2; exit 1 ;;
esac

product="$HONDO_DERIVED_DATA/Build/Products/$config/Hondo.app"
test -x "$product/Contents/MacOS/Hondo"
test ! -d "$product/Contents/PlugIns"
if [[ "${1:-}" == --open ]]; then swift scripts/quit-staged-app.swift "$app" "$bundle_id"; fi
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/stage.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$product" "$stage/Hondo.app"
licenses="$stage/Hondo.app/Contents/Resources/Licenses"
packages="$HONDO_DERIVED_DATA/SourcePackages/checkouts"
mkdir -p "$licenses"
cp LICENSE "$licenses/AGPL-3.0.txt"
cp "$packages/fritz/Packages/Bonsplit/LICENSE" "$licenses/Bonsplit.txt"
cp "$packages/fritz"/resources/licenses/llama.cpp-*.txt "$licenses/"
for package in textual swiftui-math swift-concurrency-extras swift-forms-ui; do
  cp "$packages/$package/LICENSE" "$licenses/$package.txt"
done
cp "$packages/textual/LICENSE-3rdparty.csv" "$licenses/"
cp "$packages/swiftui-math/Sources/SwiftUIMath/mathFonts.bundle/LICENSE" "$licenses/math-fonts.txt"

identity="${HONDO_CODE_SIGN_IDENTITY:--}"
options=(--sign "$identity")
if [[ "$identity" != - ]]; then options+=(--options runtime); fi
codesign --force "${options[@]}" "$stage/Hondo.app"
codesign --verify --deep --strict "$stage/Hondo.app"
if [[ -d "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$stage/Hondo.app" "$app"
echo "Built $app"
if [[ "${1:-}" == --open ]]; then
  args=(-n)
  for name in HONDO_DATA_DIR HONDO_MODELS_DIR; do
    if [[ -n "${!name:-}" ]]; then args+=(--env "$name=${!name}"); fi
  done
  /usr/bin/open "${args[@]}" "$app"
fi
