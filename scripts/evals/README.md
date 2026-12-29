# Compare Hancho and Ollama on one Mac

Use a Mac with Apple silicon, Xcode, the repo’s mise tools, Ollama on your
path and a local Qwen3.5 Q4_K_M GGUF. No app launch or running Ollama service
is needed. Run from the repository root.

~~~sh
mise trust mise.toml
mise install
mkdir -p dist
mise exec -- scripts/evals/run.sh ~/Models/Qwen3.5-2B-Q4_K_M.gguf > dist/2b.json 2> dist/2b.log
~~~

Use `--pairs 1` for a smoke test. The default is 10 pairs plus a warm-up
pair. Allow spare space for the temporary import, up to three times the
GGUF size. The script does local inference only. It creates a private
temporary Ollama home and model store, starts its own loopback listeners on
ephemeral ports, and removes the store on exit. The Hancho listener uses a
random key. No weights, answers, paths or credentials go into the report.
Inspect the JSON before copying it to [the site](../../website/public/evals).
The log stays local.

## Add a model or Mac to the results

In [evals.html](../../website/public/evals.html), add one `<dl>` in the method
section per measured combination. Set `data-model` to the model family,
`data-hardware` to the Mac configuration and `data-csv` to the download filename.
Keep the run notes and JSON links for all sizes of that combination together.
The dropdowns use those labels and only offer hardware tested with the selected
family. The first combination is the default.

## Reproduce the published run

Use Ollama 0.33.2 and the [Hancho engine revision](https://github.com/gabriel/hancho/tree/e29f4d191056193f8f1ef0693e4a8dcb1074b87f)
recorded in the JSON. The [runner](compare.py) includes the exact prompts.
The source models are Unsloth’s Qwen3.5
[2B](https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/blob/f6d5376be1edb4d416d56da11e5397a961aca8ae/Qwen3.5-2B-Q4_K_M.gguf),
[4B](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/blob/e87f176479d0855a907a41277aca2f8ee7a09523/Qwen3.5-4B-Q4_K_M.gguf)
and [9B](https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/blob/3885219b6810b007914f3a7950a8d1b469d598a5/Qwen3.5-9B-Q4_K_M.gguf).
Ollama can rewrite a GGUF during import. Check the original file against
`sourceSHA256` and the imported blob used by **both** runners against `sha256`.

The Mac was in use during the comparison. The preliminary 2B and 4B
batches overlapped a build and started with different amounts of memory
free. We reran both entire batches after the 9B test, using the same
settings. The reports use all ten measured pairs from each final batch,
including slow runs and memory warnings. The sizes ran sequentially, so
compare the before and after readings within each size.

Each trial starts a fresh process. Alternate which runner goes first. Let
macOS manage the filesystem cache. The [headless host](host.swift) calls
the same release library, load command and authenticated Local API as the
app. It replaces the SwiftUI scheduling loop. This measures the runners
through their streaming APIs, excluding GUI startup and rendering.

- **Load** starts at the Hancho load command or Ollama empty chat request
  and ends at the loaded event or load response. Import, host startup and
  the subsequent context check are outside the clock. A smaller window
  selected by Hancho under memory pressure fails the 32,768-token check.
- **First token** starts immediately before the HTTP request and ends at
  the first visible text chunk. The first prompt can include deferred
  initialization. The next two use different text and no chat history.
  Thinking is off. Ollama uses temperature zero to match Hancho for Qwen3.5.
- **Output speed** divides 127 by the seconds from first to last text,
  then takes the median of the rates. Require 128 output tokens and 128
  nonempty chunks. Reject early stops, thinking, a whitespace-only first
  chunk and incomplete streams. The app’s own reply rate includes prompt
  processing, so its value can differ.
- **Memory** uses the repo’s [read-only sampler](../memory.swift) immediately
  before each runner and after its last reply with the model still loaded.
  Free and cached bytes vary with every process on the Mac. Hancho’s
  `modelBytes` sums the runtime’s reported weight, context and compute buffers.
  These readings overlap. Neither is an estimate of the other runner’s footprint.
