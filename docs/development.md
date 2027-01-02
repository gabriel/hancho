# Developing Hancho

## Build from source

Use a Mac with macOS 15 or later, Metal, full Xcode with Swift 6.3 or later,
and [mise](https://mise.jdx.dev/).

~~~sh
mise trust mise.toml
mise install
mise setup
mise build
~~~

For the [Rust command line tool](cli.md) alone, run `mise run build-cli`
after installing the pinned tools. Use `CONFIGURATION=release mise run build-cli`
to optimize it. Keep `dist/hancho` beside `dist/hancho-memory` for hardware
filters and diagnostics. A normal app build also stages and signs both
executables in `Hancho.app/Contents/Helpers`.

For [GUI tests on the Mac mini](runner-ci.md), push your branch and run
`mise test` or follow the automatic pull request checks.

If mise reports missing tools after a pull, run `mise install` again to
install the versions pinned in `mise.toml`.

`mise dev-open` and the local app tests in `mise test-local` run from
`~/Library/Developer/Hancho/Debug/Hancho.app`. All checkouts share this path
and the `dev.fritz.Hancho.debug` bundle identifier. Each checkout keeps its own
chats, catalog cache and build products. The installed `dev.fritz.Hancho` app
can stay open.

Only one checkout can use Hancho Debug at a time. Launches wait for an active
test run to finish. Running `mise dev-open` again restarts your checkout’s
app. Before switching checkouts or running local tests, quit Hancho Debug or run
`mise dev-quit` in the checkout that launched it. Tests temporarily swap in
the signed XCTest host and restore the previous app when they finish.

`mise build` stages and signs `dist/Hancho.app` without touching the shared app.
Debug builds use [SwiftDepot](swiftdepot.md) by default. Run
`mise build-xcode` to use Xcode for both package resolution and compilation.
`CONFIGURATION=release mise build` makes an optimized local build with Xcode.
Use the mise commands for coordinated launches. Direct Xcode launches and older
checkouts bypass the lock. If a hosted test is already running outside it, mise
waits up to two minutes before reporting that Hancho Debug is busy. Source
builds keep the production Sparkle feed disabled, including optimized builds.

[macos-release](https://github.com/gabriel/macos-release) selects the same
Apple Development certificate for the debug app and test host so macOS can
[recognize rebuilt apps](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements).
For multiple certificates, set `HANCHO_CODE_SIGN_IDENTITY` to an exact name or
fingerprint from `security find-identity -v -p codesigning`, or save it on one
line in `~/.config/hancho/debug-signing-identity` or the shared
`~/.config/macos-release/debug-signing-identity` (in that order, respecting
`XDG_CONFIG_HOME`). Only sign trusted checkouts. macOS may ask again for a new
resource or identity. CI, Macs without a development certificate and optimized
local builds default to ad hoc signing. Set `HANCHO_CODE_SIGN_IDENTITY=-` to
request it explicitly. Ad hoc signatures may cause repeated permission prompts.

On the [configured release Mac](releases.md), `mise run beta` or
`make beta` builds, notarizes and publishes the next beta from the clean
tip of `origin/main` with [fresh GitHub dependencies](releases.md#beta-libraries).
Use `mise build-beta` to compile the same library selection locally without
publishing. Each app build prints GitHub versions, commits, UTC dates and
commit titles. Read the report again with
`cat dist/Hancho.app/Contents/Resources/Libraries.txt`.
Run `mise test-release` after setup to test the workflow without credentials or uploads.

Downloads default to `~/Models`. Hancho saves conversations and model choices
in a separate SQLite database under `~/Library/Application Support/Hancho`.
Debug builds use a database per checkout. Set `HANCHO_MODELS_DIR` and
`HANCHO_DATA_DIR` before `mise dev-open` to use isolated directories. The model folder
override takes precedence over Settings for that session.

This version starts with a fresh `-chat.sqlite` database. Older databases
stay on disk. Downloaded model files stay in their existing folder.
Reopen any separately imported GGUF you want to use.

### Debug builds with SwiftDepot

`mise install` downloads the pinned [SwiftDepot CLI](https://github.com/gabriel/swift-depot)
for Apple Silicon and checks its SHA-256. `mise setup`, `mise build`,
`mise dev-open` and Debug test builds share SwiftDepot's private package
directory for this worktree. After the first Xcode build, Hancho can reuse
compiled Swift packages and the Rust runtime across worktrees. It compiles
Swift edits directly and signs the app on every build. Xcode still compiles
the test host.

Set `HANCHO_SWIFT_PM=xcode` to opt out for any of those commands, for example
`HANCHO_SWIFT_PM=xcode mise dev-open`. To opt out for the whole shell, run
`export HANCHO_SWIFT_PM=xcode`. Run `unset HANCHO_SWIFT_PM` to restore the
default. Betas and distribution builds always use Xcode.

The advisory GitHub update column can be five minutes old. Run
`HANCHO_SWIFTDEPOT_REFRESH=1 mise build` to refresh it or
`mise benchmark-swiftdepot -- --signed` to compare full builds and edits.

## Components and tests

Hancho uses [Swift Component Catalog](https://github.com/gabriel/swift-component-catalog)
for chat, Markdown, Local Models and update controls. Run `mise dev-open` in
the catalog repository to explore these components with sample data.

The Xcode project and Cargo manifest pin the same public Fritz revision for
state, updates and inference. The Swift graph, Fritz and Hancho's CLI use
the same [model catalog](https://github.com/gabriel/model-catalog) revision.
A sibling checkout is unnecessary.

| Library | Responsibility |
| --- | --- |
| `FritzChatUI` | Transcript, composer, model picker, Local Models window and dialogs |
| `ModelCatalogTypes`, `ModelCatalogUpdates` and `model-catalog` | Model specifications, benchmark references, chat checks, hardware measurements, cache estimates, signed updates and the in-process chat selection |
| `FritzChatCore` | Chat history, model metadata, hardware and reasoning options |
| `FritzChatMarkdown` | Selectable Markdown rendering with offline attachment handling |
| `FritzState` | SQLite connections, transactions and migrations |
| `FritzUpdates` | Sparkle lifecycle and update policy |
| `FritzUpdateUI` | Channel picker, automatic-check switch and menu command |
| `swift-settings-ui` | Native macOS Settings sidebar, forms and rows |
| `fritz-gguf` with `chat-catalog` | In-process inference, memory fitting, resumable downloads and public GGUF imports |

Keep common presentation in the [component package](https://github.com/gabriel/swift-component-catalog/tree/02d7fc790c0522fa386e3d15660ef0aa62b133f7/Sources).
Hancho owns its scenes, app state, schema and narrow Swift-to-Rust interface.
Only in-process chat weights appear in its catalog. No model files ship in the app.

- `mise check` checks the shared macos-release workflow and CLI pins, the Swift
  component revision, the Fritz and model catalog pins, the chat-only Rust
  feature, formatting and Clippy.
- [`mise eval --version=2`](../scripts/evals/README.md) checks installed GGUFs on this Mac
  with the release library and saves hardware-linked reports under `dist/evals/`.
  Use `mise eval --version=2 --download --plan` to preview a full sweep before downloading weights.
- [`mise eval-import /path/to/reports`](../scripts/evals/README.md#import-reports-from-another-mac)
  imports another Mac’s JSON reports into the evals page and the sibling
  `model-catalog` checkout. Add `--dry-run` to preview changes to both.
- Run `mise exec -- scripts/with-build.sh cargo test --locked` for Rust tests.
  After a CLI build, run `mise exec -- scripts/with-build.sh python3 -B Tests/Clients/cli.py dist/hancho`.
  The same tests exercise the signed app helper on the Mac mini. They use
  temporary directories, a synthetic GGUF and a private ephemeral API port.
- Maintainers can run `mise test`, `make test` or **Run and Test on Mac mini**
  in Codex after committing and pushing. The command uses GitHub CLI to join
  or start [CI on the Mac mini](runner-ci.md) as `runner-ci`. It launches
  and quits the app, runs the full suite and saves the test windows in the
  `hancho-ui` artifact. You can keep your local Hancho Debug open.
- `mise build-tests` compiles the test bundle without launching it.
  `mise test-local` runs the Rust, script and hosted macOS tests on your Mac.
  The tests create a tiny synthetic GGUF, use isolated data and capture only
  the test window under `dist/hancho-ui`.
- Regenerate the project with `mise exec -- xcodegen generate` after editing
  `project.yml`. When upgrading Fritz, update its Swift and Rust revision pins
  and match the component revision in Fritz’s `Package.swift`. Regenerate,
  run `mise exec -- scripts/with-build.sh scripts/build-app.sh --resolve` and
  review both lockfiles. Keep the llama.cpp revision in `mise.toml` aligned
  and record its SHA, UTC commit date and subject in `scripts/llama-commit.txt`
  for offline builds.
- Regenerate the macOS icon with `scripts/icon.sh` using librsvg and iconutil.
- Build products live in a checkout-specific directory under
  `$BUILDS_ROOT/Machine/Hancho` (default `~/Builds/Machine/Hancho`).
  `HANCHO_BUILD_ROOT` overrides the Hancho root.

## Website

[hancho.app](https://hancho.app) uses Cloudflare Workers Static Assets and
a private R2 bucket for the signed Sparkle feed and disk images. Search and
filtering happen in the browser. The app works independently of the website.

The [GGUF chat checks](https://hancho.app/evals#checks) show the actual answer
or load outcome for each tested quantization. The [run schema](../website/public/evals/chat-checks.schema.json)
identifies the test, machine, engine revisions and ordered GGUF files.
The separate [paired benchmarks](https://hancho.app/evals#comparison) measure
load time, time to first token, output speed and system memory for Hancho and
Ollama on an M4 Pro Mac mini. Both tables use the [recorded trials](../website/public/evals).
See the [runner instructions](../scripts/evals/README.md) to repeat them locally.
CI checks the data and tables without downloading models or running inference.

The homepage reads the size from a HEAD request to the beta download. With
Node 24 in `website/`, run `npm ci --ignore-scripts`, `npm test` and `npm run build`.
The catalog runs on a separate Worker in production. Homepage builds are independent of Xcode, Rust
and model data. The four lossless WebP previews use synthetic captures from
the [Mac mini’s hancho-ui artifact](runner-ci.md). Use `variants-glimmer`
for the model list, `families-qwen-versions` for families, `conversation-ocean` for
chat and `menu-overview` for the menu bar.

The [README](../README.md) uses the same files in `website/public/`. When
replacing them, check the dimensions and captions in `website/public/index.html`.

After CI passes on `main`, the [automatic beta](releases.md#publish-the-next-beta)
deploys the Worker and static assets with the release Mac’s Wrangler credentials.
PR checks only test and package the site. If the beta stops before deployment,
an authorized maintainer can run `npm run deploy` in `website/` from a clean,
tested `origin/main` checkout with Wrangler signed in to the account for
hancho.app. The configuration binds only the apex domain and disables
public preview URLs. Keep credentials outside the checkout.

The self-hosted DM Sans and Fraunces files come from Fontsource variable
packages 5.3.1 and 5.3.2 respectively. Their SIL Open Font Licenses are in
`website/public/fonts/`.

## Catalog updates

The shared catalog supplies [MLX and Safetensors downloads](https://github.com/gabriel/model-catalog/blob/main/docs/catalog.md#update-hancho-directory-downloads)
alongside GGUF. Each directory pins a Hugging Face revision, file sizes and
SHA-256 checksums. Hancho requests size-only transfers and publishes the first weight last. Swift
checks every expected file before offering **Use Model**. Adding a compatible
model or changing its metadata only requires publishing a new signed catalog.
Use a new ID for changed files to preserve existing installations and chats.

To exercise a real download and chat, run
`HANCHO_TEST_PIN=mlx-qwen3-0.6b-4bit mise exec -- scripts/with-build.sh cargo test --locked --lib checkpoints::tests::download_and_chat -- --ignored --nocapture`.
The filter matches part of an ID. Omitting it downloads all eight snapshots
in turn (about 12 GB total). Each temporary folder is removed after its test.

The [model catalog](https://hancho.app/catalog), [JSON list](https://hancho.app/models.json)
and catalog assets publish automatically from [gabriel/model-catalog](https://github.com/gabriel/model-catalog).
One tested release serves both Hancho and Fritz. Hancho's page uses the same
chat selector as `fritz_gguf::catalog::CHAT_MODELS`. The shared client checks
[the shared SQLite database](https://hancho.app/catalog/v2.sqlite) with conditional
requests. Swift and Rust independently verify the Ed25519 signature before opening
the database read-only. Both check the schema and version and select Hancho’s
GGUF, MLX and Safetensors models. The runtime switches pins on its serial queue after current
work finishes. It retains the loaded model and never changes user-opened files.

The app saves accepted releases beside the chat database. Offline it uses the
last verified release or its bundled chat catalog. Changes that need a newer
engine or a different feed schema still require an app update. See
[publishing and recovery](https://github.com/gabriel/model-catalog/blob/main/docs/publishing.md).
