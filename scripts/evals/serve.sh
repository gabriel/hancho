#!/bin/bash
#USAGE arg "<directory>" help="Absolute model folder to share read-only with a Tailscale peer using direct LAN when available"
#USAGE flag "--allow <peer>" required=#true help="Only allow this Tailscale device name or IPv4 address"
set -euo pipefail
scripts/evals/build-remote.sh
exec dist/eval-remote serve "$usage_directory" --allow "$usage_allow"
