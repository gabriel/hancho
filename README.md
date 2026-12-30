# Hancho

[Hancho](https://hancho.app) is a native macOS catalog and runner for GGUF
models. Compare models, download one that fits your Mac and try it in a
single chat. Other apps on this Mac can use the same loaded weights through
the optional [Local API](docs/local-api.md). One model runs inside the app using llama.cpp and Metal. Hancho
shares its composer, transcript and Local Models interface with
[Fritz](https://github.com/gabriel/fritz).

## Install

[Download the signed and notarized beta](https://hancho.app/download/beta) for
Apple silicon and macOS 15 or later. Open the disk image, drag Hancho to
Applications and open it there. [GitHub Releases](https://github.com/gabriel/hancho/releases)
has the matching disk image, SHA-256 checksum and release notes.

In **Hancho → Settings** choose **Beta** for early builds and stable releases,
or **Release** for stable versions only. A fresh install starts on the channel
you downloaded. Hancho remembers your choice across updates. Switching to Release
keeps your installed build until a newer stable version is available.

Sparkle checks for updates automatically. Turn off **Automatically Check for
Updates** to check only when you choose **Hancho → Check for Updates**.
Checking for updates contacts hancho.app without sending conversations or model
files. You can continue chatting offline.

The model catalog updates separately from the app. Hancho checks for signed
metadata at launch, when Local Models becomes active and every six hours while
the main window is open. In **Local Models**, click **Refresh Catalog** (⌘R)
to check immediately and recalculate the memory budget. Compatible new models,
hardware results and reasoning options appear automatically. The check sends
no chat text, file paths or list of installed models. Downloading weights
always requires your action.

## Start a chat

1. Choose **Browse Local Models…** or open **Models → Local Models…**.
2. Select a model, choose **Download**, then **Use Model**. If you have a
   GGUF already, open it with **Models → Open GGUF…** (⌘O).
3. Type a message in the main window and press Return.

In the model picker, type a search and press Return to select the first match.
Choose **Load** beside an installed model to select it and load it without
sending a message. The row shows progress and **Cancel** while loading,
then **Unload**. Unloading keeps the chat selection.

Right-click a model in either picker to copy its name or open its entry
in **Local Models**. Catalog models also offer **Copy Model ID**. Installed
models offer **Show in Finder** and **Copy File Path**.

Open **Models → Local Models…** to compare downloads. The highest
[**Score**](docs/local-model-discovery.md#how-the-score-works) comes first.
Expand a model with multiple variants to compare its quantizations.
Select a file to see the score source and download controls. Qwen4 35B A3B builds share the
[Artificial Analysis Intelligence Index](https://artificialanalysis.ai/models/qwen4-35b-a3b)
at Xhigh. A dash means the shared catalog has no score for that model.

Click [**Est. t/s**](docs/local-model-discovery.md#estimated-speed)
to compare models by estimated output speed on this Mac. Hover over a
value for the full range. The fastest appear first. Click again for the slowest.
**Model Status** also shows the measured speed of your last reply.

**Popularity** shows all-time Hugging Face downloads across each source
repository once per model. Hover over a count such as **3.7M** for the
exact total. Click the heading for the most downloads first. **Download** sorts by file
size. You can also sort by total or active parameters, quantization or
variant. Click a column again to reverse the order. For numeric version
ordering, choose **Version** in the sort menu.

Choose **Families** to browse by family and major version. For example,
expand **Qwen → 4.x** to see the Qwen4 builds. Collapse a version or the
whole family. Click the filter icon beside a family to compare its versions.
**All Families** restores the previous view. Shuffle reveals another matching file
in an open family or version. **Runnable** includes builds estimated to fit the
current memory budget with a shorter chat window or 8-bit cache.
Choose **For This Mac** for up to three compatible picks from different
families that passed three chat checks.

Unsloth’s Qwen4 builds include two files. Hancho downloads and verifies
both together. Keep the numbered files in the same folder.

Click a row for details and **Download**. Click it again, use the disclosure
arrow or press Escape to hide the details. Downloads continue with a small
progress bar. Expand the row to see transfer speed, estimated time remaining
and **Stop Download**.

**Use Model** selects the model for this chat. **Load Model** also loads it
into memory right away, without sending a message. You can also import a
public, single-file GGUF from Hugging Face or use **Models → Open GGUF…**
to open one in place.

In **Hancho → Settings → General**, choose **System** to follow macOS or
select **Light** or **Dark** for Hancho. The theme sets the accent color
and gives your messages and the composer the same background.

In **Hancho → Settings → Models**, choose the folder for downloads and
Hugging Face imports. Hancho looks for catalog models in that folder immediately.
Existing files stay where they are. Choose **Reset** to return to `~/Models`.

**New Chat** (⌘N) archives the conversation and its draft. The fresh chat
keeps your model and reasoning level. Empty, untitled chats are skipped.
While a response is running, let it finish or stop it with Command–Period before
starting or restoring a chat. The **Chat** menu lets you rename or
permanently delete the current chat.

In **Hancho → Settings → Archived Chats**, search by title, restore a chat
or delete it permanently. Restoring a chat archives the current one and
brings back the saved messages, draft and model choice. Hancho permanently
removes archived chats after **30 days** by default. Enter a different
number of days and choose **Apply** to change this. The clock starts when
the chat enters the archive. Cleanup runs on launch, when Hancho becomes
active, when you open the archive and hourly while running.

Use **Archived Models** in the Local Models toolbar or on the [catalog page](https://hancho.app/catalog)
to find older versions. Installed models stay in the main list and chat picker
until you remove the files.

Search Local Models or the web catalog for **M2 Pro** to find downloads
verified on a 32 GB Mac. **Test** shows the lowest estimated system memory
available during a recorded chat on matching hardware. Expand a model for
the tested window, app, KV cache and starting memory.

**Likely fits** checks the estimated weights and cache against the memory
available to chat. The catalog shows the estimated model budget beside the
Mac’s installed RAM. It accounts for other apps and Metal and uses at most
75% of installed RAM. **Less context** means a shorter window may help.
**May fit** means closing other apps may make room for the weights.
**Low memory** means there is no budget left after reserves, or the weights
alone would exhaust the Mac’s maximum model budget. The current estimate
takes precedence over a past test.

With no model loaded, the chat toolbar shows the percentage of RAM that’s
free or cached. Click it to see unused RAM, caches, apps you can close and
other memory macOS could recover through compression or swap. **Details**
also shows disk space used for swap.

When a model is loaded or generating, the toolbar follows your
[menu bar](#memory-in-the-menu-bar) readings, even if the menu bar item
is off. By default it shows free RAM, model buffers and context size.
Click for the same **Overview** and **Details** cards, including GPU limits,
swap activity and prompt reuse. Click the info button beside the model for
batch sizes, cache precision, time to first visible text and output tokens
per second. **Recover Memory…** is available with or without a model.

If a load fails, the summary keeps the model name and any measured shortfall
until the next attempt or app exit. A warning or critical peak stays visible
even if pressure has since returned to normal.

Hancho aims for 32,768 tokens in a new chat. A foreground retry starts
with a minimum of 4,096 tokens, capped at the model limit. After loading
weights it measures free and cached memory and Metal again and fits the
largest window it can within both budgets. For a long conversation it can
grow to the model’s limit or 262,144 tokens, whichever is lower. When the
earlier messages still match and there’s room, Hancho moves the previous
tokens into the larger window. Otherwise it releases the old model and
processes the full history again. Hancho automatically chooses the context
window, working batch and KV cache precision, including 8-bit when needed.
**Context** shows token counts in the catalog and the active cache mode
when a model is loaded.

Between replies, Hancho can shrink the window when memory runs low and
grow it again when there’s room. It keeps the weights loaded. Shrinking
clears the prompt cache, so the next reply processes the saved chat again.
**Details** reports whether the window grew or shrank.
[How idle resizing works](docs/unified-memory.md#when-the-window-changes-between-replies)
explains when Hancho waits and how much space it leaves for macOS.

If the minimum window exceeds the budget, Hancho reports the limiting resource
and estimated shortfall. See [how to check memory on a Mac](docs/unified-memory.md)
for a read-only diagnostic and real model runs. If macOS signals critical memory pressure, Hancho stops
inference and unloads the model. An unanswered prompt returns to the composer
unless you’ve already started a new draft. See [local inference measurements](docs/local-inference.md)
for the memory budgets and Qwen4 results.

Chat runs locally. Explicit model searches on Hugging Face, imports and downloads
require a network connection. Replies cannot automatically load image attachments.
A link you click can open in your browser. Hancho has no account setup or
built-in agent. The Local API can return function calls to a connected app.
Only that app can decide whether to run them.

## Use the running model from another app

Open **Settings → Local API** and turn on **Enable on this Mac**. Load a
model, create a key for each client and copy the model ID. OpenAI Chat
Completions and stateless Responses clients use `http://127.0.0.1:11437/v1` by default. Ollama clients
use `http://127.0.0.1:11437` and must support a bearer header. Both share one
in-process model with chat. API messages stay out of chat history. Settings
shows whether the loaded model supports [client-side tool calling](docs/local-api.md#call-functions-from-a-client).

For [Codex desktop and CLI](docs/local-api.md#connect-to-codex), choose
**Settings → Local API → Connect to Codex**. Select Hancho in Codex desktop
or copy the CLI command shown in Settings, usually `codex --profile hancho --no-daemon`.
Codex controls your defaults and preferences after setup. **Disconnect** revokes
access and leaves those settings in place. Codex runs approved tools and sends
the results back to the loaded model.

The listener is off by default. Closing the window leaves it running until
you turn it off or quit Hancho. See the [connection guide and compatibility
table](docs/local-api.md) for examples, limits and troubleshooting.

## How Hancho runs a model

The Swift app calls [Hancho’s Rust runtime](native/src/lib.rs) through a C
interface. The runtime keeps one model loaded between messages and runs
inference in the app process. [Cargo.toml](Cargo.toml) pins the version of
[fritz-gguf](https://github.com/gabriel/fritz/tree/main/native) that Hancho uses.

- **Inference.** Hancho links [llama.cpp b13810](https://github.com/ggml-org/llama.cpp/releases/tag/b13810)
  (December 29, 2026) with CPU support and embedded Metal shaders for the GPU.
- **Memory.** The runtime tries standard precision first. It can reduce the
  physical batch from 512 to 128 tokens or use an 8-bit key/value (KV) cache
  with Flash Attention to fit a longer conversation.
- **Follow-ups.** When the next prompt starts with the same tokens, Hancho
  reuses the cached work for both your messages and the model’s replies.
  In [nine short follow-ups](docs/local-inference.md#follow-up-performance)
  with Qwen4 35B-A3B IQ3_XXS on a 32 GiB M2 Pro, reply reuse cut median time
  to first visible text from **448 ms to 327 ms** with standard precision
  and thinking off.

## Memory in the menu bar

Click the memory chip in the macOS menu bar to see **Overview** or **Details**.
The default readings are free and cached memory, loaded model buffers and the
current context window. The last two appear when a model is loaded.
Open **Details → Customize** to choose readings and drag them into order.
Use **⌘Z** to undo a layout change. Right-click a reading to hide it.

Choose **Recover Memory…** here or in the chat toolbar’s memory popover
to see [what you could free](docs/menu-bar.md#recover-memory). The bar
compares unused and cached RAM now with the estimated share available after
recovery. Review apps and groups of jobs, then confirm which ones to close.

Open **Memory Settings** from the gear or press **⌘,** in the panel. Choose
how much fits in the menu bar, switch between used and remaining amounts,
set a global shortcut and opt in to alerts. Thresholds affect the display
and notifications only. macOS pressure and the model's memory limits stay
independent. Turn the menu bar item off or on in **Hancho → Settings → Menu Bar**.
See the [menu bar guide](docs/menu-bar.md) for shortcuts, privacy and how
to interpret each reading.

## Build from source

Use a Mac with macOS 15 or later, Metal, full Xcode with Swift 6.3 or later,
and [mise](https://mise.jdx.dev/).

~~~sh
mise trust mise.toml
mise install
mise setup
mise dev-open
~~~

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
Debug builds use [SwiftDepot](docs/swiftdepot.md) by default. Run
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

On the [configured release Mac](docs/releases.md), `mise run beta` or
`make beta` builds, notarizes and publishes the next beta from the clean
tip of `origin/main` with [fresh GitHub dependencies](docs/releases.md#beta-libraries).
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

## Development

Hancho uses [Swift Component Catalog](https://github.com/gabriel/swift-component-catalog)
for chat, Markdown, Local Models and update controls. Run `mise dev-open` in
the catalog repository to explore these components with sample data.

The Xcode project and Cargo manifest pin the same public Fritz revision for
state, updates and inference. The Swift and Rust graphs use the same
[model catalog](https://github.com/gabriel/model-catalog) revision.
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
| `fritz-gguf` with `chat-catalog` | In-process inference, memory fitting, verified downloads and public GGUF imports |

Keep common presentation in the [component package](https://github.com/gabriel/swift-component-catalog/tree/02d7fc790c0522fa386e3d15660ef0aa62b133f7/Sources).
Hancho owns its scenes, app state, schema and narrow Swift-to-Rust interface.
Only in-process chat weights appear in its catalog. No model files ship in the app.

- `mise check` checks the shared macos-release workflow and CLI pins, the Swift
  component revision, the Fritz and model catalog pins, the chat-only Rust
  feature, formatting and Clippy.
- Maintainers can run `mise test`, `make test` or **Run and Test on Mac mini**
  in Codex after committing and pushing. The command uses GitHub CLI to join
  or start [CI on the Mac mini](docs/runner-ci.md) as `runner-ci`. It launches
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

Hancho is licensed under [AGPL-3.0-only](LICENSE). Model publishers set the terms
for their weights. The staged application includes dependency notices.

## Website

[hancho.app](https://hancho.app) uses Cloudflare Workers Static Assets and
a private R2 bucket for the signed Sparkle feed and disk images. Search and
filtering happen in the browser. The app works independently of the website.

The [model catalog](https://hancho.app/catalog), [JSON list](https://hancho.app/models.json)
and catalog assets publish automatically from [gabriel/model-catalog](https://github.com/gabriel/model-catalog).
One tested release serves both Hancho and Fritz. Hancho's page uses the same
chat selector as `fritz_gguf::catalog::CHAT_MODELS`. The shared client checks
[the shared SQLite database](https://hancho.app/catalog/v2.sqlite) with conditional
requests. Swift and Rust independently verify the Ed25519 signature before opening
the database read-only. Both check the schema and version and select Hancho’s
in-process GGUF models. The runtime switches pins on its serial queue after current
work finishes. It retains the loaded model and never changes user-opened GGUFs.

The app saves accepted releases beside the chat database. Offline it uses the
last verified release or its bundled chat catalog. Changes that need a newer
engine or a different feed schema still require an app update. See
[publishing and recovery](https://github.com/gabriel/model-catalog/blob/main/docs/publishing.md).

The [inference benchmarks](https://hancho.app/evals) list load time, time to first
token, output speed and system memory for Hancho and Ollama on a single M4 Pro
Mac mini. The tables and CSV use the [recorded trials](website/public/evals).
See the [benchmark instructions](scripts/evals/README.md) to repeat them locally.
CI checks the data and tables without downloading models or running inference.

The homepage reads the size from a HEAD request to the beta download. With
Node 24 in `website/`, run `npm ci --ignore-scripts`, `npm test` and `npm run build`.
Use `npx wrangler dev --local` for a homepage preview. The catalog runs on a
separate Worker in production. Homepage builds are independent of Xcode, Rust
and model data. The four WebP previews use synthetic captures from the
hosted tests. Use `sort-default` for the model list, `variants-closed` for
families, `conversation` for chat and `menu-overview` for the menu bar.

An authorized maintainer can run `npm run deploy` with Wrangler signed in to the account
for hancho.app. The configuration binds only the apex domain and disables
public preview URLs. Keep credentials outside the checkout.

The self-hosted DM Sans and Fraunces files come from Fontsource variable
packages 5.3.1 and 5.3.2 respectively. Their SIL Open Font Licenses are in
`website/public/fonts/`.
