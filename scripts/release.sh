#!/bin/bash
# End the release log with the libraries in the signed app, including on resume.
set -euo pipefail
unset HANCHO_SWIFT_PM
# The release host runs the no-argument beta task after main passes CI.
if [[ $# == 1 && $1 == beta ]]; then
  export HANCHO_DEPLOY_SITE="${HANCHO_DEPLOY_SITE:-1}"
fi
"$MACOS_RELEASE_ROOT/macos-release" "$@"
app=dist/Hancho.app
if [[ -n "${2:-}" ]]; then app="dist/releases/$2/work/Hancho.app"; fi
report="$app/Contents/Resources/Libraries.txt"
if [[ -f "$report" ]]; then cat "$report"; fi
