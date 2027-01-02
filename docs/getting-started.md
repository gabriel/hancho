# Using Hancho on your Mac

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

1. Open **Models → Local Models…**. From an empty chat, **Browse Local Models…**
   opens the same list.
2. Click a model in **Recommended** to see the suggested file and its estimated
   memory headroom. Choose **Download** if needed. To compare other files or
   find a previous download, choose **All Variants** and expand the model.
3. Choose **Use Model**, then type a message in the chat window and press Return.
   **Load Model** selects the model and loads it into memory immediately.

Already have a GGUF file? Choose **Models → Open Model…** (⌘O) to use it in
place. To switch models from chat, search in the picker and press Return
to select the first match.

Choose **Load** beside an installed model in the chat picker to select and
load it without sending a message. The row shows progress and **Cancel**
while loading, then **Unload**. Unloading keeps the chat selection.

Right-click a model in either picker to copy its name or open its entry
in **Local Models**. Catalog models also offer **Copy Model ID**. Installed
models offer **Show in Finder** and **Copy File Path**.

## Safetensors and MLX

Hancho includes a Rust backend for compatible Hugging Face Safetensors
and MLX-quantized text models on Apple silicon. You can use local models
offline as soon as you open the app. No Python installation or extra setup
is needed.

In **Models → Local Models…**, open the format menu at the left of the
filter bar. **GGUF** is the default. Choose **MLX** for 4-bit models or
**Safetensors** for the original BF16 weights. Each list offers Qwen 2.5
Instruct (0.5B and 1.5B) and Qwen 3 (0.6B and 1.7B).

Select a row and click **Download**. Hancho verifies each file and keeps
the weights, tokenizer and configuration in one folder. Choose **Load Model**
to start immediately or **Use Model** to load on your next message. Installed
models stay in the chat picker when you switch formats.

Already have a model? Choose **Models → Open Model…** (⌘O) and select the folder or its
`model.safetensors` file. For a split model, select any numbered shard.
Keep the full snapshot together, including `config.json`, tokenizer files,
a chat template and, for split weights, `model.safetensors.index.json`.
Hancho reads weights in place. Supported families include Llama, Mistral
and Qwen3 with a compatible BPE tokenizer (`tokenizer.json` or
`tiktoken.model`). Standalone adapters, custom model code and image input
are unsupported. The separate **Import from Hugging Face…** dialog accepts
single-file GGUF imports.

In Terminal, try `hancho show ./mlx-model` then
`hancho run ./mlx-model "What is a lunar eclipse?"`.
Hancho keeps weights loaded between turns and evaluates the full history each time.
The app and local API support streaming text. Tool calls, structured output,
reasoning controls and automatic GGUF cache fitting are unavailable with MLX.
Model Status reports estimated weight bytes and the configured context limit.
Leave extra memory for the growing cache and generation buffers.

## Manage model files

Use the [model guide](local-model-discovery.md) to compare quantizations,
read memory estimates and filter by family. For a short list of candidates
with recorded chat checks, choose [For This Mac](local-model-discovery.md#for-this-mac).

Click a row for details and **Download**. Click it again, use the disclosure
arrow or press Escape to hide the details. Downloads continue with a small
progress bar. Expand the row to see transfer speed, estimated time remaining
and **Stop Download**.

You can also import a public, single-file GGUF from Hugging Face.

In **Hancho → Settings → Models**, choose the folder for downloads and
Hugging Face imports. Hancho looks for catalog models in that folder immediately.
Existing files stay where they are. Choose **Reset** to return to `~/Models`.

Use **Archived Models** in the Local Models toolbar or on the [catalog page](https://hancho.app/catalog)
to find older versions. Installed models stay in the main list and chat picker
until you remove the files.

## Appearance and theme

In **Hancho → Settings → General**, choose **System** to follow macOS or
select **Light** or **Dark** for Hancho. The theme sets the accent color
and gives your messages and the composer the same background. The screenshot
in the [README](../README.md#local-chat) uses the Ocean theme in Light mode.

## Chat history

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

## Check memory during a chat

With no model loaded, the chat toolbar shows the percentage of RAM that’s
free or cached. While a model loads, the toolbar shows its progress.
Once loaded, the toolbar shows your pinned readings, even if the menu bar
item is off. By default it shows free RAM, model buffers and context size.
The menu bar defaults to **Stacked**, with model buffers above the context
size beside free RAM. Choose a different [menu bar style](menu-bar.md#reading-the-strip)
in **Hancho → Settings → Menu Bar**.

Click to open the same panel as the menu bar. Expand **Details** to see
GPU limits, swap activity and prompt reuse. Hancho remembers the expanded
or collapsed view in both places. With a model loaded, choose
[Model Status](unified-memory.md#read-model-status) from the gear menu for
batch sizes, cache precision, time to first visible text and output tokens
per second. Choose **Memory** to review what you can free up, even with no model loaded.

If the minimum window exceeds the budget, Hancho reports the limiting resource
and estimated shortfall. See [how to check memory on a Mac](unified-memory.md)
for a read-only diagnostic and real model runs. If macOS signals critical memory pressure, Hancho stops
inference and unloads the model. An unanswered prompt returns to the composer
unless you’ve already started a new draft. See [local inference measurements](local-inference.md)
for the memory budgets and Qwen4 results.

## Privacy and storage

Chat runs locally. Explicit model searches on Hugging Face, imports and downloads
require a network connection. Replies cannot automatically load image attachments.
A link you click can open in your browser. Hancho has no account setup or
built-in agent. The Local API can return function calls to a connected app.
Only that app can decide whether to run them.

Hancho saves chats, drafts and model choices in SQLite under
`~/Library/Application Support/Hancho`. The optional [Local API](local-api.md)
shares the loaded model. Requests from other apps stay out of your chat history.
