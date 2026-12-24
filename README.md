# Hancho

[Hancho](https://hancho.app) is a native macOS chat app for GGUF models. It uses the same chat window
and Local Models interface as [Fritz](https://github.com/gabriel/fritz).
Projects keep their own threads, drafts and model choices. One model runs
inside the app using llama.cpp and Metal.

## Start a chat

1. Enter a project name and choose **Continue**.
2. Choose a default model and select **Set Up Model…** to download it.
   You can also choose **Create Without Model** and set one up later.
3. Select **Use Model**, create the project and send a message.

Open **Models → Local Models…** to compare memory, context and download size,
or to import a public, single-file GGUF from Hugging Face. **Models → Open
GGUF…** opens a local file in place. Use **New Chat** (⌘N) and **Previous Chats**
to start, find, archive or restore a conversation in the selected project.

Chat runs locally. Explicit model searches on Hugging Face, imports and downloads
require a network connection. Replies cannot automatically load image attachments.
A link you click can open in your browser. Hancho has no model server, account
setup, agent, tools or orchestration.

## Build from source

Use a Mac with macOS 15 or later, Metal, full Xcode with Swift 6.3 or later,
and [mise](https://mise.jdx.dev/).

~~~sh
mise trust mise.toml
mise install
mise setup
mise dev-open
~~~

`mise build` stages and signs `dist/Hancho.app` without launching it.
`CONFIGURATION=release mise build` makes an optimized local build.
Signing defaults to ad hoc. Set `HANCHO_CODE_SIGN_IDENTITY` to use a signing
identity. `mise dev-quit` closes this checkout’s staged app.

Downloads go to `~/Models`. Hancho saves conversations and model preferences
in a separate SQLite database under `~/Library/Application Support/Hancho`.
Debug builds use a database per checkout. Set `HANCHO_MODELS_DIR` and
`HANCHO_DATA_DIR` before `mise dev-open` to use isolated directories.

On first launch, Hancho takes a consistent snapshot of the previous app’s database.
The original remains untouched. A debug build only imports a single unambiguous
debug profile into the first checkout. A custom data directory skips the import.

## Development

The Xcode project and Cargo manifest pin the same public Fritz revision.
A sibling checkout is unnecessary.

| Library | Responsibility |
| --- | --- |
| `FritzChatUI` | Project setup, sidebar, history, transcript, composer, model picker, Local Models window and dialogs |
| `FritzChatCore` | Chat history, model metadata, hardware and reasoning options |
| `FritzChatMarkdown` | Selectable Markdown rendering with offline attachment handling |
| `FritzState` | SQLite connections, transactions and migrations |
| `fritz-gguf` with `chat-catalog` | In-process inference, memory fitting, verified downloads and public GGUF imports |

Keep common presentation in the [shared libraries](https://github.com/gabriel/fritz/blob/33006a747203646348299ce96b5feaf7b08db499/docs/libraries.md).
Hancho owns its scenes, app state, schema and narrow Swift-to-Rust interface.
Only in-process chat weights appear in its catalog. No model files ship in the app.

- `mise check` checks the dependency pins, Rust formatting and Clippy.
- `mise build-tests` compiles the test bundle. `mise test` runs the Rust and
  hosted macOS tests in a graphical session. The tests create a tiny synthetic
  GGUF, use isolated data and capture only the test window under `dist/hancho-ui`.
- Regenerate the project with `mise exec -- xcodegen generate` after editing
  `project.yml`. When upgrading Fritz, update both revision pins, regenerate,
  run `mise exec -- scripts/with-build.sh scripts/build-app.sh --resolve` and
  review both lockfiles. Keep the llama.cpp revision in `mise.toml` aligned.
- Regenerate the macOS icon with `scripts/icon.sh` using librsvg and iconutil.
- Build products live in a checkout-specific directory under
  `$BUILDS_ROOT/Machine/Hancho` (default `~/Builds/Machine/Hancho`).
  `HANCHO_BUILD_ROOT` overrides the Hancho root.

Hancho is licensed under [AGPL-3.0-only](LICENSE). Model publishers set the terms
for their weights. The staged application includes dependency notices.

## Website

[hancho.app](https://hancho.app) uses Cloudflare Workers Static Assets. The
site serves its own images, fonts and model list. Search and filtering happen
in the browser. The app works independently of the website.

Run `mise site-catalog` after changing the Fritz pin and commit any changes to
`website/public/models.json`. It contains only the names, sizes, memory
recommendations and context limits exported from the app's chat catalog.
CI checks the generated file. The GitHub and archive links in
`website/public/index.html` point to a verified app source revision. Update
both after verifying an app change. Use the synthetic `models` and `conversation` captures from the
hosted tests for the two WebP previews.

Use Node 24 in `website/`. Run `npm ci --ignore-scripts`, `npm test` and
`npm run build` to check the guide and package the static assets. An authorized
maintainer can run `npm run deploy` with Wrangler signed in to the account
for hancho.app. The configuration binds only the apex domain and disables
public preview URLs. Keep credentials outside the checkout.

The self-hosted DM Sans and Fraunces files come from Fontsource variable
packages 5.3.1 and 5.3.2 respectively. Their SIL Open Font Licenses are in
`website/public/fonts/`.
