# Mac mini CI

## Run a pushed change

Sign in to GitHub CLI with access to run Actions on `gabriel/hancho`.
From a clean checkout, run `mise test` or `make test`. Codex offers the
same command as **Run and Test on Mac mini**.

The command follows a running check for the pushed branch and commit, or
dispatches [Hancho CI](../.github/workflows/ci.yml) on that branch. It prints
the run link and waits for the workflow. A detached checkout must match
`main`. An outdated branch, a skipped GUI test or a build on a GitHub-hosted
Mac cannot satisfy the remote test command.

The mini compiles the app and test bundle and runs the Rust and script tests
before taking the same `~/Library/Caches/runner-mac-mini-session.lock` used by
Fritz. Under that lock, it opens the signed Debug app at
`~/Library/Developer/Hancho/Debug/Hancho.app`, checks for a successful launch
with a fresh database, quits it and runs the hosted XCTest suite. Hancho's
own app lock protects the swap to the test host and back. Leave both lock
files in place so all contenders lock the same files. New pushes replace a
pending run and let the active run finish restoring the app.

Download **hancho-ui** from the Actions run for seven days. It contains PNGs
of synthetic windows from the test process. No personal data directories,
model weights or desktop screenshots are uploaded.

## Maintain the runner

1. Keep approval required for **all outside collaborators** on this public
   repository. Review workflow changes before approving fork runs. External
   PRs use GitHub-hosted macOS for compilation and package checks. Only the
   owner’s same-repository PRs, pushes to `main` and manual branch runs use
   the mini. See [GitHub’s self-hosted runner guidance](https://docs.github.com/en/actions/reference/security/secure-use#hardening-for-self-hosted-runners).
2. Sign in graphically as the standard macOS user `runner-ci`. Use a
   repository-scoped Apple Silicon runner named `runner-mac-mini-hancho`
   with the default labels plus `runner-ci` and `hancho-isolated-account`.
   Give it a separate installation and work directory. Keep this account
   free of personal signing keys. CI signs ad hoc.
3. Install a reviewed copy of [the job guard](../scripts/runner-ci-guard.sh)
   in the runner installation outside the checkout. Configure the
   [job-start hook](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/run-scripts)
   to use that copy. Review and reinstall it manually when changing the
   workflow name, repository or trust rules.
4. After `./svc.sh install`, set `SessionCreate` to false in the LaunchAgent
   to inherit the graphical login. Under `EnvironmentVariables`, set
   `ACTIONS_RUNNER_HOOK_JOB_STARTED` to the absolute guard path. Use separate
   absolute paths under `~/Library/Caches/hancho-ci` for `BUILDS_ROOT`,
   `MISE_DATA_DIR` and `MISE_CACHE_DIR`. This keeps builds and toolchains
   on the internal disk without requiring removable-volume access.
   Load the agent in the user's GUI domain. Confirm the runner is online
   and run `mise test` from a pushed branch.
