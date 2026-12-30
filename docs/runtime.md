# How Hancho runs a chat

A conversation can outlive the loaded model. Hancho stores messages and
drafts in SQLite. For GGUF, the model weights and the attention cache used to answer
the next question live in the app process. Unloading releases those buffers
and leaves the [saved chat](getting-started.md#chat-history) intact.

For [Safetensors and MLX](getting-started.md#safetensors-and-mlx), the
same session runs [Nuvec](https://github.com/hupe1980/nuvec) on Metal
inside the app or CLI. The [Rust backend](../native/src/mlx.rs) loads the
local tokenizer, chat template and weights on a dedicated thread. It checks
the estimated footprint at up to 4,096 tokens against the Metal budget.
Each request gets a fresh cache. Stopping a reply closes its stream and the
thread checks for cancellation between prompt chunks and decoding steps.
Unloading joins the thread and releases the model and cached allocations.
The remaining sections describe the GGUF backend.

## From the composer to Metal

1. The [Swift workspace](../Sources/Hancho/Workspace.swift) collects the
   messages, selected model and reasoning effort for a turn.
2. [NativeRuntime](../Sources/Hancho/NativeRuntime.swift) owns a serial
   queue for the Rust session. It passes a request through the
   [C interface](../Sources/Hancho/HanchoBridge.h). The UI can keep
   handling input while the native call runs.
3. The [Rust session](../native/src/lib.rs) resolves the GGUF file and
   keeps one model loaded between turns. The [pinned fritz-gguf library](../Cargo.toml)
   uses llama.cpp with CPU support and embedded Metal shaders for GPU work.
4. Swift decodes [model events](../Sources/Hancho/ModelEvent.swift) from
   the native callback and yields them through an asynchronous stream.
   The workspace updates the transcript as text arrives. Select the model
   in [Model Status](unified-memory.md#read-model-status) for timing and
   memory measurements.

## What changes on the next turn?

Hancho can reuse the key/value cache for the token prefix the new prompt
shares with the previous turn, including the assistant’s reply. If the
chat template changes the final assistant cue, the runtime can fall back
to an earlier checkpoint. Changing the reasoning setting can force it to
process the prompt again. [Compare first-text timings](local-inference.md#follow-up-performance).

The initial target is 32,768 tokens. Hancho checks both available system
RAM and Metal’s recommended working set because the CPU and GPU share
physical memory. It can lower the physical batch from 512 to 128 tokens
or try an 8-bit cache with Flash Attention. For longer conversations it
can grow the window up to the lower of 262,144 tokens and the model limit.
See the [allocation policy](local-inference.md#runtime-policy) and the
[33,555-token test](local-inference.md#a-conversation-longer-than-32768-tokens).

[Idle resizing](unified-memory.md#when-the-window-changes-between-replies)
can change the cache allocation while keeping the weights loaded. Shrinking
the window clears the prompt cache. The next turn processes the saved
conversation again.

## Sharing one model with API clients

The optional [Local API](local-api.md) uses the same resident weights.
The [request queue](../native/src/api/queue.rs) holds incoming work until
[the workspace](../Sources/Hancho/WorkspaceInference.swift) can reserve a
request. Only one generation runs at a time. Chat, model changes and
context resizing also use this coordination. A client supplies its own
messages and handles any [tool calls](local-api.md#call-functions-from-a-client).
