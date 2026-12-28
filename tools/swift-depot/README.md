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

The installer leaves modified workspaces in place and prints the affected
path. Move that graph directory aside before retrying. To start over, choose
a new cache and build root together. To reclaim space when builds have stopped,
remove only the disposable Depot directories after saving any edits. There is
no background eviction of the source or graph stores.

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

Both paths get one unmeasured warmup and fresh package and DerivedData
directories per sample. The order alternates. The native baseline runs
locked Xcode resolution with remote updates skipped. Depot times the wrapper
and restore. With `--build`, each sample then builds the same unsigned Debug
target with a warm Cargo target directory. This includes Xcode's own graph
loading. It excludes staging, signing and the upstream library report. A failed
command, changed lockfile, incorrect Git HEAD, missing Sparkle artifact or
missing executable stops the run. Totals are medians of paired sums.
