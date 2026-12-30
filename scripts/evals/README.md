# Local inference evals

## Check the installed GGUFs

The [chat checks](https://hancho.app/evals#checks) ask each variant one question.
They exercise Hancho’s release library and authenticated streaming Local API in
a fresh process. No app window, Ollama installation or external inference service
is needed. Install the repo’s mise tools and Xcode on an Apple silicon Mac.

~~~sh
mise trust mise.toml
mise install
mkdir -p dist
mise exec -- scripts/evals/run.sh --smoke /Volumes/Builds/Models \
  --machine-id test-mac-01 --run-id 20261230-test-mac-01 \
  --output dist/checks.json
~~~

Supply a public machine alias and a fresh run ID. Use the same machine alias on
later runs of that Mac. Avoid serial numbers, account names and hostnames.
The runner records the model identifier, chip, CPU and GPU core counts,
unified memory and Metal recommendation. It records macOS and the engine
revisions on the run so updates can be distinguished from hardware changes.
Run from the revision under test with clean inference sources.

- Use `dist/eval-host --catalog` after a build to inspect the bundled models.
  By default the runner checks installed catalog entries in descending score
  order. Repeat `--model ID` to select specific IDs. Use Hancho to install
  downloads in the chosen folder first. The script never downloads or removes
  weights. A split model needs all its shards.
- To also check standalone files outside the picker, pass
  `--import-catalog /path/to/catalog-v2.sqlite` with a trusted
  [shared catalog](https://github.com/gabriel/model-catalog). Existing bundled
  IDs keep their normal settings. For additional IDs Hancho opens the pinned
  file by path and uses the embedded template. This also applies to a GGUF
  from the Ollama registry. It tests that file in Hancho, independently of
  any Ollama server, template overrides or auxiliary layers. In a full sweep
  the report lists absent standalone registry files larger than physical RAM
  with no recorded disk-backed weights under `not_run`. Installed files still
  receive an actual load attempt.
- Each trial verifies file sizes and SHA-256s, waits for the native load event,
  checks the API model and context, then streams one turn. A completed stream
  must agree with the native token counts. The runner closes the host and
  saves the [report](../../website/public/evals/chat-checks.schema.json) after
  each trial. Repeat the command to resume, including after installing another
  batch of models. A changed machine, build, test or manifest needs a new report.
  A fatal signal during loading saves a `load_crash` result with just the
  pin, timestamp and signal. It stops the runner for investigation. Timeouts,
  critical memory pressure and malformed streams also stop the run and
  leave the affected trial unfinished. Keep process logs local.
- `addition-v1` asks “What is 17 + 25? Reply with only the number.” with
  `think=false` and a 128-token cap. A normal stop with exactly `42` after
  trimming whitespace passes. A correct equation with extra text is a
  mismatch. A length stop is always truncated. Other outcomes distinguish
  empty text, memory refusal, load failure and generation failure.
- Hancho chooses its own context, microbatch and KV cache. Load time includes
  fitting. Time to first visible text starts at the chat request. System
  memory estimates are sampled at 100 ms intervals with an extra reading
  before unload. The two minimums can occur at different instants. Available
  memory includes pageable pages. Free and cached memory is the more
  conservative reading. File caching, other applications and concurrent
  downloads affect single observations. Use the paired benchmark below for
  speed comparisons.

The [M2 Pro run](../../website/public/evals/20261230-hancho-mac-01.json) uses
the [Hancho engine revision](https://github.com/gabriel/hancho/tree/99c4804eb22fe9769304eb1e662feb2abf407b55)
with bundled catalog 56 and
[shared snapshot 57](https://github.com/gabriel/model-catalog/tree/d5337a17584f57a0030bc21f8b76a04a408cc752).
It prioritizes the highest-scoring families and covers every chat GGUF in
that snapshot. Hancho tried all 147 built-in variants, including six
archived ones, and 135 additional single files. The latter comprise 27
Hugging Face pins and 108 registry files. The 22 remaining registry files
exceeded physical memory with no disk-backed weights listed, so the report
accounts for them separately. This scope excludes remote services and
the four decision models, which cannot take a Hancho chat turn.
Verified local copies and new transfers share the same checks.
The [first rechecks](../../website/public/evals/20261230-hancho-mac-01-recheck.json)
and [final rechecks](../../website/public/evals/20261230-hancho-mac-01-recheck2.json)
repeat the same test on selected variants that exceeded a memory budget.
The final rechecks ran with transfers paused. The table shows each attempt.
Totals count each model ID once and include a pass on any attempt.

### What ran on this Mac

The three reports contain 305 attempts. Of the 17 variants retested after
a memory refusal, 15 passed, including 13 that reached warning pressure.
Select **Latest attempt only** in the table to see one result per variant.

| Hancho path | Tried | Loaded | Passed | Different reply | Token limit | Memory limit | Load error | Load crash |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Local Models | 147 | 135 | 123 | 11 | 1 | 12 | 0 | 0 |
| Open GGUF | 135 | 123 | 81 | 31 | 11 | 9 | 2 | 1 |
| Total | 282 | 258 | 204 | 42 | 12 | 21 | 2 | 1 |

Of the 42 different replies, 26 contained `42` with extra text or
punctuation. Four of the 12 token-limited streams produced no visible
answer. Of the 204 passes, 170 stayed at normal memory pressure and 34
reached warning pressure. These are single chat turns. They do not
establish sustained performance or tool support.

Hancho checks both unified memory and Metal at the minimum context.
The two budgets overlap. The report includes both and identifies the first
one Hancho flagged. All 21 remaining refusals required at least 21.39 GiB
of Metal memory at 4,096 tokens. Even with no competing allocations, this
build's [expanded Metal budget](https://github.com/gabriel/fritz/blob/af18fd4d367c4dcb0c19d3e1692fe7953594b4df/native/chat-fit.h#L69-L78)
allows at most 21.22 GiB on this Mac.

MedGemma 4.3B Q4_K_M and Notux 46.7B Q4_0 failed to load as standalone
files. Hancho returned a loader error for each without a memory refusal.
The standalone [RNJ-1 Q4_K_M](https://hancho.app/evals?model=ollama-rnj-1-latest-e0785291058c#checks)
aborted during context fitting. The file declares a Gemma 3 sliding
window of 32,768 tokens with all 32 layer flags off. The pinned
[llama.cpp loader](https://github.com/ggml-org/llama.cpp/blob/2bbde6cd123cb9e344cb7fe4f58746c7f28a204d/src/llama-model.cpp#L3228)
requires at least one sliding layer when that mode is active. The run log
and macOS crash report agree on the affected host and `SIGABRT`.
This file was already marked unavailable in the shared catalog and is
outside Hancho’s Local Models list. Avoid opening this file on this build.

Review answers before publishing. Reports include the prompt and visible
replies but omit local paths, API keys and per-installation model IDs.
In the catalog checkout, import the same reports together with
`python3 -B -m scripts.import_hancho /path/to/20261230-hancho-mac-01*.json`.

## Compare Hancho and Ollama on one Mac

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

### Add a model or Mac to the results

In [evals.html](../../website/public/evals.html), add one `<dl>` in the method
section per measured combination. Set `data-model` to the model family,
`data-hardware` to the Mac configuration and `data-csv` to the download filename.
Keep the run notes and JSON links for all sizes of that combination together.
The dropdowns use those labels and only offer hardware tested with the selected
family. The first combination is the default.

### Reproduce the published run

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
