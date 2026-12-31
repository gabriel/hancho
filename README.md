# Hancho

Find AI models that fit your Mac and compare estimated speed and memory use.
Run GGUF, MLX and Safetensors models locally with Hancho’s standalone Rust CLI
or native macOS app.

Both use Metal on Apple silicon, with llama.cpp for GGUF and Nuvec for
compatible [Safetensors and MLX models](docs/getting-started.md#safetensors-and-mlx).
Chat and the optional local API share one model in memory.

[Download the beta](https://hancho.app/download/beta) ·
[Release notes](https://github.com/gabriel/hancho/releases) ·
[Model catalog](https://hancho.app/catalog) ·
[Model checks and benchmarks](https://hancho.app/evals)

## Use the macOS app

On macOS 15 or later, open **Models → Local Models…**. The format menu
starts on **GGUF**. Choose **MLX** or **Safetensors** to browse those downloads
separately. Select a model, click **Download**, then **Use Model**.
Type a message and press Return.

[Installation and first chat](docs/getting-started.md) ·
[Open an existing model](docs/getting-started.md#start-a-chat) ·
[Privacy and storage](docs/getting-started.md#privacy-and-storage)

## Use the Rust CLI

To [build the CLI from source](docs/development.md#build-from-source),
install the pinned tools, then run these commands from the repository root.

~~~sh
mise run build-cli
export PATH="$PWD/dist:$PATH"
~~~

If you already have the app, you can also choose **Install** in
**Hancho → Settings → General → Command Line**.

Find a model, download it and run it directly in Terminal.

~~~sh
hancho search --recommended --limit 5
hancho pull qwen3.5-2b-q4_k_m
hancho run qwen3.5-2b-q4_k_m "Explain why the sky is blue."
~~~

Already have weights? Run `hancho run ./model.gguf` or `hancho run ./mlx-model` for an interactive chat.
See [installation, scripting and benchmarks](docs/cli.md) for more examples.

## Which model fits this Mac?

**Recommended** shows one variant per model and publisher that likely fits
the current memory budget. Choose **All Variants** to compare every matching
file, including those that need more memory.

![Local Models comparing eight quantizations of Muse Glimmer](website/public/models.webp)

- [How to read base model scores](docs/local-model-discovery.md#how-the-score-works)
  and [compare quantizations](docs/local-model-discovery.md#compare-quantizations)
- [How Hancho estimates tokens per second](docs/local-model-discovery.md#estimated-speed)
  from the chip and the fraction of weights active per token
- [How much RAM to budget for weights and cache](docs/local-model-discovery.md#reading-the-memory-estimate)
  and [how For This Mac ranks candidates](docs/local-model-discovery.md#for-this-mac)
- [See which GGUFs loaded and answered correctly on a 32 GB M2 Pro](https://hancho.app/evals#checks)

## Model families and files

![Qwen builds grouped by major version in the Families view](website/public/families.webp)

- [Compare Qwen versions and see why a 28.8 GB download can use 17.3 GB of resident weights](docs/local-model-discovery.md#compare-one-family)
- [Manage model folders, imports and archived models](docs/getting-started.md#manage-model-files)
- [How Swift and Rust verify the same catalog update](docs/development.md#catalog-updates)

## Local chat

![A conversation with Muse Glimmer about hiking supplies and lunch](website/public/chat.webp)

- [Follow a message from Swift to llama.cpp and back](docs/runtime.md)
- [Reusing earlier replies](docs/local-inference.md#follow-up-performance)
  cut median time to first text from 448 to 327 ms across nine short Qwen4
  follow-ups on a 32 GiB M2 Pro with thinking off.
- [What happens when a prompt exceeds 32,768 tokens](docs/local-inference.md#a-conversation-longer-than-32768-tokens)
  and [how Hancho chooses the batch size and cache precision](docs/local-inference.md#runtime-policy)
- [Choose an appearance and theme](docs/getting-started.md#appearance-and-theme)
- [Restore a conversation or change the 30-day archive period](docs/getting-started.md#chat-history)

## Memory in the menu bar

<img src="website/public/menu-bar.webp" alt="Free and recoverable memory, model buffers and context window in the menu bar" width="356">

- [Read the memory indicators](docs/menu-bar.md#reading-the-strip),
  [load or unload a model](docs/menu-bar.md#load-and-unload-a-model)
  and [customize alerts](docs/menu-bar.md#alerts-and-privacy)
- [How the context window shrinks and grows between replies](docs/unified-memory.md#when-the-window-changes-between-replies)
- [Estimate what closing an app could free](docs/menu-bar.md#recover-memory)
  and [diagnose memory pressure and swap](docs/unified-memory.md#check-a-mac-during-chat)

## Use the loaded model from another app

In [Fritz](https://github.com/gabriel/fritz), choose the model marked
**Running in Hancho** in the chat model picker. [Fritz connects automatically](docs/local-api.md#fritz)
without an API key, even when the Local API is off.

The [Local API](docs/local-api.md) is off by default. It accepts authenticated
requests from this Mac and keeps them out of chat history.

- [Connect OpenAI or Ollama clients](docs/local-api.md#connect-a-client) ·
  [Supported endpoints and limits](docs/local-api.md#compatibility)
- [Connect Codex desktop or CLI](docs/local-api.md#connect-to-codex) ·
  [Handle tool calls in your client](docs/local-api.md#call-functions-from-a-client)

## Development

- [Build from source](docs/development.md) · [SwiftDepot](docs/swiftdepot.md) ·
  [Components and tests](docs/development.md#components-and-tests) · [Mac mini CI](docs/runner-ci.md)
- [Run the GGUF chat checks on your Mac with `mise eval`](scripts/evals/README.md) ·
  [Import another Mac’s reports with `mise eval-import`](scripts/evals/README.md#import-reports-from-another-mac) ·
  [Compare Hancho and Ollama](scripts/evals/README.md#compare-hancho-and-ollama-on-one-mac) ·
  [Inspect the recorded trials](website/public/evals)
- [Website](docs/development.md#website) · [Release process](docs/releases.md) ·
  [AGPL-3.0-only](LICENSE)

Model publishers set the license terms for their weights.
