#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
repo=gabriel/hancho
description=$(awk 'BEGIN { RS=""; FS="\n" } NR==2 { $1=$1; print; exit }' README.md)
if [[ -z "$description" || ${#description} -gt 350 ]]; then
  echo "The README introduction must contain 1–350 characters." >&2
  exit 1
fi

if (( $# > 1 )) || [[ $# == 1 && $1 != --apply ]]; then
  echo "Usage: $0 [--apply]" >&2
  exit 2
fi

current=$(gh api "repos/$repo" --jq .description)
if [[ "$current" == "$description" ]]; then
  exit 0
fi
if [[ ${1:-} != --apply ]]; then
  echo "GitHub About differs from the README introduction." >&2
  exit 1
fi

published=$(gh api --method PATCH "repos/$repo" -f description="$description" --jq .description)
if [[ "$published" != "$description" ]]; then
  echo "GitHub did not return the expected description after updating." >&2
  exit 1
fi
