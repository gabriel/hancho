#!/bin/bash
# End the release log with the libraries in the signed app, including on resume.
set -euo pipefail
unset HANCHO_SWIFT_PM
"$MACOS_RELEASE_ROOT/macos-release" "$@"
app=dist/Hancho.app
if [[ -n "${2:-}" ]]; then app="dist/releases/$2/work/Hancho.app"; fi
report="$app/Contents/Resources/Libraries.txt"
if [[ -f "$report" ]]; then cat "$report"; fi
