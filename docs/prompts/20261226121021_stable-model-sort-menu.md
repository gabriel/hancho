# Keep the Local Models sort menu stable

## User request

> when i move over dropdown, the dropdown resets
> fix it

The screenshot shows the Local Models sort menu open on Released.

## Delegated prompt for GPT-6 Luna

> Monitor the PR for gabriel/hancho branch fix/local-model-sort-menu as GPT-6 Luna. Work only in /Users/gabe/.codex/worktrees/2660/hancho. Check all automatic jobs on the latest head, fix failures caused by this change, commit and push any necessary fixes, and monitor any new head until green. Do not merge, launch apps, or download models. Report the tested SHA, check results, and any blockers. This prompt is logged in docs/prompts/20261226121021_stable-model-sort-menu.md.

## User follow-up

> Review github.com/gabriel/hancho PR 16 (fix/local-model-sort-menu -> main) and resolve the attached merge conflict blocker with the smallest safe changes.
> The task workspace is at `/Users/gabe/.codex/worktrees/2660/hancho`. Locate the repository and checkout for the selected pull request before making changes. Pass `--repo github.com/gabriel/hancho` to GitHub CLI commands.
> Start from the attached merge conflict context. Then use `gh pr view` and local git state to confirm the current merge blocker before changing code.
> Fetch the latest base branch, merge or rebase as appropriate for this repository, resolve the conflicts, and avoid unrelated refactors.
> Use `apply_patch` for manual edits to conflicted text files so the changes appear as inline diffs. Continue using Git for merge/rebase operations and the repository's prescribed tools for generated files.
> After resolving conflicts, run the narrowest relevant verification, commit and push the resolution, and summarize the conflict and result.
> Resolve the PR merge conflicts, then commit and push the fix.

## Follow-up for GPT-6 Luna

> Recheck every automatic job on the updated head of gabriel/hancho PR #16 after the main merge as GPT-6 Luna. Work only in /Users/gabe/.codex/worktrees/2660/hancho and pass --repo github.com/gabriel/hancho to every GitHub CLI command. Monitor until completion, fix failures caused by this resolution, commit and push any necessary fixes, and monitor any new head until green. Do not merge the PR, launch apps, or download models. Report the final SHA, results and blockers. This prompt is logged in docs/prompts/20261226121021_stable-model-sort-menu.md.
