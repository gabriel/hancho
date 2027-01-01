# Recover from interrupted eval loads

## User

```text
% mise eval ~/Models --remote ok:/Volumes/Builds/Models

[eval] $ ~/projects/hancho/scripts/evals/eval.sh /Users/local/Models --remote ok:/Volumes/Builds/Models

    Finished `release` profile [optimized] target(s) in 0.31s

mac-8e3daab7588d3878 · Apple M4 Pro · 24 GiB · Hancho beca123bd74f · addition-v1

Models in /Users/local/Models

77 queued, 0 recorded, 26 above RAM and absent

Remote copies 924.06 GiB

Downloads total 0.00 GiB · up to 34.88 GiB of new weights

Report /Users/local/projects/hancho/dist/evals/mac-8e3daab7588d3878-88f3d507287b368b.json

[1/77] Checking gguf-156983ef904295d7

gguf-156983ef904295d7 pass

[2/77] Checking gguf-744d7b43e7b25604

gguf-744d7b43e7b25604 pass

[3/77] Checking gguf-918bf98a2073289d

Host quit during load

[eval] ERROR task failed
```

## User follow-up

show more details in the mise eval running.. like explain what it is doing...

Also let's evalute the evals themselves.. I saw asking it to add two numbers but can we also ask it to do something more with a follow up.. perhaps testing larger contexts?

## Delegated PR monitoring

Monitor the gabriel/hancho PR on codex/eval-load-interruptions through all automatic checks including runner-ci. Fix any failures caused by this change, test, commit and push needed fixes, and monitor any updated head. Retry transient infrastructure failures when appropriate. Do not merge, transfer weights, run real model evals, modify the original report, start VMs or launch apps locally. Report the final commit, run URL and any blockers. This prompt is already logged.

## User follow-ups

use smaller models right now that I have other stuff running on this machine

Why are both models missing the follow up.. are we actually sending the full conversation history? Can we test that with the smaller model?

Yeah let's separate those into 3 independent eval scores and test with the smaller model

Are there bugs in the harness? Does it need a harness for evals?

## Monitor the scoring change

Monitor the updated PR #92 for codex/eval-load-interruptions through all automatic checks, including runner-ci. Fix failures caused by this change, test, commit and push any necessary fixes and monitor any new head. Do not merge, run real models or launch apps locally. Report the final commit, run URL and any blockers. This prompt is already logged.

## User follow-up

keep running and testing everything and fixing bugs

## Monitor the eval fixes

Monitor the new head of gabriel/hancho PR #92 on codex/eval-load-interruptions through all automatic checks including runner-ci. Diagnose failures and fix any caused by these changes. Run targeted tests, commit and push fixes if needed and monitor any updated head. Retry transient infrastructure failures when appropriate. Do not merge, run model evals, transfer weights, modify existing reports, start VMs, or launch apps locally. Report the final commit, check results, run URL and any blockers. This prompt is already logged.

## User follow-up

pick medium size models that will fit with at least 32k context but try to max out memory

## Monitor the minimum context change

Monitor the updated head of gabriel/hancho PR #92 on codex/eval-load-interruptions, including the minimum context checks. Follow all automatic checks through runner-ci. Diagnose failures and fix any caused by the changes. Test, commit, push any needed fixes and monitor the new head. Retry transient infrastructure failures when appropriate. Do not merge, run model evals, transfer weights, modify reports, start VMs, or launch apps locally. Return the final commit, results, run URL and any blockers. This prompt is already logged.

## Monitor the retry summary correction

Monitor the newest commit on gabriel/hancho PR #92 for the retry summary correction through all automatic checks including runner-ci. Fix failures caused by the change, run targeted tests, commit and push any necessary fixes and monitor each updated head. Retry transient infrastructure failures when appropriate. Do not merge, run model evals, transfer weights, modify reports, start VMs, or launch apps locally. Report the final commit, checks, run URL and blockers. This prompt is already logged.

## Monitor the stream validation change

Monitor the latest commit for duplicate field validation and exact-match diagnostics on gabriel/hancho PR #92 through all automatic checks including runner-ci. Fix any failures caused by this change, test, commit and push required fixes, and monitor any updated head. Retry transient infrastructure failures when appropriate. Do not merge, run model evals, transfer weights, modify reports, start VMs or launch apps locally. Report the final commit, checks, run URL and blockers. This prompt is already logged.

## User follow-up

Can we push Qwen 3.5 9B to 64k and 128k context and see how far we can get before we max out memory or it starts missing the retrievals?

## Monitor the larger context windows

Monitor the new large-context eval changes on gabriel/hancho PR #92 through all automatic checks including runner-ci. Fix any failures caused by the new changes, run relevant tests, commit and push any needed fixes, and monitor each updated head. Retry transient infrastructure failures when appropriate. Do not merge, run real models, transfer weights, alter reports, start VMs, or launch apps locally. Report the final commit, results, run URL and any blockers. This prompt is already logged.

## Monitor the context resume and CI checks

Monitor the resume and CI test fixes on gabriel/hancho PR #92 through all automatic checks including runner-ci. Fix failures caused by this change, run relevant tests, commit and push needed fixes, and monitor every updated head. Retry transient infrastructure failures when appropriate. Do not merge, run real models, transfer weights, alter reports, start VMs, or launch apps locally. Report the final head, results, run URL and any blockers. This prompt is already logged.

## Clarification on the hosted GUI test retry

I confirmed the failed GUI test was introduced by upstream #93, and compared the two Fritz pins. There are no native changes between them. Keep monitoring your retry. If it fails repeatedly, report the full specific failure and test line before any out-of-scope change to the GUI.

## Integrate the verified teardown test fix and monitor the updated PR

Fix the reproduced teardown failure on PR #92 by bringing the already-green, test-only commit f7de6f48617e90888983a99bd29ccda9aaf73cf1 from gabriel/hancho PR #95 into codex/eval-load-interruptions only. I verified that exact commit and fetched it, and it has parent 83bdd0b on main. Reuse it as a parent via git merge --no-ff --no-commit on our clean PR #92 branch at 44fc754, preserving its test and prompt log unmodified. Do not merge either PR on GitHub, push to main, change the other branch, or retarget #92. Before committing, append this verbatim delegated prompt and the preceding monitoring clarification I sent you to docs/prompts/20261231131301_eval-load-interruptions.md. Verify the tree, diff and test-only scope against origin/main, run mise check and mise test-release using the standard build lock, commit the integration and push only our branch. Notify me of the new head promptly, then monitor the new PR checks including the Mac mini, and fix any remaining failures. No app launches, real model runs, weight copies or report changes. Report final head, results and run URL.
