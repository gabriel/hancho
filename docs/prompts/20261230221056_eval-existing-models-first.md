# Evaluate existing models first

## User

Tell me how to run the machine evals here

## Follow-up

does eval load the models using hancho cli?

## Follow-up

The macbook at /Volumes/Builds/Models/ has 1TB of models already... how to have the eval use all the existing models there first. (Maybe arg to point to remote dir and arg to skip-missing)?

## Follow-up

that volume is on a separate computer on the network.. can we set it up to get accessed?

Have:
```sh
mise eval /Volumes/Builds/Models --download
```

Run the existing ones first

## Follow-up on network access

yeah ok is the macbook... i'd rather not use SMB if possible to use another volumne sharing method

## Follow-up on starting an eval

no

## Delegated PR monitoring

Monitor the gabriel/hancho PR for codex/eval-installed-first using the pushed commit through all automatic checks including runner-ci. Diagnose any failures, fix those caused by this change, run targeted tests, commit and push needed fixes, and monitor any new head until checks pass. Retry transient infrastructure failures when appropriate. Do not merge, run model evals, transfer model weights, change network access, or launch apps locally. Report final commit, check results, run URL and any blockers. This prompt is already logged.
