# Building Hancho with SwiftDepot

Hancho installs [SwiftDepot](https://github.com/gabriel/swift-depot) through
mise. The [tool pin](../mise.toml) specifies the version and SHA-256 of the
[Apple Silicon archive](https://github.com/gabriel/swift-depot/releases/tag/v0.1.0).
Run `mise install` after a pin change and check the CLI with
`mise exec -- swiftdepot --version`. Cargo still builds Hancho's native runtime.

## Build Hancho

From the repo root after `mise install`, run any of these commands.

```sh
mise setup
mise build
mise build-tests
```

`mise build` restores dependencies and stages the signed
`dist/Hancho.app` without opening it. Setup, development
launches and Debug test builds use the same package directory.

Run `mise build-xcode` or `HANCHO_SWIFT_PM=xcode mise build` to use Xcode
for resolution and compilation. The environment variable also works with
`mise setup`, `mise dev-open` and `mise build-tests`. Use the same setting for
building and running the test host so both commands use the same DerivedData.

Local Release builds default to Xcode. To request SwiftDepot restoration
explicitly, use `mise build-swiftdepot` or `HANCHO_SWIFT_PM=swiftdepot`.
Beta library updates and distribution builds always take the native path.
All locked Xcode invocations keep `-onlyUsePackageVersionsFromResolvedFile`.

## Package restore

The [restore script](../scripts/swiftdepot_restore.py) runs the installed CLI
with `--json` under the checkout's build lock. SwiftDepot verifies pinned Git
revisions and binary artifacts and uses Xcode to validate new package graphs.
See [SwiftDepot's JSON interface](https://github.com/gabriel/swift-depot/tree/v0.1.0#json-interface)
for the schema and the [CLI README](https://github.com/gabriel/swift-depot/tree/v0.1.0)
for standalone Swift packages and restore limitations.

Hancho validates schema version 1, the private package directory and the
dependency fingerprint. It writes the result to `swiftdepot.json` in the
worktree's DerivedData directory. Xcode receives the directory through
`-clonedSourcePackagesDirPath`. The build adapter keys compiled dependencies
by fingerprint so another worktree can reuse them at a different path.
A failed restore or invalid result stops the build.

## Signed Debug builds

The [Hancho build adapter](../scripts/swiftdepot_build.py) uses three paths.

| Inputs | Work performed |
| --- | --- |
| New dependency or native inputs | Xcode builds the app and Cargo static library. Hancho saves the unsigned bundle, Swift package objects, module interfaces, Sparkle development framework and native library under a per-key lock. |
| New worktree or edited Swift sources | The incremental Swift driver compiles Hancho's app sources. Clang links those objects with the verified package and runtime products. |
| Same checkout and sources | Verify and reuse the matching unsigned app. |

The cache key covers the validated graph, Xcode project and scheme, SDK,
architecture, Rust toolchain, Cargo manifests, native and llama.cpp sources,
bridge, app resources, source names and build scripts. Swift source contents
and paths select the app within a checkout. The first direct Swift compile
in a worktree may compile all app files. Later edits use the driver's
incremental dependency information. If a source changes with a preserved
timestamp or a compile is interrupted, Hancho discards its private Swift
object directory. Failed compiles and links stop the build.

Every successful build still stages a separate app, embeds its checkout ID,
copies licenses, checks Git revisions, signs Sparkle and the app, and verifies
the signature. Only the advisory upstream update column can use a five-minute
cache in Debug. Run `HANCHO_SWIFTDEPOT_REFRESH=1 mise build` to
refresh it. Beta builds always check live revisions before signing.

This adapter implements Hancho's Debug settings and links the objects from
Xcode's own link file list. Changes to the supported settings, frameworks
or script phases select the Xcode path until the direct compiler arguments
have been reviewed. SDK or toolchain overrides may also select Xcode.
Use `HANCHO_SWIFTDEPOT_BUILD=xcode mise build` to restore packages
with SwiftDepot and compile with Xcode. This is useful for debugger sessions
that need the original dependency source paths. Tests, local Release and
distribution builds keep Xcode compilation.

## Storage and recovery

The shared store defaults to `$HANCHO_BUILD_ROOT/swiftdepot`.
`HANCHO_BUILD_ROOT` defaults to `${BUILDS_ROOT:-$HOME/Builds}/Machine/Hancho`.
Set `HANCHO_SWIFTDEPOT_CACHE` to an absolute path to isolate it. The
store contains sources, extracted artifacts, graph
receipts, `CompilationCache.noindex`, advisory updates and `HanchoDebug`.
The latter contains the compiled products and compiler-managed SDK module
caches. A Debug entry is roughly 490 MiB before APFS block sharing.
Worktree-specific files live under
`worktrees/<checkout-key>/DerivedData-swiftdepot`. Xcode-only builds use
`worktrees/<checkout-key>/DerivedData`.

An online restore can refetch evicted Git pins and ask SwiftPM to recover
missing binary artifacts. If a digest differs, the installer leaves the
affected files in place. Inspect the path in the error and move that directory
aside before retrying. To reclaim space when builds have stopped, remove
only the disposable SwiftDepot directories after saving any edits. There is no
background eviction of the source, graph or Debug product stores.

## Reproduce the timings

```sh
mise benchmark-swiftdepot
mise benchmark-swiftdepot -- --runs 3 --build
mise benchmark-swiftdepot -- --runs 3 --signed
```

Use `--signed` for end-to-end app development. It creates disposable worktrees
at the current commit, uses a separate build directory for each path and
rotates their order. Each path gets one unmeasured warmup. There is no
separate setup command. Each round measures a fresh build, a no-change repeat
and two Swift edits. It compares `mise build-xcode` (`xcode`), SwiftDepot
restoration with Xcode compilation (`swiftdepot+xcode`) and the default
`mise build` (`swiftdepot`). It checks the signed bundle, app
identity, pinned revisions, report and edited text in the executable. A
measured SwiftDepot build must actually reuse the compiled dependencies. The
benchmark leaves the current checkout and its staged app alone.

The output includes elapsed seconds for each phase. For a single build, use
`HANCHO_BUILD_PROFILE=1 mise build` to emit phase markers. To isolate
the effect of caching GitHub data, set `HANCHO_SWIFTDEPOT_REFRESH=1` on the
benchmark command.

### Dependency restore and unsigned Xcode control

Each path gets one unmeasured warmup and fresh package and DerivedData
directories per sample. The order rotates. The native baseline runs locked
Xcode resolution with remote updates skipped. The SwiftDepot measurement includes
offline restore and validation of the JSON result. A failed command, changed lockfile, incorrect Git HEAD,
missing Sparkle artifact or missing executable stops the run.

With `--build`, each sample also builds the same unsigned Debug target with
a warm Cargo target directory. The `xcode+cache` control uses native resolution
with [Xcode compilation caching](https://developer.apple.com/documentation/xcode/build-settings-reference)
enabled. It and SwiftDepot each get a separate, initially empty compilation cache.
Compare them to isolate restoration from the effect of compiler caching.
Build timings include Xcode's graph checks and exclude staging, signing and
the upstream library report. Totals are medians of paired sums. This unsigned
control always uses Xcode. It excludes the Debug product cache. The first
SwiftDepot build on a machine also pays for Git fetches, native graph validation
and creation of the compiled products.
