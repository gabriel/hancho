# Model runtime notes for Hancho

## User request

> On the README and bottom of home page of both Hancho and Fritz, list the technical details used the run the models and harness.
>
> - llama.cpp (show version, date of library and any special optimizations we use), anything that is interesting in a technical perspective
> - Freefall for
> - Rig for harness and our customizations
> - Orchestration skill from Orca (for Fritz only)
> - etc etc

## Delegated PR monitoring

> Monitor the gabriel/hancho PR for codex/model-runtime-notes through the latest commit. Check the homepage, Worker packaging and Mac mini CI. Diagnose and fix any failures introduced by this change in the Hancho worktree only. Follow AGENTS.md, commit and push fixes and monitor each updated head again. Leave unrelated changes alone, do not merge or launch local apps, and report the PR, final SHA, run link, checks and blockers.
