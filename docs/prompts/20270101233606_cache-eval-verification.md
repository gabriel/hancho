# Cache eval weight verification

## User

is checking SHA of model on load with eval really necessary?

let's do that. skip the SHA check for previously verified models if size and mtime haven't changed

actually can you verify the hashes now for all the models and store that we did that alongside it so we never have to do that again ever

add this skip to everywhere that loads a model, can nwe store it as an attribute with the file... kind of like how macos keeps track of files downloaded from the internet?

so only evals was checking the hash?

ok remove that check

Remove all automatic eval checks, including fresh transfers.

just remove hashing completely unless explicity asked to verify

## Delegated PR monitoring

Monitor the Hancho PR for codex/cache-eval-weight-checks with gh through completion. Fix and push any failures caused by this change, follow AGENTS.md, and report final checks and commit. Do not merge.

Monitor the updated Hancho PR #102 at the new head through completion with gh. Fix and push any failures caused by this change, follow AGENTS.md, and report final checks and commit. Do not merge.

Monitor the Fritz PR on codex/hancho-explicit-verification in /tmp/hancho-83dc-fritz through completion with gh. Follow AGENTS.md, fix and push any failures caused by this change and report final checks and commit. Do not merge.

The new head is ef8721c, stacked on #452 for the pinned NFS support. Please monitor that head.

Monitor the new explicit-verification head of Hancho PR #102 through completion. Fix and push failures caused by the change, follow AGENTS.md and report final checks and commit. Do not merge.
