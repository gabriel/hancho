# Fixed inference configurations in mise eval

## User

i wonder if adjusted cache precision and batch size is not the best approach what do you think? would you do it like this from scratch?

## User follow-up

Yeah let's add fixed configurations to mise eval and run all 4 combinations at 72k with Qwen 3.5 9B and see how they compare.

## Delegated PR monitoring

Monitor the ready gabriel/hancho PR on codex/eval-fixed-configs from /Users/local/.codex/worktrees/d278/hancho until the latest head passes all automatic checks. Follow Hancho AGENTS.md and use the Mac mini for GUI tests. Diagnose failures and rerun confirmed transient checks when appropriate. Fix regressions introduced here in this worktree only, coordinating edits with me before pushing because live performance trials are running. Do not run local builds during the benchmarks, start services, launch apps locally or merge. Return head, links, check results and any blockers. Recheck after updates.

## User follow-up

Merge all

## Delegated PR monitoring

Monitor the updated gabriel/hancho PR #97 on codex/eval-fixed-configs through all checks after pinning the merged Fritz revision. Confirm the exact head and Mac mini results. Follow Hancho AGENTS.md in /Users/local/.codex/worktrees/d278/hancho. Diagnose failures, rerun transient checks if needed, and coordinate with me before committing and pushing any needed fixes on this branch. Recheck any new head. Do not merge or launch apps locally. Report the final head, run URL and any blockers. This prompt is already logged.
