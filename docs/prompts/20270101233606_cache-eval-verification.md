# Cache eval weight verification

## User

is checking SHA of model on load with eval really necessary?

let's do that. skip the SHA check for previously verified models if size and mtime haven't changed

actually can you verify the hashes now for all the models and store that we did that alongside it so we never have to do that again ever

## Delegated PR monitoring

Monitor the Hancho PR for codex/cache-eval-weight-checks with gh through completion. Fix and push any failures caused by this change, follow AGENTS.md, and report final checks and commit. Do not merge.
