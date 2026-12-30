#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
repo=gabriel/hancho
description=$(awk 'BEGIN { RS=""; FS="\n" } NR==2 { $1=$1; print; exit }' README.md)
if [[ -z "$description" || ${#description} -gt 350 ]]; then
  echo "The README introduction must contain 1–350 characters." >&2
  exit 1
fi

case "$*" in
  --apply) gh repo edit "$repo" --description "$description" ;;
  "") ;;
  *) echo "Usage: $0 [--apply]" >&2; exit 2 ;;
esac

current=$(gh api "repos/$repo" --jq .description)
if [[ "$current" != "$description" ]]; then
  echo "GitHub About differs from the README. Review the introduction and run $0 --apply from main." >&2
  exit 1
fi
