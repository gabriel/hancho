# Stable Hancho debug launches and hosted tests

## User request

> Is Hancho ussing the latest macos-release setup?
>
> I see it running debug build from a worktree but we want the build to be in a place where the permissions don't need to be re-requested.
>
> You'll need to coordinate usage of the app in the place so only one is running at a time right?

The linked app was `/Volumes/Builds/Builds/Machine/Hancho/worktrees/46881767448b0dad/DerivedData/Build/TestProducts/Debug/Hancho.app/`.

## Delegated prompt (GPT-6 Luna)

Monitor the open PR for gabriel/hancho on branch codex/stable-hancho-debug through completion using GPT-6 Luna. Verify that all GitHub checks cover the latest head. Diagnose and fix failures caused by this change in this checkout, commit and push any fixes, then monitor the new head again. Follow the repository instructions and use the existing docs/prompts/20261226140355_stable-hancho-debug.md log for follow-ups. Do not merge, publish releases, or change the installed app or privacy settings. Report the final commit and check results.

## Delegated follow-up (GPT-6 Luna)

I pushed a follow-up to gabriel/hancho PR #18 to wait for already-running test hosts from older checkouts. Monitor the new head through completion, including both GitHub Actions jobs. Fix and push any failures caused by these changes, then check the latest head again. Do not merge or publish releases.

## Follow-up prompt

> I pushed a follow-up to gabriel/hancho PR #18 to wait for already-running test hosts from older checkouts. Monitor the new head through completion, including both GitHub Actions jobs. Fix and push any failures caused by these changes, then check the latest head again. Do not merge or publish releases.
