#!/bin/bash
#USAGE arg "[reports]..." help="JSON reports or folders copied from the other Mac (default dist/evals)"
#USAGE flag "--catalog-dir <path>" help="Trusted model-catalog checkout (HANCHO_CATALOG_DIR or ../model-catalog)"
#USAGE flag "--dry-run" help="Validate and preview changes in both checkouts without writing them"
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
exec uv run --quiet --python "$(command -v python3)" --script scripts/evals/import_reports.py "$@"
