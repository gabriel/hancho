# Swift Depot

Swift Depot is an experimental Rust installer for locked Swift packages. It
targets the repeated setup cost of building the same project in several Git
worktrees. Hancho can try it without changing the Xcode project, the Swift
manifests, the app's Rust dependency graph, or any pins.

## Try it in Hancho

From the repo root after `mise install`, run any of these commands.

```sh
mise build-depot
HANCHO_SWIFT_PM=depot mise setup
HANCHO_SWIFT_PM=depot mise build-tests
```

`mise build-depot` is shorthand for `HANCHO_SWIFT_PM=depot mise build`. It
bootstraps the CLI, restores dependencies and stages the usual signed
`dist/Hancho.app` without opening it. The same environment variable works for
local Release builds, development launches and local test builds. Omit it or
set `HANCHO_SWIFT_PM=xcode` to return to the default. Beta library updates
and distribution builds always take the native path. Both paths keep
`-onlyUsePackageVersionsFromResolvedFile` for locked builds.

## What runs

1. Read the project's shared `Package.resolved` or a standalone Swift package's
   lockfile. Identify the graph by its lockfile and project or manifest bytes,
   scheme, toolchain version, architecture and cache format.
2. Fetch missing Git revisions in parallel, with up to six workers by default.
   Each source entry is keyed by its HTTPS origin and full commit. The store
   keeps an independent shallow checkout, including Git objects for Hancho's
   revision reports. A per-entry file lock and rename prevent concurrent
   processes from publishing partial results.
3. On the first install of a graph, seed a private SwiftPM workspace with the
   exact pins. Run locked `xcodebuild -resolvePackageDependencies` or
   `swift package resolve` so the native tool evaluates the real manifests and
   downloads and checks binary targets. Check the resulting workspace against
   the lock, fingerprint its extracted artifacts and publish a receipt only
   after success. A failed resolver stops the build.
4. On a warm install, restore from the receipt, rewrite absolute artifact paths
   and check the private files against SHA-256 digests. A hit in an existing
   worktree verifies its files in place. New worktrees get APFS copy-on-write
   clones or private copies on other filesystems. Editing one checkout cannot
   write through to a shared inode or Git alternate.
5. Pass that directory to `xcodebuild -clonedSourcePackagesDirPath` for the
   normal locked build, including Xcode's package graph checks. Enable Xcode's
   compilation cache and point it at a shared local store. The compiler decides
   which inputs are reusable. Cargo still builds the native runtime, and Hancho
   still signs the app, copies licenses and checks the library revisions.

The CLI consumes existing locks. Use native SwiftPM or Xcode for version
selection and updates. The installer supports v2/v3 locks with HTTPS Git pins
and SwiftPM's v7 workspace layout, tested with Xcode 27.2 and Swift 6.4.2.
The layout is an implementation detail. An unsupported format, registry pin,
mirror configuration, submodule or mismatched workspace should be investigated
with the native path. Packages that need tags or full history, local overrides
or manifests that vary with external files or environment variables should use
native resolution. Only use trusted projects and a trusted, single-user cache.

## Storage and recovery

By default the shared store is `$HANCHO_BUILD_ROOT/swift-depot` under
`${BUILDS_ROOT:-$HOME/Builds}/Machine/Hancho`. Set `HANCHO_DEPOT_CACHE` to
an absolute path to isolate it. The CLI binary is reused by source, lock and
compiler hash. The store also contains sources, extracted artifacts, graph
receipts and `CompilationCache.noindex`. Worktree-specific files live under
`worktrees/<checkout-key>/DerivedData-depot`. Ordinary DerivedData stays separate.

An online restore can refetch evicted Git pins and ask SwiftPM to recover
missing binary artifacts. If a digest differs, the installer leaves the
affected files in place. Inspect the path in the error and move that directory
aside before retrying. To reclaim space when builds have stopped, remove
only the disposable Depot directories after saving any edits. There is no
background eviction of the source or graph stores.

## Use with a standalone Swift package

Supply a package directory with both `Package.swift` and `Package.resolved`.
Run these commands in the Hancho checkout, replacing the example path with a
trusted package. The private directory is the only stdout output of a successful
restore. Pass the same scratch path to the native consumer.

```sh
package=/absolute/path/to/package
scratch="$(scripts/swift-depot.sh --scratch "$package/.build/depot" package "$package")" &&
  swift build --package-path "$package" --scratch-path "$scratch" --force-resolved-versions
```

Add `--offline` before the `package` or `xcode` subcommand to require a warm
restore. This flag applies to the installer. Bootstrapping the tool, Cargo,
Xcode builds and Hancho's upstream version report can still use the network.
Use `scripts/swift-depot.sh --help` for the CLI options.

## Reproduce the timings

```sh
mise benchmark-depot
mise benchmark-depot -- --runs 3 --build
```

Each path gets one unmeasured warmup and fresh package and DerivedData
directories per sample. The order rotates. The native baseline runs locked
Xcode resolution with remote updates skipped. Depot times the wrapper and
offline restore. A failed command, changed lockfile, incorrect Git HEAD,
missing Sparkle artifact or missing executable stops the run.

With `--build`, each sample also builds the same unsigned Debug target with
a warm Cargo target directory. The `xcode+cache` control uses native resolution
with [Xcode compilation caching](https://developer.apple.com/documentation/xcode/build-settings-reference)
enabled. It and Depot each get a separate, initially empty compilation cache.
Compare them to isolate restoration from the effect of compiler caching.
Build timings include Xcode's graph checks and exclude staging, signing and
the upstream library report. Totals are medians of paired sums. A fresh
worktree also has to compile the Rust runtime. The first Depot install on a
machine adds a tool build, Git fetches and native validation.
