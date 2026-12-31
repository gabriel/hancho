#!/bin/bash
#USAGE arg "[directory]" help="Model folder (HANCHO_MODELS_DIR or ~/Models)"
#USAGE flag "--model <id>" var=#true help="Check just this catalog ID. Repeat for multiple variants."
#USAGE flag "--plan" help="Preview the queue and transfer size without downloading or testing weights"
#USAGE flag "--remote <source>" help="Read weights from a Tailscale peer running mise eval-serve at host:/absolute/folder"
#USAGE flag "--download" help="After existing models, fetch missing pins one at a time. A full sweep can transfer terabytes."
#USAGE flag "--keep" help="Keep verified remote copies and downloads in the local model folder"
#USAGE flag "--machine-id <alias>" help="Override the automatically saved public alias for this Mac"
#USAGE flag "--run-id <id>" help="Name a separate run, e.g. a recheck"
#USAGE flag "--output <path>" help="Write or resume a specific JSON report (default under dist/evals)"
#USAGE flag "--import-catalog <path>" help="Use a trusted catalog-v2.sqlite for standalone files instead of the locked snapshot"
set -euo pipefail
exec scripts/evals/run.sh --smoke --shared "$@"
