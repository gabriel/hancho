# Single chat and archived chats

## User

What harness or tools does Hancho have, if any?

Ok we want to expose the running model as a service that other clients can use.. Hancho is primarily a local model catalog and optimized model runner for MacOS. How best to do this? Basically we are a better version of Ollama, so do what Ollama does but better. Don't make mistakes.

## Scope clarification

- Recommend the architecture, compatibility targets and rollout first
- Both OpenAI-compatible and Ollama clients on this Mac

## Follow-up

Also remove the projects and threads sidebar UI... Just have a single chat. New chat will archive the old one. Archived chats over 30 days should be removed (30 days, configurable in Settings), Put archived chats in Settings. Create sidebar in Settings for these new sections. The single chat is because Hancho is primarily a model runner not a full fledged client, but the chat is lightweight way to test local models as needed.

## Delegated PR monitoring

Monitor the Hancho PR for branch codex/single-chat-archive through completion on its current head. Inspect GitHub Actions failures, fix reproducible failures on this branch, commit and push any necessary fixes, and monitor again after any push. Coordinate with me before editing so we avoid conflicts. Do not launch the app or run GUI tests locally. Use the shared runner-ci Mac mini checks, follow AGENTS.md, append any further delegated prompts to the same prompt log, and report the checked SHA, test outcomes and run URL. Do not merge.

## Delegated merge and continued monitoring

Please merge origin/main now, keep both the single-chat and compact-name coverage as you described, append this message to the existing prompt log, commit and push, and monitor the updated PR. I will wait to edit tracked files until you push.

## Follow-up

FYI, remove code for projects and project chats.. don't worry about migrating old state or losing data... just remove it and clean up code.

## Delegated checks after cleanup

Please monitor the new head of #39 after the project database and old-state import were removed. Keep those removals. As before, coordinate before editing, fix any failures and report the checked SHA and Mac mini run.

## Delegated hosted test fixes

Please fix both failures in ChatWindowTests.swift. Verify actual layout bounds at the requested minimum rather than ideal width. For the transition error, use a bounded retry specific to transient ScreenCaptureKit errors if confirmed, keeping failures visible. Append this prompt to the existing log. Commit these changes without pushing, and let me know when done so I can include the screenshot and push together.

## Delegated follow-up checks

Monitor the combined push to #39 with the UI test fixes, retention refinements and updated website screenshot. Verify both checks on the new head, coordinate before edits, fix any new failures and report the checked SHA and run URL.

## Delegated final screenshot checks

Recheck the final head of PR #39 after replacing the homepage image with the sharper lossless capture from the passing Mac mini run. Follow both checks to completion, coordinate before edits, fix any failures, and report the SHA and run URL. Do not merge.

## Merge request

> merge all prs

> Include all open Hancho PRs and their dependencies

### Delegated checks for each revision

> Monitor gabriel/hancho #39 in /Users/local/projects/merge-hancho-39 through all updated PR checks. Verify the tested head and report the run link and results. Coordinate before editing. Fix related failures, commit, push to the PR branch and recheck. No merges, deployments, local app launches or GUI tests.

### Follow-up after the Qwen4 Mac mini run

The same workspace tests assumed a 512-token microbatch and a fixed 32K to 64K expansion on a busy machine. Bring the pressure-aware checks from #45 forward to cover the entire series.

> Check the updated Hancho #39 head with the pressure-aware WorkspaceTests from #45. Follow both checks through completion, coordinate before edits, fix related failures, push any fixes to the PR branch and recheck. Do not merge or run the app locally.
