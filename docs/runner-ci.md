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
files in place so all contenders lock the same files. CI gives each XCTest
two minutes by default and bounds the entire Xcode test invocation at five
minutes, with 30 seconds for shutdown. The staging helper stays outside that
timeout so it can restore the Debug app even if Xcode hangs.

Download **hancho-ui** from the Actions run for seven days. It contains PNGs
of synthetic windows from the test process. No personal data directories,
model weights or desktop screenshots are uploaded.

## Keep the Mac queue short

PRs and branch dispatches go straight to the Mac queue. A new commit on a
PR replaces its pending run and lets the active run finish restoring the app.
For a trusted push to `main`, a Linux job waits 30 seconds, then checks every
30 seconds for unfinished Hancho PR runs by `gabriel` from this repository.
It yields for up to 15 minutes. A newer push replaces only the waiting job.
If GitHub cannot report the queue, the Mac build proceeds.

When updating dependencies together, wait for the shared component and
Fritz revisions you need. Update the project and both dependency locks in
one push so the mini tests the complete set of pins.

## Maintain the runner

Hancho uses the [shared macos-release workflow and setup guide](https://github.com/gabriel/macos-release/blob/3995cf910e8ea736017498cb14e0385cd09bafa0/docs/runner-ci.md).
The [caller](../.github/workflows/ci.yml) supplies the repository, app name
and screenshot directory. `mise ci-build` selects Xcode, verifies dependencies,
builds the app and test bundle and checks the native runtime. The shared
workflow runs `mise ci-test` under the session lock. Both commands use
SwiftDepot for Debug packages by default. To use native resolution, set
`HANCHO_SWIFT_PM=xcode` for both steps so they share the same test host.
Keep the workflow commit in sync with the [mise CLI pin](../mise.toml)
when upgrading.

Register `runner-mac-mini-hancho` only for `gabriel/hancho` with the default
labels plus `runner-ci` and `hancho-isolated-account`. Use the shared installer
from the reviewed macos-release pin to configure the LaunchAgent and job guard.
The trusted actor is `gabriel` and the caller is `ci.yml`. Keep approval for
all outside contributors enabled. Forks use GitHub-hosted macOS builds.
