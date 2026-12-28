# Local model families and capability ranking

## User request

> Allow model families to be collapsed (e.g. hide all Qwen).
> Also allow us to go into a model family and view only that model.
> Also can we break out size and version and make that sortable.
>
> E.g.
>
> Qwen4 35B-A3B .. would be Family "Qwen", Version "4", Size "35B", Active "3B"  and whatever IQ_1 vs IQ_3 and XXS vs M.
>
> Also lets score EVERY model with how capable it is. Use semi-analysis metrics if possible.
> Add a score column and make it sortable, it should be default so we show best models first.

## Delegated prompt for GPT-6 Luna

> Monitor the ready PR for gabriel/hancho branch codex/model-family-capability-ranking. Work only in /Users/gabe/.codex/worktrees/0185/hancho and follow its AGENTS.md. Verify all automatic jobs on the latest head through completion. If the Mac mini is offline report it and keep monitoring. Use only runner-ci for app launches and GUI tests. Diagnose failures, coordinate with me before editing, fix failures caused by this change, commit and push any necessary corrections and recheck each updated head until green. No merges, deploys, model downloads, runner changes or unrelated edits. Report the PR, SHA, results, run links and blockers. This prompt is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## Monitoring coordination

> I have the queue and offline status. No further interim messages are needed while that remains unchanged. Please use longer intervals between checks and notify me on meaningful changes.

## User follow-up

> are there any good benchmarska and scoring for local models on consumer hardware (like Qwen 4?) find the best one and use that.. maybe check&#x20;
>
> - **llm-bench.io**

## Delegated benchmark follow-up for GPT-6 Luna

> Recheck all automatic jobs after the consumer benchmark update on the latest head of gabriel/hancho#24 as GPT-6 Luna, working only in /Users/gabe/.codex/worktrees/0185/hancho. Keep watching through completion, including if runner-ci is offline. Use longer intervals while blocked and report only meaningful status changes. Diagnose failures, coordinate before editing, fix regressions from this change, commit and push corrections, then recheck any updated head. No local tests, launches, downloads of models, runner changes, merges or deployment. Report the SHA and run links. This follow-up is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## Delegated GUI regression fix for GPT-6 Luna

> Please fix the confirmed Hancho #24 macOS regression at ChatWindowTests.swift:306 in the shared swift-component-catalog worktree at /Users/gabe/.codex/worktrees/0185/swift-component-catalog on codex/model-family-capability-ranking. Own only Sources/FritzChatUI/Models/LocalModelOutline.swift and Tests/FritzUITests/LocalModelOutlineTests.swift. Ensure collapsing then immediately reopening the same family cannot restore a selected model or expanded detail row, while preserving explicit disclosure, keyboard selection, transfers and unrelated groups. Add a regression check for this exact round trip. Do not weaken Hancho assertions. No local GUI, app launches or tests. I am logging this prompt and will review, build, commit, push and update the downstream pins. Leave the changes uncommitted and send me the rationale, then resume checking Hancho when I send the next head.

## Selection fix coordination

> I reviewed the in-progress outline edit. Please finish your changes now and leave further edits to me. Check the round-trip test expects isItemExpanded(family) to be true after reopening. A remembered family flag could clear a new selection in another group. I will address that if it remains.

## Delegated compact layout recheck for GPT-6 Luna

> Recheck all automatic jobs after the compact benchmark layout change on the latest head of gabriel/hancho#24 as GPT-6 Luna, working only in /Users/gabe/.codex/worktrees/0185/hancho. Keep watching through completion, including if runner-ci is offline. Use longer intervals while blocked and report only meaningful status changes. Diagnose failures, coordinate before editing, fix regressions from this change, commit and push corrections, then recheck any updated head. No local tests, launches, downloads of models, runner changes, merges or deployment. Report the SHA and run links. This follow-up is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## Delegated disclosure verification for GPT-6 Luna

> Recheck all automatic jobs after the Fritz pin and family disclosure verification update on the latest head of gabriel/hancho#24 as GPT-6 Luna, working only in /Users/gabe/.codex/worktrees/0185/hancho. Keep watching through completion, including if runner-ci is offline. Use longer intervals while blocked and report only meaningful status changes. Diagnose failures, coordinate before editing, fix regressions from this change, commit and push corrections, then recheck any updated head. No local tests, launches, downloads of models, runner changes, merges or deployment. Report the SHA and run links. This follow-up is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## User follow-up

> Show score column.. also add a popularity score which is number of downloads

## Delegated popularity verification for GPT-6 Luna

> Recheck all automatic jobs after the Score and Popularity column update on the latest head of gabriel/hancho#24 as GPT-6 Luna, working only in /Users/gabe/.codex/worktrees/0185/hancho. Keep watching through completion, including if runner-ci is offline. Use longer intervals while blocked and report only meaningful status changes. Diagnose failures, coordinate before editing, fix regressions from this change, commit and push corrections, then recheck any updated head. No local tests, launches, downloads of models, runner changes, merges or deployment. Report the SHA and run links. This follow-up is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## User follow-up

> Version column is unncessary, remove it

## Delegated column removal verification for GPT-6 Luna

> Recheck all automatic jobs after removing the Version column while retaining menu sorting on the latest head of gabriel/hancho#24 as GPT-6 Luna, working only in /Users/gabe/.codex/worktrees/0185/hancho. Keep watching through completion, including if runner-ci is offline. Use longer intervals while blocked and report only meaningful status changes. Diagnose failures, coordinate before editing, fix regressions from this change, commit and push corrections, then recheck any updated head. No local tests, launches, downloads of models, runner changes, merges or deployment. Report the SHA and run links. This follow-up is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.

## User follow-up

> Lets merge all 4 PRs in dependency order.

## Delegated merge verification for GPT-6 Luna

> As GPT-6 Luna, monitor the latest head of gabriel/hancho#24 for the dependency-order merge. Work only in /Users/gabe/.codex/worktrees/0185/hancho. Watch every automatic check through completion, including any new head, and report the SHA, results and run link. Diagnose failures and coordinate with me before editing. Fix change-related failures in coordination with me, commit and push fixes, and monitor again. No local app launches, GUI tests, model downloads, runner changes, merges or deployments. This prompt is logged in docs/prompts/20261227102921_model-family-capability-ranking.md.
