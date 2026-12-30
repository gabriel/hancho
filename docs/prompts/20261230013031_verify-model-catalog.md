# Verify Hancho model variants on this Mac

## User

Run all the models you can and verify they work (if they can run). Start with the "best" models and try each quant and variant. Store the results in both evals and the model catalog. Come up with a simple test for each model and use that for every test. Be sure to store a machine reference id and store that ref id corresponds to this machines hardware details (also store that). All this data should follow a schema which may exist. Improve or add to the existing scheme as needed. Run on the latest hancho build.\
\
Download and store models in /Volume/Builds/Models since it has 1TB free. Keep the best models around but go ahead and clear other ones to make room as needed. Don't stop unless there is a critical bug or runtime issue that affects results.

## Delegated to GPT-6 Luna for PR monitoring

Monitor the open PR on codex/verify-model-catalog in gabriel/hancho from the current Hancho checkout. Follow the automatic GitHub checks for the exact head through completion, including runner-ci on the Mac mini. If a check fails, diagnose it, fix failures caused by this change, run targeted tests, commit and push necessary fixes to this branch, and monitor the new head. Preserve the recorded model evidence. Leave the local desktop undisturbed and use only the Mac mini for app launches or GUI tests. Work only in Hancho. Do not merge, deploy, or delegate. Report the final head, check results, fixes and any blockers. This prompt is already logged in docs/prompts.
