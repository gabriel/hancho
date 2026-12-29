# Hancho

[Hancho](https://hancho.app) is a native macOS chat app for GGUF models. It shares its chat composer,
transcript and Local Models interface with [Fritz](https://github.com/gabriel/fritz).
Projects keep their own threads, drafts and model choices. One model runs
inside the app using llama.cpp and Metal.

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

1. Enter a project name and choose **Continue**.
2. Choose a default model and select **Set Up Model…** to download it.
   You can also choose **Create Without Model** and set one up later.
3. Select **Use Model**, create the project and send a message.

In the model picker, type a search and press Return to select the first match.

Open **Models → Local Models…** to compare downloads. The highest
[**Score**](docs/local-model-discovery.md#how-the-score-works) comes first.
Expand a model to see whether its score is estimated or measured on that
download, along with the files and machines tested by
[Kingy AI](https://kingy.ai/local-ai-scoreboard/).

**Popularity** shows all-time Hugging Face downloads across each source
repository. Click it for the most downloads first. **Download** sorts by file
size. You can also sort by total or active parameters, quantization or
variant. Click a column again to reverse the order. For numeric version
ordering, choose **Version** in the sort menu.

Choose **Families** to browse by family and major version. For example,
expand **Qwen → 4.x** to see the Qwen4 builds. Collapse a version or the
whole family. Click the filter icon beside a family to compare its versions.
**All Families** restores the previous view. Shuffle picks another visible
result. **Runnable** filters by the memory budget at the reference context.
Choose **For This Mac** for up to three compatible picks from different
families that passed three chat checks.

Select a row for details and **Download**. Collapse it with the disclosure
arrow or Escape to keep browsing with a small progress bar. Expand it for
transfer speed, estimated time remaining and **Stop Download**. Choose
**Use Model** when you're ready. You can also import a public, single-file
GGUF from Hugging Face or use **Models → Open GGUF…** to open one in place.

In **Hancho → Settings → Models**, choose the folder for downloads and
Hugging Face imports. Hancho looks for catalog models in that folder immediately.
Existing files stay where they are. Choose **Reset** to return to `~/Models`.

Expand a project folder in the sidebar to open a chat, or search by title
across projects. Use **New Chat** (⌘N) in the current project or the compose
button beside a folder to start one there. A spinner marks the chat that’s
generating a reply.

Right-click a folder for **Project Settings** or a chat to rename, archive or
delete it. Deleting the last active chat leaves the project empty. Choose
**New Chat** to start again or expand **Archived** to restore a chat.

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

The **Model Status** percentage in the toolbar counts free and cached memory.
Open it to see how much more macOS could reclaim by compressing app data
or moving it to disk. For example, 4.16 GiB free or cached on a 32 GiB Mac
shows as 13%. Including 3.50 GiB of pageable app memory gives 24%.
If the selected model would otherwise fail to load, Hancho can use some
of that pageable memory to fit the minimum window.
This can slow other apps while macOS reclaims space. When pressure is normal
and enough pages are free or cached, this retry can use up to 85% of Metal’s
recommended working set for estimated GPU buffers. At warning pressure the
ordinary Metal reserve applies and chat can continue.

Open **Model Status** to compare current pressure with the peak during the
last load or send. If a fit failed, its model, requested context, microbatch,
cache precision, estimates, budgets and shortfalls remain visible after you
dismiss the error. Unified memory and Metal shortfalls can overlap. The
next attempt replaces that record. Hancho keeps it only for the current
app session.

For a loaded model, the popover shows the actual buffers, batch and
microbatch, KV precision and usable context. **Minimum / target** shows
the bounds for this load. **RAM / Metal for context** shows the budgets
for cache, state and compute after loading weights on a retry.
Disk-backed weights appear separately. After a reply, compare input
and output, remaining space and
prompt reuse. **Extra usable space** is the part of a rounded allocation
available to later turns. It is already included in the window.
Select the model for time to first visible text and output tokens per second.
Both timings include prompt processing and reasoning and exclude loading.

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
**Idle resize** in Model Status shows the old and new window sizes and
the change in buffer space. [How idle resizing works](docs/unified-memory.md#when-the-window-changes-between-replies)
explains when Hancho waits and how much space it leaves for macOS.

If the minimum window exceeds the budget, Hancho reports the limiting resource
and estimated shortfall. See [how to check memory on a Mac](docs/unified-memory.md)
for a read-only diagnostic and real model runs. If macOS signals critical memory pressure, Hancho stops
inference and unloads the model. An unanswered prompt returns to the composer
unless you’ve already started a new draft. See [local inference measurements](docs/local-inference.md)
for the memory budgets and Qwen4 results.

Chat runs locally. Explicit model searches on Hugging Face, imports and downloads
require a network connection. Replies cannot automatically load image attachments.
A link you click can open in your browser. Hancho has no model server, account
setup, agent, tools or orchestration.

## How Hancho runs a model

The Swift app calls [Hancho’s Rust runtime](native/src/lib.rs) through a C
interface. The runtime keeps one model loaded between messages and runs
inference in the app process. [Cargo.toml](Cargo.toml) pins the version of
[fritz-gguf](https://github.com/gabriel/fritz/tree/main/native) that Hancho uses.

- **Inference.** Hancho links [llama.cpp b13559](https://github.com/ggml-org/llama.cpp/releases/tag/b13559)
  (December 20, 2026) with CPU support and embedded Metal shaders for the GPU.
- **Memory.** The runtime tries standard precision first. It can reduce the
  physical batch from 512 to 128 tokens or use an 8-bit key/value (KV) cache
  with Flash Attention to fit a longer conversation.
- **Follow-ups.** When the next prompt starts with the same tokens, Hancho
  reuses the cached work for both your messages and the model’s replies.
  In [nine short follow-ups](docs/local-inference.md#follow-up-performance)
  with Qwen4 35B-A3B IQ3_XXS on a 32 GiB M2 Pro, reply reuse cut median time
  to first visible text from **448 ms to 327 ms** with standard precision
  and thinking off.

## Build from source

Use a Mac with macOS 15 or later, Metal, full Xcode with Swift 6.3 or later,
and [mise](https://mise.jdx.dev/).

~~~sh
mise trust mise.toml
mise install
mise setup
mise dev-open
~~~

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
`CONFIGURATION=release mise build` makes an optimized local build.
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

On first launch, Hancho takes a consistent snapshot of the previous app’s database.
The original remains untouched. A debug build only imports a single unambiguous
debug profile into the first checkout. A custom data directory skips the import.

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
| `FritzChatUI` | Project setup, project and chat sidebar, transcript, composer, model picker, Local Models window and dialogs |
| `ModelCatalogTypes`, `ModelCatalogUpdates` and `model-catalog` | Model specifications, benchmark references, chat checks, hardware measurements, cache estimates, signed updates and the in-process chat selection |
| `FritzChatCore` | Chat history, model metadata, hardware and reasoning options |
| `FritzChatMarkdown` | Selectable Markdown rendering with offline attachment handling |
| `FritzState` | SQLite connections, transactions and migrations |
| `FritzUpdates` | Sparkle lifecycle and update policy |
| `FritzUpdateUI` | Channel picker, automatic-check switch and menu command |
| `swift-settings-ui` | Native macOS Settings form and rows |
| `fritz-gguf` with `chat-catalog` | In-process inference, memory fitting, verified downloads and public GGUF imports |

Keep common presentation in the [component package](https://github.com/gabriel/swift-component-catalog/tree/5f4489be8f09900ff544c5e1840714b078471bcb/Sources).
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
[the native feed](https://hancho.app/catalog/native-v1.json) with conditional
requests. Swift and Rust verify the Ed25519 signature, audience, schema and
increasing version. The runtime switches pins on its serial queue after current
work finishes. It retains the loaded model and never changes user-opened GGUFs.

The app saves accepted releases beside the chat database. Offline it uses the
last verified release or its bundled chat catalog. Changes that need a newer
engine or a different feed schema still require an app update. See
[publishing and recovery](https://github.com/gabriel/model-catalog/blob/main/docs/publishing.md).

The homepage reads the size from a HEAD request to the beta download. With
Node 24 in `website/`, run `npm ci --ignore-scripts`, `npm test` and `npm run build`.
Use `npx wrangler dev --local` for a homepage preview. The catalog runs on a
separate Worker in production. Homepage builds are independent of Xcode, Rust
and model data. Use the synthetic `models` and `conversation` captures from
the hosted tests for the two WebP previews.

An authorized maintainer can run `npm run deploy` with Wrangler signed in to the account
for hancho.app. The configuration binds only the apex domain and disables
public preview URLs. Keep credentials outside the checkout.

The self-hosted DM Sans and Fraunces files come from Fontsource variable
packages 5.3.1 and 5.3.2 respectively. Their SIL Open Font Licenses are in
`website/public/fonts/`.
