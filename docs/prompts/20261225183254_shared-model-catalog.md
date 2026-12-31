# Shared model catalog and publishing

## User question

> should we move the catalog into its own repo and "library" with it's own website publishing situation (to both places)

## User request

> Let's do it. Merge both PRs and then move the catalog into its own repo and shared library with automatic publishing to both websites.

## Delegated prompt for GPT-6 Luna

> Monitor the ready PR for gabriel/hancho branch codex/shared-model-catalog in /Users/gabe/.codex/worktrees/a4da/hancho using GPT-6 Luna. Verify every automatic PR job on its latest head. Fix failures caused by the change, commit and push necessary corrections, and monitor any new head until green. Keep docs/prompts current. Work only in this checkout. Do not merge, deploy, start a local app, or run a model. Report the final SHA, check results, and any blocker.

## Follow-up prompt

> Monitor gabriel/hancho PR #84 after the shared checkpoint catalog update. Use runner-ci for app launches and GUI tests, fix failures, commit and push necessary changes, and monitor updated checks. Do not merge. The Qwen4 resident-memory test failed because the newly pinned catalog now carries hardware verification measurements; preserve its resident-weight assertions and update only the stale nil expectation.
