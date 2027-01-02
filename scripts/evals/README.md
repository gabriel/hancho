# Local inference evals

## Run the chat checks on another Mac

Use an Apple silicon Mac with macOS 15 or later, full Xcode with Swift 6.3+
and [mise](https://mise.jdx.dev/). From a clean Hancho checkout, run the
first two commands once, then run the task from the repository root.
Pass `--version=1` for either suite. Add `--smoke` for the addition check.

~~~sh
mise trust mise.toml
mise install
mise eval --version=1
~~~

`mise eval` builds this checkout’s release library and checks the installed
catalog GGUFs in `~/Models`. It runs 18 independent checks
with one load per variant in a fresh process, with no app window or Ollama installation.
Pass a model folder or set `HANCHO_MODELS_DIR` to use another drive.

~~~sh
mise eval --version=1 /Volumes/Builds/Models
~~~

On macOS, pass an existing NFS mount the same way. For example, to retry
only the models that failed to load, use the same settings as the original sweep.

~~~sh
mise eval --version=1 /Volumes/Storage/Models --retry-load-failures
~~~

The evaluator reads installed GGUFs in place. If the NFS mount returns
`ENOLCK` for a shared lock,
the host warns and continues without that lock. Keep the files unchanged
on every machine until the run finishes. A conflicting lock still blocks
loading. The app and CLI retain their usual locking requirements.

`mise eval` loads installed, copied and downloaded weights without a
separate size or SHA-256 verification pass. Use trusted sources. Catalog
hashes in reports identify the expected files, not measured file contents.
Run `hancho verify ID` for an explicit checksum check of an installed model.

The runner prints each model’s name, quantization, size and catalog ID.
It shows where the weights come from and reports loading progress, the
selected context window, memory pressure and buffer sizes.
Each turn shows the question, a preview of the reply, the expected answer,
token counts and elapsed time. The final line for each model confirms that
its result was saved. Remote copies show bytes transferred and average speed
every ten seconds. Long-running hosts print memory readings every 15 seconds.

### Score six skills independently

The default suite combines nine conversation checks with nine practical tasks.
Retrieval uses 64 parcel records by default. Set `--context-rows` to change
only the directory size. For a quick load and streaming test or a report for
`mise eval-import`, run `mise eval --version=1 --smoke` to ask only the
[addition question](https://hancho.app/evals#checks).

To compare a short and a longer directory with the
same small model, try the following commands.

~~~sh
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --model qwen3.5-0.8b-q4_k_m --context-rows 64 --keep
mise eval --version=1 ~/Models --model qwen3.5-0.8b-q4_k_m --context-rows 512
~~~

Each case sends a fresh, fixed conversation history and scores only the
final reply. Earlier assistant messages are fixtures. A wrong answer cannot
change the prompts or expected answers in another case.

| Score | Three cases |
| --- | --- |
| Conversation recall | Repeat a reference number from the first assistant reply after an unrelated exchange. Only the reference number changes. |
| Context retrieval | Look up a parcel by its explicit number near the beginning, middle and end of a directory. |
| Multi-step reasoning | Combine an earlier parcel assignment with a short code list. Changing the assignment changes which code is correct. |
| Information extraction | Extract corrected shipping details, a checklist assignment and an outstanding invoice into delimited fields. |
| Scheduling | Find a shared meeting time, work backwards from a release deadline and convert a shift to UTC across midnight. |
| Debugging | Check a pagination fix, repair a SQL null filter and correct a Python retry condition. |

Only retrieval uses the 64–32768 record setting. The other two checks stay
short and identical across sizes. Token counts depend on the tokenizer.
Compare each case’s `input_tokens` with the model’s `context_tokens`.
If a wrong code exactly matches another entry, the runner names that parcel
so you can see which part of the directory supplied the answer.

The early lookup uses the row count divided by ten, rounded down. In an
8,799-row directory this asks for parcel 879, and the last ten parcel
numbers all start with 879. Changing the row count changes the target and
the number of similar labels. A three-case result at one size cannot
establish a reliable context limit by itself.

Each score is correct replies divided by scored cases. Replies must match
exactly after trimming whitespace. If the expected number is the only
number in a reply with extra words or punctuation, the runner explains
the mismatch. For example, `840957.` fails when the answer must be
`840957`. Empty and truncated replies count as incorrect.
A generation error or context limit is unscored. The summary
shows the denominator and any missing cases. Accuracy is null when no
case could be scored. A `complete` report row means every case was scored,
even if some answers were wrong. A `partial` row includes unscored cases.
These are small diagnostic checks, with three examples per skill.

The suite uses test IDs `context-skills-v2-<rows>` to separate results from the
original nine checks. The local `context-skills-v1` schema reports under `dist/evals/context/` include
the exact histories and expected answers in `test.cases`, per-model
`scores`, and replies, token counts and timings in each model’s `cases`.
Match cases by ID. Each request allows 128 output tokens. Loading and each
request have independent timeouts. Each lookup allows ten minutes at up
to 32K context and one hour above 32K. Other checks and loading each allow
five minutes. A stalled memory monitor stops the trial. Repeat the command to
resume or specify a fresh `--run-id` to retest. These reports are separate
from earlier conversation reports and the single-turn catalog importer.

### Require a specific context window

Hancho adjusts the context and KV cache to fit the memory available at
load time. Two runs of the same file can get different windows. To compare
models at 32K, use `--min-context 32768`. For example, these lookups use
about 32,470 input tokens with Qwen 3 8B.

~~~sh
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --model qwen3-8b-q4_k_m --min-context 32768 --context-rows 2235
~~~

The minimum applies to either test. At up to 32,768 tokens, Hancho uses
its normal initial fit. For larger values up to 262,144, the headless eval
host requests that window explicitly. Hancho still checks the model limit,
RAM and Metal budgets and can adjust the KV cache and batch size. These
options leave the app and regular Local API defaults unchanged.

For example, try Qwen 3.5 9B at 64K and 128K. The row counts below leave
space for the 128-token reply allowance with this model's tokenizer.

~~~sh
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --model qwen3.5-9b-q4_k_m --min-context 65536 --context-rows 4430
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --model qwen3.5-9b-q4_k_m --min-context 131072 --context-rows 8799
~~~

The runner skips known smaller catalog windows before copying weights
and checks the window actually loaded before generating. A smaller load
stays pending. A native memory refusal records a `memory` outcome with no
accuracy scores. Use a new run ID to recheck a recorded refusal when more
memory is free. Add `--keep` to retain a remote copy across attempts.

The default report path includes the minimum in its fingerprint. Reports
store an explicit minimum in `run.min_context_tokens`, even if loading
fails before Hancho can measure the window. When changing or removing
`--min-context`, choose a new `--run-id` or `--output` if using a named
report. A large window alone does not make the input longer.
Use the reported input counts to compare tokenizers.

### Compare fixed inference settings

Pass `--kv-cache standard` or `--kv-cache q8_0` together with
`--microbatch 128` or `--microbatch 512`. For fixed runs, `--min-context`
specifies the exact usable window, from 512 to 262,144 tokens. The physical
microbatch controls how many tokens the backend processes together. The
logical batch stays at 512. The model weights keep their original precision.

This example runs all four configurations sequentially with the same
Qwen 3.5 9B Q4_K_M weights and 4,976-row directory. At 72K tokens
(73,728), the longest lookup uses 73,587 input tokens with 128 reserved
for output. Run the commands from the same checkout without changing builds.

~~~sh
for cache in standard q8_0; do
  for batch in 512 128; do
    mise eval --version=1 ~/Models --model qwen3.5-9b-q4_k_m --min-context 73728 \
      --context-rows 4976 --kv-cache "$cache" --microbatch "$batch"
  done
done
~~~

The eval host checks system memory, memory pressure and Metal against the
bounded pageable budget. A refusal produces a load outcome without scores.
Before asking the first question, the runner checks the actual window, KV
mode and both batch sizes. Every reply must report zero cached input
tokens. The runner stops on any discrepancy. Without the two
flags, Hancho continues to fit the cache and microbatch automatically.

Each combination gets a separate default report. The request is saved in
`run.fixed_config` even for a failed load. Compare the measured
`kv_cache`, `microbatch_tokens`, `context_bytes` and `compute_bytes` with
the independent scores. For long prompts, compare `input_tokens` divided
by `ttft_ns` in seconds to estimate input throughput through the first
visible text. Local context reports include start, peak and end swap usage
and swap traffic in bytes. Those counters cover the whole Mac, including
other running applications.

### Use weights on another Mac

Use a Hancho checkout with the same eval tools and the `tailscale` CLI on
both Macs. Check the device names with `tailscale status`. In this example
`ok` has the weights and `mac-mini` runs the evaluations.

On **`ok`**, keep this command running in the foreground while you evaluate.

~~~sh
mise eval-serve /Volumes/Builds/Models --allow mac-mini
~~~

Cargo builds the standalone helper separately from Hancho. It listens on
the Mac’s Tailscale IPv4 address, TCP port 47423. Your tailnet rules must
allow the evaluating Mac to reach that port. Any process on the allowed
device can list and read GGUFs in the shared folder. The helper skips
symlinks and subdirectories and accepts no writes. Press Ctrl-C to stop sharing.

When both Macs have private IPv4 addresses on the same Wi-Fi or Ethernet
subnet, the helper tries direct LAN automatically. Update both checkouts
and restart the share to enable it. Tailscale carries the listing and file
requests, plus a fresh TLS certificate and single-use credential for each
file. The source briefly opens a dynamic TCP port on the matching LAN
interface. The client checks the certificate and presents the credential
over TLS 1.3 before the source sends any model bytes.

If the subnet doesn’t match or the LAN connection is blocked, the helper
copies over Tailscale. The completion message shows which path it used.
A disconnect during a copy still requires a retry.

On **`mac-mini`**, pass the local folder first and the same absolute folder
as above after the peer name. Preview the queue, then run it.

~~~sh
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --plan
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models
~~~

Existing `user@host:/folder` arguments still work. The username is ignored.
The helper uses Tailscale device names or IPv4 addresses. No SSH login or
mounted volume is needed.

The preview requests only filenames. When every selected model is already
installed or recorded, the peer can be offline. During a run, Hancho stages the
required remote files in the local folder and removes the copies after each trial. Use `--keep` to retain
copies locally. If the connection fails, restore access and repeat
the command to resume completed trials. Interrupted files start over.

### Resume after an interrupted load

Repeat the same command to retry unfinished trials. To defer a particular
variant and avoid copying its weights again, pass its catalog ID with
`--skip-model`. Repeat the flag for additional IDs. Skipped pins have no
trial result and are eligible again when you remove the flag.

~~~sh
mise eval --version=1 ~/Models --remote ok:/Volumes/Builds/Models --skip-model gguf-918bf98a2073289d
~~~

### Download a single model

**Starting with an empty folder?** Try a single 508 MiB download first.
The command below keeps the model. Repeat `--model ID` for a selection.

~~~sh
mise eval --version=1 --download --keep --model qwen3.5-0.8b-q4_k_m
~~~

### Preview or run a full sweep

A full sweep can transfer **several terabytes**. Preview the queue, variant
IDs, total transfer and peak space for new weights first. The preview builds
the tools without fetching weights, running inference or writing a report.

~~~sh
mise eval --version=1 /Volumes/Builds/Models --download --plan
mise eval --version=1 /Volumes/Builds/Models --download
~~~

- Without `--download`, automatic sweeps skip models with files missing from
  the selected folders. With it, the task
  fetches missing files from Hugging Face or the Ollama registry, one model
  at a time. It stages them under the selected folder and removes its
  temporary files after each trial. Add `--keep` to retain every
  download. Existing weights stay in place. Allow an extra 1 GiB free.
- The task runs complete local models first, then models that can be completed
  from the remote Mac, then models requiring registry downloads. Within each group,
  higher catalog scores run first. It includes the bundled models
  and standalone chat GGUFs from the shared catalog locked by Cargo. There’s
  no need to clone another repository. Use `--import-catalog /path/to/catalog-v2.sqlite`
  to select another trusted snapshot. Bundled IDs always use Hancho’s own pins.
  Automatic sweeps skip standalone pins marked unavailable, including the
  [known RNJ-1 crash](#what-ran-on-this-mac).
- For standalone files, Hancho uses Open GGUF and the embedded template.
  Registry files run independently of Ollama, template overrides and auxiliary
  layers. In a sweep, absent registry files larger than this Mac’s RAM with
  no recorded disk-backed weights appear under `not_run`. Installed variants
  still receive a load attempt. The task tries each missing file up to three
  times, resuming partial transfers when possible. It reports any remaining
  transfer failures separately, continues to other variants and exits with a
  nonzero status if downloads remain outstanding. A missing file
  leaves that variant pending. Check the named file before retrying.
  Existing files are never overwritten.

### Find and resume a report

Repeat the command after an interruption. The runner saves each completed
trial atomically, skips recorded models and retries unfinished work. It can
also pick up newly installed models. Always pass `--version`,
including on retries and previews. Use `mise eval --help` to see current
versions. Use `mise eval --version=1 --plan` to preview the default queue.

A rebuild, OS update or new catalog alone does not restart a sweep.
The default report is selected by machine, suite, retrieval size, context
settings and whether standalone catalog models are included. The runner
also recognizes older build-specific filenames and selects the most
recent matching report. It checks saved pins and trial outcomes before
appending. Invalid results, changed pins and changed prompts under the
same version stop the run and leave the report untouched.

Reports without `run.eval_version` count as version 1. The `v2` in
`context-skills-v2-64` identifies the questions, independently of this
version. The runner reads the old JSON without changing it and saves only
new trials in a sibling file such as `checks.v1.json`. Keep both files
and keep using the original command or original `--output` path.

To retry only load errors and native load crashes, first preview the
selection. Use the same machine, suite and context settings as before.
Omit `--output` to find the latest matching default report automatically.

~~~sh
mise eval --version=1 /Volumes/Storage/Models --output checks.json --retry-load-failures --plan
mise eval --version=1 /Volumes/Storage/Models --output checks.json --retry-load-failures
~~~

Each attempt writes only new results in a numbered file such as
`checks.v1.retry-1.json`. Repeating the command considers the latest
outcome for each model. Memory refusals, answer errors, completed trials
and models never attempted are excluded. Omit the retry flag to continue
unfinished work. Use a new `--run-id` for an independent recheck.

A missing or stale version stops the command before building the host.
Accept a new version by updating `--version`. This starts a separate report
from zero and keeps prior versions intact. Bump `EVAL_VERSION` in `smoke.py`
when prompts, scoring or measurement semantics become incompatible.

The report header records the starting environment. Context trials added
on a different build record the later environment on the result. For a
single-build comparison, use a new run ID.

Each Mac gets a random public alias saved under
`~/Library/Application Support/Hancho/Evals/` (or `$HANCHO_DATA_DIR/Evals/`).
Each report includes that ID, model identifier, chip, CPU and GPU core counts,
unified memory, Metal recommendation, macOS and engine revisions. No serial
number or hostname is needed. Use `--machine-id` for an existing public alias
and `--run-id` for a distinct recheck. Choose globally unique IDs using up to
64 lowercase letters, digits and hyphens. See `mise eval --help` for all options.

~~~sh
mise eval --version=1 --machine-id lab-mac-02 --run-id lab-mac-02-recheck --model qwen3.5-0.8b-q4_k_m
~~~

### Import reports from another Mac

Only [single-turn reports](../../website/public/evals/chat-checks.schema.json)
from `mise eval --version=1 --smoke` can be imported. The importer skips the `context/` subdirectory.

Copy the other Mac’s `dist/evals/` folder or individual JSON reports to the
computer where you maintain the two repositories. You only need the reports.
They include the prompt, visible replies, public machine ID and hardware
details. Review those before publishing.

From the Hancho root, use a trusted [model-catalog](https://github.com/gabriel/model-catalog)
checkout at `../model-catalog`. To set one up, run
`git clone https://github.com/gabriel/model-catalog.git ../model-catalog` once.
If it's elsewhere, pass `--catalog-dir /path/to/model-catalog` or set
`HANCHO_CATALOG_DIR`. Both checkouts need the Hancho chat import support.

~~~sh
mise eval-import ~/Downloads/evals --dry-run
mise eval-import ~/Downloads/evals
~~~

Pass several files or folders together to make one catalog release. With no
arguments, `mise eval-import` reads this checkout’s `dist/evals/`. Mise and uv
manage the tools and schema validator. No model weights or app launch are needed.

The task checks the [report schema](../../website/public/evals/chat-checks.schema.json),
hardware and test IDs, model metadata and every file checksum against the catalog.
It verifies the existing and rebuilt SQLite snapshots in a temporary directory.
The preview lists the runs and files that would change. The import updates both
working trees locally without committing or publishing anything.

- Hancho keeps each report as `website/public/evals/<run-id>.json` and adds
  the run to [the index](../../website/public/evals/chat-runs.json). Choose
  the hardware and run on the evals page or open `/evals?run=<run-id>#checks`.
- The catalog keeps the machine, test, run, trial and exclusion rows under
  `catalog/data/` and rebuilds `Sources/ModelCatalog/catalog-v2.sqlite`.
  Each catalog check links back to its run.

Importing the same report again makes no changes. After resuming `mise eval --version=1 --smoke`,
import the updated file to add trials, including newly installed models
previously screened out by size. Existing trials must match. For a fresh
measurement, give `mise eval` a new `--run-id`.

### What counts as a pass

- Each trial waits for the native load event,
  checks the API model and context, then streams each request independently. A completed stream
  must agree with the native token counts. The runner closes the host and
  saves the result before continuing.
  A fatal signal during loading saves a `load_crash` result with just the
  pin, timestamp and signal. It stops the runner for investigation.
- An unexpected host exit during startup, load or generation, a watchdog
  timeout or a critical pressure interruption leaves the trial unfinished. The runner
  prints the cause, removes temporary files and checks memory before moving
  on. It waits up to 30 seconds for critical pressure to drop to warning or
  normal. If any trials were interrupted, the command lists their IDs and
  exits with a nonzero status after the sweep.
- Persistent critical pressure, a broken memory sampler, explicit termination,
  fatal signals and malformed streams stop the run. The runner rejects
  duplicate JSON fields in responses and memory readings. Keep process logs local.
- `addition-v1` asks “What is 17 + 25? Reply with only the number.” with
  `think=false` and a 128-token cap. A normal stop with exactly `42` after
  trimming whitespace passes. A correct equation with extra text is a
  mismatch. A length stop is always truncated. Other outcomes distinguish
  empty text, memory refusal, load failure and generation failure.
- By default, Hancho chooses its own context, microbatch and KV cache. Load time includes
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
Ollama requires a SHA-256 blob name. The comparison runner reuses the
source file’s verification attribute when size and modification time match.
Otherwise, provide the known digest with `--source-sha256 HEX` or run
`hancho verify ID` before starting the comparison.
Ollama can rewrite a GGUF during import. The report records the original
blob name in `sourceSHA256` and Ollama’s manifest digest in `sha256`.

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
