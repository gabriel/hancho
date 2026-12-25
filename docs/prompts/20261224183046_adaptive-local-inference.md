# Adaptive local inference on Apple silicon

## User request

> Run Qwen4 35B locally on this computer with Hancho and start a chat with follow ups and use it a bunch.
>
> Figure out how to run this model in a way that is fast and able with the available memory.
>
> Don't show low memory warning to use 8-bit cache, just be really smart about it.
>
> Can we fill up memory to try to get a picture of how much memory is ACTUALLY available if we started using it more.
>
> Never allow memory pressure to get past an amount that makes the computer unstable.
>
> Come up with fixes and enhancements to make running local models better on this computer. Investiage and research our use of llama.cpp and Metal and make sure we are doing the right things. If you need to start with a smaller model first and then work your way up, that could make sense.

## Delegated prompt for GPT-6 Luna

> Monitor the ready PR for gabriel/hancho branch codex/adaptive-local-inference in /Users/gabe/.codex/worktrees/a4da/hancho using gh. Verify all applicable checks on the latest head through completion. Investigate failures, fix any task-related failures in that worktree, commit and push fixes, and monitor each updated head again. Preserve unrelated work and the prompt log. Do not merge, deploy, run local models, or change Fritz. Report the final SHA, PR link, check results and any concrete blocker. This delegation is logged in docs/prompts/20261224183046_adaptive-local-inference.md.

## Follow-up delegation for GPT-6 Luna

> Recheck the latest head of gabriel/hancho PR #7 after the state transfer improvement. In /Users/gabe/.codex/worktrees/a4da/hancho use gh to verify all applicable checks through completion. Diagnose failures, fix task-related failures, commit and push any needed fixes and monitor each new head again. Preserve unrelated work and prompt logs. Do not merge, deploy, run local models or modify Fritz. Report the final SHA, link, check results and blockers. This delegation is logged in docs/prompts/20261224183046_adaptive-local-inference.md.

## User follow-up

> merge all and trigger build

## Follow-up delegation for GPT-6 Luna

> Recheck gabriel/hancho PR #7 on the latest head after the documentation-only update logging the user’s merge and build request. In /Users/gabe/.codex/worktrees/a4da/hancho use gh to verify every applicable check through completion, fix task-related failures and commit and push if necessary. Monitor any new head again. I will merge and monitor main. Do not merge, publish, run local models or modify Fritz. Preserve unrelated work and report the final SHA, PR link, results and blockers. This prompt is logged in docs/prompts/20261224183046_adaptive-local-inference.md.

## User follow-up

> Apply all these fixes to Fritz... they should have been applied automatically since they should be in shared libraries, so check that.

## Follow-up delegation for GPT-6 Luna

> Monitor gabriel/hancho PR #7 on the new head that uses the shared window sizing, timing and model status code. In /Users/gabe/.codex/worktrees/a4da/hancho verify all applicable checks with gh through completion. Diagnose and fix task-related failures, commit and push if needed, and recheck each updated head. Preserve unrelated work and the prompt log. Do not merge, publish, run local models or edit Fritz. Report final SHA, check results, PR link and blockers. This prompt is logged in docs/prompts/20261224183046_adaptive-local-inference.md.

## Follow-up delegation for GPT-6 Luna

> Recheck gabriel/hancho PR #7 at the revision with the shared live cache display from /Users/gabe/.codex/worktrees/a4da/hancho. Verify all applicable checks through completion with gh, diagnose and fix any task-related failures, commit and push if needed and monitor each new head again. Preserve unrelated work. No merging, publishing, local model runs or Fritz edits. Report the final head, link, results and blockers. Logged in docs/prompts/20261224183046_adaptive-local-inference.md.
