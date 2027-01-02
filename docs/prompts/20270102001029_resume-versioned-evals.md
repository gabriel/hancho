# Resume versioned evals

## User

I want evals to be able to be restarted and resumed unless things changed enough to warrant a new version in which case start over, but force a confirmation argument specifying the version

always specify version

make it an arg not a param i guess?

nevermind.. make it param like --version=1

what do we do with previous runs that don't have this resume.. i dont want to overwrite results and i want to retry the ones that failed to load

if there was no version (old code) then allow a resume with a version 1

## Delegated PR monitoring

Monitor the versioned-resume head of Hancho PR #102 through completion. Follow AGENTS.md, fix and push failures caused by this change, and report final checks and commit. Do not merge.


Monitor the positional version update to Hancho PR #102 through completion. Follow AGENTS.md, fix and push failures caused by this change, and report final checks and commit. Do not merge.


Monitor the --version flag update to Hancho PR #102 through completion. Follow AGENTS.md, fix and push failures caused by this change, and report final checks and commit. Do not merge.


Monitor the legacy resume and load retry update to Hancho PR #102 through completion. Follow AGENTS.md, fix and push failures caused by this change, and report final checks and commit. Do not merge.

Stop monitoring #102. It merged before the latest commit. I am opening a new PR.

Monitor the new Hancho PR on codex/resume-legacy-evals with gh through completion. Follow AGENTS.md, fix and push failures caused by this change, and report final checks and commit. Do not merge.
