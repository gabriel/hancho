# SwiftDepot

SwiftDepot is Hancho's default installer for locked Swift packages in Debug
builds. The Rust CLI shares a cache across Git worktrees and uses the existing
Xcode project, Swift manifests and pins.

## Build Hancho

From the repo root after `mise install`, run any of these commands.

```sh
mise setup
mise build
mise build-tests
```

`mise build` builds the `swiftdepot` CLI as needed, restores dependencies and
stages the signed `dist/Hancho.app` without opening it. Setup, development
launches and Debug test builds use the same package directory.

Run `mise build-xcode` or `HANCHO_SWIFT_PM=xcode mise build` to use Xcode
for resolution and compilation. The environment variable also works with
`mise setup`, `mise dev-open` and `mise build-tests`. Use the same setting for
building and running the test host so both commands use the same DerivedData.

Local Release builds default to Xcode. To request SwiftDepot restoration
explicitly, use `mise build-swiftdepot` or `HANCHO_SWIFT_PM=swiftdepot`.
Beta library updates and distribution builds always take the native path.
All locked Xcode invocations keep `-onlyUsePackageVersionsFromResolvedFile`.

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
5. For a new build, pass the private directory to Xcode using
   `-clonedSourcePackagesDirPath`. Xcode checks the graph and has its own
   compilation cache. Cargo builds the native runtime. Hancho can reuse those
   compiled products on subsequent local Debug builds.

The CLI consumes existing locks. Use native SwiftPM or Xcode for version
selection and updates. The installer supports v2/v3 locks with HTTPS Git pins
and SwiftPM's v7 workspace layout, tested with Xcode 27.2 and Swift 6.4.2.
The layout is an implementation detail. An unsupported format, registry pin,
mirror configuration, submodule or mismatched workspace should be investigated
with the native path. Packages that need tags or full history, local overrides
or manifests that vary with external files or environment variables should use
native resolution. Only use trusted projects and a trusted, single-user cache.

## Signed Debug builds

The [Hancho build adapter](../../scripts/swiftdepot_build.py) uses three paths.

| Inputs | Work performed |
| --- | --- |
| New dependency or native inputs | Xcode builds the app and Cargo static library. SwiftDepot saves the unsigned bundle, Swift package objects, module interfaces, Sparkle development framework and native library under a per-key lock. |
| New worktree or edited Swift sources | The incremental Swift driver compiles Hancho's app sources. Clang links those objects with the verified package and runtime products. |
| Same checkout and sources | Verify and reuse the matching unsigned app. |

The cache key covers the validated graph, Xcode project and scheme, SDK,
architecture, Rust toolchain, Cargo manifests, native and llama.cpp sources,
bridge, app resources, source names and build scripts. Swift source contents
and paths select the app within a checkout. The first direct Swift compile
in a worktree may compile all app files. Later edits use the driver's
incremental dependency information. If a source changes with a preserved
timestamp or a compile is interrupted, SwiftDepot discards its private Swift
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
Set `HANCHO_SWIFTDEPOT_CACHE` to an absolute path to isolate it. The wrapper
reuses `bin/<hash>/swiftdepot` when the CLI source, lockfile and compiler
match. The store also contains sources, extracted artifacts, graph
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

## Use with a standalone Swift package

Supply a package directory with both `Package.swift` and `Package.resolved`.
Run these commands in the Hancho checkout, replacing the example path with a
trusted package. The private directory is the only stdout output of a successful
restore. Pass the same scratch path to the native consumer.

```sh
package=/absolute/path/to/package
scratch="$(scripts/swiftdepot.sh --scratch "$package/.build/swiftdepot" package "$package")" &&
  swift build --package-path "$package" --scratch-path "$scratch" --force-resolved-versions
```

Add `--offline` before the `package` or `xcode` subcommand to require a warm
restore. This flag applies to the installer. Bootstrapping the tool, Cargo,
Xcode builds and Hancho's upstream version report can still use the network.
Use `scripts/swiftdepot.sh --help` for the CLI options.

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
Xcode resolution with remote updates skipped. SwiftDepot times the wrapper and
offline restore. A failed command, changed lockfile, incorrect Git HEAD,
missing Sparkle artifact or missing executable stops the run.

With `--build`, each sample also builds the same unsigned Debug target with
a warm Cargo target directory. The `xcode+cache` control uses native resolution
with [Xcode compilation caching](https://developer.apple.com/documentation/xcode/build-settings-reference)
enabled. It and SwiftDepot each get a separate, initially empty compilation cache.
Compare them to isolate restoration from the effect of compiler caching.
Build timings include Xcode's graph checks and exclude staging, signing and
the upstream library report. Totals are medians of paired sums. This unsigned
control always uses Xcode. It excludes the Debug product cache. The first
SwiftDepot build on a machine also pays for the Rust CLI build, Git fetches,
native graph validation and creation of the compiled products.
