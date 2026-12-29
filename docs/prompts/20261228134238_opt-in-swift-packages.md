# Opt-in Swift package manager for Hancho

## User request

[**Gust**](https://github.com/quantbagel/gust) is effectively an attempt at building the equivalent of Python's `uv` for Swift, written in Rust.

It supports:

- Existing `Package.swift` manifests
- Parallel dependency fetching
- Content-addressable global caching with hard links, like pnpm
- Binary artifact caching
- An optional `Gust.toml` manifest

It claims **4–265× faster performance** than SwiftPM.

However, I inspected its implementation and found a few caveats:

- It still invokes [`swift build`](https://github.com/quantbagel/gust/blob/main/crates/gust-build/src/lib.rs#L224) on cache misses.
- Its [benchmark script](https://github.com/quantbagel/gust/blob/main/scripts/benchmark.sh#L35) silently ignores command failures, making the performance claims questionable.
- It's a relatively immature project with 36 commits and 23 stars.

### Another particularly interesting project

[**SwifterPM by Tuist**](https://github.com/tuist/tuist/tree/main/swifterpm) is written in Swift, but specifically addresses dependency restoration across multiple Git worktrees and concurrent coding agents.

Its published warm-cache benchmarks are impressive.

| Project      | SwiftPM | SwifterPM | Speedup |
| ------------ | ------- | --------- | ------- |
| Pocket Casts | 101.05s | 0.50s     | 201×    |
| Firefox iOS  | 4.47s   | 0.42s     | 10.6×   |
| Tuist        | 33.29s  | 1.48s     | 22.4×   |
| SwiftNIO     | 1.95s   | 0.22s     | 9×      |

[Benchmark methodology and results](https://github.com/tuist/tuist/blob/main/swifterpm/README.md#benchmarks-)

These measure dependency restoration, not compilation.

### Is there room for a serious Rust replacement?

**Absolutely.** I couldn't find a mature, comprehensive Rust replacement for SwiftPM.

I'd envision something combining:

- **uv** — fast dependency resolution and installation.
- **pnpm** — globally deduplicated dependency storage.
- **Cargo** — predictable dependency management and build orchestration.
- **Bazel** — content-addressable compilation caching.
- **SwiftPM compatibility** — consume existing Swift packages without requiring ecosystem migration.

The biggest obstacle for Hancho specifically is that Xcode embeds SwiftPM internally and doesn't expose a supported replacement mechanism. Hancho currently uses that integration through `xcodebuild`.

I think there's a genuine opportunity here, particularly given how much concurrent agent development across worktrees amplifies SwiftPM's existing inefficiencies.

Come up with the best of all worlds swift package manager and use it for Hancho builds (opt in), so we can try it out. You can create a plan and then go ahead and implement it.

## Delegated PR monitoring

> Monitor the open gabriel/hancho PR for branch codex/hancho-swift-packages in /Users/local/projects/hancho-swift-packages through completion. Verify the latest PR head, website and Mac mini checks, hosted GUI tests and screenshot upload. Report the head SHA, results and run URL. Diagnose and fix any failures caused by this change, commit and push necessary fixes and monitor the updated head again. Leave unrelated changes alone. Do not merge, publish, launch apps or run GUI tests locally. This delegated prompt is already logged in docs/prompts/20261228134238_opt-in-swift-packages.md.

## Follow-up request

Profile the full Hancho build and figure out why Swift Depot is slower on signed builds and incremental rebuilds. Optimize the bottlenecks and rerun the benchmarks.

Could we replace use of xcodebuild with faster package compliation caches etc.

## Delegated monitoring after the build optimizations

> Monitor the new PR #37 head on gabriel/hancho branch codex/hancho-swift-packages in /Users/local/projects/hancho-swift-packages after the signed-build optimizations. Verify head SHA, homepage, macOS, hosted launch and XCTest results, and screenshot artifact through completion. Diagnose and fix regressions from the change, commit and push any necessary fixes and monitor the new head again. Keep unrelated changes intact. Do not merge or publish. Do not launch apps or GUI tests locally. This prompt is logged in docs/prompts/20261228134238_opt-in-swift-packages.md.

## Merge request

> merge all prs

> Include all open Hancho PRs and their dependencies

### Delegated checks for each revision

> Monitor gabriel/hancho #37 in /Users/local/projects/merge-hancho-37 through all updated PR checks. Verify the tested head and report the run link and results. Coordinate before editing. Fix related failures, commit, push to the PR branch and recheck. No merges, deployments, local app launches or GUI tests.
