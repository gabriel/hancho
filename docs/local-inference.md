# Local inference on a 32 GiB M2 Pro

Hancho ran the [Qwen4 35B-A3B IQ3_XXS GGUF](https://huggingface.co/bartowski/Qwen4-35B-A3B-GGUF)
on a 32 GiB M2 Pro with macOS 27.3 and the embedded Metal backend. Hancho
automatically fits the chat window, batch and cache precision to available
memory. Standard precision, a 32,768-token window and a physical batch of
512 fit comfortably here. The forced 8-bit runs below were comparison tests.

For fast drafting, try **Off** in the thinking menu. For calculations, try
**Low** or **High**. In one budget exercise, faster replies sometimes got
the arithmetic wrong. With reasoning enabled, Qwen checked the maximum of
36 guests and the cost of a 37th correctly. First visible text could take
several seconds. This is a small example, not a quality ranking. See the
[model card](https://huggingface.co/Qwen/Qwen4-35B-A3B#thinking-control)
for the thinking and sampling settings.

## Follow-up performance

The tests used Hancho’s optimized native runtime with thinking off. Each
pair used the same prompts. Output rate includes prompt evaluation and
excludes the model load. First text is the time from starting inference to
the first visible response. Sampling produces different lengths and answers.

| Chat and cache | Before | With reply reuse |
| --- | ---: | ---: |
| Median first text, 9 short follow-ups, standard | 0.448 s | 0.327 s |
| Median first text, 9 short follow-ups, 8-bit | 0.456 s | 0.320 s |
| Median first text, 3 follow-ups after 396–729 output tokens, standard | 1.333 s | 0.320 s |
| Output rate, 10 turns, standard | 25.48 tokens/s | 26.27 tokens/s |
| Output rate, 10 turns, 8-bit | 24.99 tokens/s | 26.13 tokens/s |

The short chat revised a book swap budget and invitation, generated a
calculation and checked previous details. The longer answers were a repair
fair guide, a revised handout and a sign-up form. The updated runtime reused
all previously decoded tokens for every follow-up in both exercises.
A rewritten assistant cue can use the earlier prompt checkpoint. Edited
history, different thinking settings and new chats can require a fresh prefill.

Cold starts that read most of the weights from storage took about 20–24
seconds. Reopening with the file in the macOS cache took about 1.4 seconds.
Subsequent messages keep the model loaded. See **Model Status** for memory
and **Details** in the menu bar for prompt reuse. Select the model in
**Model Status** for timings and the active cache mode.

In a separate ten-turn chat in the desktop app, the last reply reused
1,472 of 1,533 input tokens, began in 0.42 seconds and averaged 25.8
tokens/s. The two budget questions with thinking set to Low took 4.74
and 11.18 seconds to show their first text. Available memory fell to
5.99 GiB and returned to about 22 GiB after unloading. The conversation
was still present after quitting and relaunching Hancho.

### A conversation longer than 32,768 tokens

A separate test supplied a 33,555-token inventory of 2,472 tickets. The
initial window was too small. Hancho released the first allocation and
selected 65,536 tokens, a 512-token physical batch and an 8-bit cache.
Qwen4 found the three exceptions at tickets 20, 1,236 and 2,453, recalled
them in order and applied a correction to the middle ticket.

Loading and resizing took 14.3 seconds. First text took another 106.8
seconds, down from 127.9 seconds in a run with a physical batch of 128.
The two follow-ups reused 33,583 and 33,659 tokens and began displaying
text after 0.39 and 0.36 seconds. The lowest estimated available memory
was 6.14 GiB. A large initial prompt is still expensive.

I also split the same 2,472 tickets across four messages, then asked two
follow-up questions. The fourth message pushed the chat past 32,768 tokens.
Reloading and processing all 33,714 input tokens took 104.47 seconds to
first text. With state transfer, Hancho kept 25,058 of 33,753 input tokens
and displayed the first text after 34.54 seconds, a 67% shorter wait. These
times include the resize. The input counts differ slightly because Qwen
generated different earlier answers. Both runs used standard cache.

The transfer and resize took 0.68 seconds. Estimated available memory stayed
above 5.94 GiB throughout that run. The next two replies started in 0.40 and
0.36 seconds. Qwen listed the three exceptions in order and moved ticket
1,236 from the paper box to the blue box without changing the other two.

### Speculative decoding

This file also contains a multi-token prediction head. I tested it outside
Hancho with a guarded build of llama.cpp’s [speculative decoding example](https://github.com/ggml-org/llama.cpp/blob/6a72ead8115d17ffe8d37bd32d49cd1135548f96/examples/speculative-simple/speculative-simple.cpp).
Each pair used the same prompt, seed, standard cache, 32,768-token window
and sampling settings. The [draft-mtp mode](https://github.com/ggml-org/llama.cpp/blob/6a72ead8115d17ffe8d37bd32d49cd1135548f96/docs/speculative.md)
proposed one token at a time for the main model to verify.

| Prompt | Ordinary tokens/s | With prediction | Drafts accepted |
| --- | ---: | ---: | ---: |
| Repair fair guide | 29.61 | 29.61 | 54% |
| Python class with tests | 30.37 | 37.09 | 93% |
| Festival program | 30.23 | 29.70 | 50% |

Rates include prompt evaluation and exclude load. These are single samples
with different generated text. Prediction used about 565 MiB more peak
Metal memory. The gain depended on the content, so Hancho keeps ordinary
decoding and reuses completed replies across turns.

## What fit in memory

The 26.00 GiB file includes a 10.73 GiB per-layer token embedding table.
[llama.cpp’s Qwen4 loader](https://github.com/ggml-org/llama.cpp/blob/6a72ead8115d17ffe8d37bd32d49cd1135548f96/src/models/qwen4exp.cpp#L235-L236)
marks this table for lazy access. With memory mapping enabled, the runtime
reports it separately. Accessed pages can still occupy RAM. The 32,768-token
standard configuration allocated 14.81 GiB of weights, 863 MiB of cache
and state, and 562 MiB of compute buffers.

| Window reserved | Cache | Model buffers | Peak Metal allocation | Available before | Lowest available |
| ---: | --- | ---: | ---: | ---: | ---: |
| 32,768 | Standard | 16.20 GiB | 15.67 GiB | 23.40 GiB | 7.36 GiB |
| 32,768 | 8-bit, forced | 15.84 GiB | 15.31 GiB | 23.61 GiB | 6.06 GiB |
| 65,536 | Standard | 16.99 GiB | 16.45 GiB | 23.39 GiB | 6.61 GiB |
| 98,304 | Standard | 17.78 GiB | 17.23 GiB | 23.48 GiB | 6.03 GiB |
| 131,072 | Standard | 18.57 GiB | 18.01 GiB | 23.59 GiB | 5.13 GiB |
| 196,608 | 8-bit, automatic | 17.95 GiB | 17.37 GiB | 23.60 GiB | 5.62 GiB |
| 262,144 | 8-bit, automatic | 18.92 GiB | 18.33 GiB | 23.55 GiB | 4.80 GiB |

Model buffers and Metal allocations overlap on unified memory. Do not add
them together. Available memory is a system-wide estimate. It changes with
other applications, cached files and compression, even within a single chat.
The largest completed allocation establishes a working point on this machine.
It does not establish a safe maximum for every workload.

The first two rows used ten-turn chats. The larger windows used separate
allocation probes against the same shared loader, each followed by three
short questions. They measure reservation cost, not retrieval accuracy at
those lengths. Each process unloaded before the next test. A separate test
watchdog sampled pressure, VM counters and Metal allocation about every
100 ms. It stopped several preliminary runs when compressed memory grew
by over 512 MiB, even with normal pressure. No test required raising system
limits or locking pages. Pressure stayed normal and the system swap-out
counter did not increase. Existing swap was already in use.

## Runtime policy

- Measure candidates with llama.cpp’s [allocation estimator](https://github.com/ggml-org/llama.cpp/blob/2bbde6cd123cb9e344cb7fe4f58746c7f28a204d/common/fit.cpp).
  Use both the host and Metal budgets. On this Mac, Metal reported a
  recommended working set of 24.96 GiB. [Apple describes it as a performance estimate](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize).
  [The backend](https://github.com/ggml-org/llama.cpp/blob/2bbde6cd123cb9e344cb7fe4f58746c7f28a204d/ggml/src/ggml-metal/ggml-metal-device.m#L1519-L1525)
  subtracts the device’s current allocations. Other apps also need system RAM.
- Estimate available RAM from physical memory less wired, private and
  compressed pages, adding back purgeable pages. Keep 2 GiB in reserve
  during initial fitting and leave at least one quarter of the recommended Metal
  working set or 4 GiB, whichever is higher. These constraints overlap.
- Try the full window with standard cache first. Reducing the physical
  batch from 512 to 128 saved 423 MiB, but time to first text on a
  2,022-token prompt rose from 5.4 to 7.4 seconds. Use the smaller batch
  when necessary, then try 8-bit cache. At 32,768 tokens, Q8 saved another
  370 MiB in cache and state. If necessary, search smaller windows.
- If no candidate fits, try the minimum window with a physical batch of
  128 and 8-bit cache first. At normal or warning pressure, the retry may
  count up to a quarter of installed RAM in additional pageable memory.
  Total availability stays within the sum of free, active and inactive pages.
  Keep the 2 GiB host reserve. At normal pressure, allow the full
  recommended Metal working set less current allocations, even when the
  device estimate exceeds free and cached memory. At warning pressure
  keep the ordinary Metal reserve. Critical or unknown pressure blocks
  this retry. Exact GGUF evals apply the same limits.
  See [unified memory measurements](unified-memory.md) for the limits,
  failed loads and larger-model trials. The catalog and first pass
  continue to exclude pageable app memory.
- After admitting the minimum on a retry, load the weights once. Before
  creating a context, check how much free and cached memory remains above
  the 2 GiB reserve. Check remaining Metal separately. Search for the
  largest fitting window up to the original target with the same cache
  precision and microbatch. Charge just the cache, state and compute
  buffers against those new limits. Keep the full estimate within both
  original budgets. Sample memory after each probe. If the budget drops
  below a previously accepted candidate during the search, look below
  that candidate once more. If the larger allocation fails, release it
  and try the admitted minimum once.
- For a long conversation, use the template’s actual token count plus the
  output allowance. Try one larger window, up to 262,144 tokens and the
  model’s own limit. Refuse a fit that would omit part of the prompt.
  On a foreground retry, use the capacity llama.cpp reports up to
  that target. The backend [rounds up to 256-token blocks](https://github.com/ggml-org/llama.cpp/blob/2bbde6cd123cb9e344cb7fe4f58746c7f28a204d/src/llama-context.cpp#L470-L485).
  For example, a Muse inventory prompt needed 4,664 tokens including
  reply space. Its follow-up needed 4,704. Both fit in the same
  4,864-token allocation, so Hancho can reuse the prompt.
- When the live tokens match the new prompt and the file is unchanged,
  keep the same weights and cache precision if a state transfer fits.
  Include the previous allocation, the new context and the temporary
  [llama.cpp sequence state](https://github.com/ggml-org/llama.cpp/blob/2bbde6cd123cb9e344cb7fe4f58746c7f28a204d/include/llama.h#L906-L926)
  in that check. Limit the transfer to 768 MiB, allow 3 GiB for the host
  and use a 128-token physical batch. Free the old context before creating
  its replacement. Unmap the temporary pages immediately after restoration.
  If transfer is unavailable, release the model and fit a fresh window
  for the full history. No partial reply is replayed.
- [Between replies](unified-memory.md#when-the-window-changes-between-replies),
  use the last completed input and output counts, plus 512 tokens for a
  follow-up and 2,048 for a reply. To shrink, round that need up to a
  power of two, with a 4,096-token floor. Skip the change if it would
  discard live tokens or fail to reduce buffer use. Release the old
  context before creating a smaller one. Retain the weights, discard
  cached prompt state and replay the saved conversation on the next send.
  If allocation fails after release, unload and allow a fresh load on send.
- For optional growth, aim for 32,768 tokens or the next power of two
  that covers the recent exchange, a reply and the larger of 512 tokens
  or a quarter of recent usage. Respect both the model and 262,144-token
  limits. Look for at least 25% growth or 1,024 extra tokens, whichever
  is larger, unless the target is closer. Use a 128-token microbatch
  and keep cache precision. Budget the whole new context and up to
  768 MiB of sequence data **alongside** the current window, leaving
  3 GiB of free and cached memory. Require normal pressure and ordinary
  Metal headroom. Verify restored positions before switching. A failed
  optional growth leaves the original window available.
- Check pressure before starting. An unreadable or unknown level blocks
  the request. A warning allows loading and generation to continue.
  On a macOS [critical event](https://developer.apple.com/documentation/dispatch/dispatchsource/memorypressureevent),
  cancel active work and release the model. A stopped answer remains
  visible. For an unanswered turn, restore the draft if the composer is
  still empty. [Activity Monitor’s Memory Pressure graph](https://support.apple.com/guide/activity-monitor/view-memory-usage-actmntr1004/mac)
  is a better guide than counting free pages alone.

## Qwen4 35B A3B IQ1_M

The 20.42 GB IQ1_M download can use the entire 2,048-token reply allowance
without showing an answer. On this Mac the checksum-verified file loaded at
32,768 tokens with standard cache and 9.20 GiB of buffers. At High it spent
65 seconds generating without returning text on a short addition question.
With thinking Off it produced text but sometimes repeated a phrase until
the limit. For more reliable answers use the IQ3_XXS download above.

Hancho chat starts this IQ1_M build with thinking Off. An explicit choice
in the chat takes priority. The local API keeps the catalog default unless
the request overrides it. With Ollama, send `"think": false` to request
a direct answer. To check the actual file through Hancho’s loopback server,
set `HANCHO_TEST_DIR` to the model folder and run
`mise exec -- scripts/with-build.sh cargo test --locked qwen4_direct_reply -- --ignored`.
The test checks for visible text. It does not score accuracy.

## Muse Glimmer 1.5 30B

The [UD-IQ3_XXS build](https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF/blob/3fd47b689ebdc2e160b537717cae869a85e1811a/Muse-Glimmer-1.5-30B-UD-IQ3_XXS.gguf)
needs an estimated 12.45 GiB at 4,096 tokens with 8-bit cache and a physical
batch of 128. This comes from llama.cpp’s allocation estimator using the
GGUF metadata and tensor sizes. It includes compute buffers and excludes
the 2 GiB host reserve.

For example, a 32 GiB Mac can have 61% available with 11 GiB free or cached
and 8.5 GiB of pageable app memory. The first pass leaves 9 GiB for the
model. The retry counts up to 8 GiB more, allowing this build to load if
Metal also has room and pressure stays below critical.

### Why a new chat can use more than 4,096 tokens

This file declares a training context of 1,048,576 tokens. Hancho aims for
32,768 in a new conversation. The previous retry always stopped at the
minimum. Here are the estimates from this GGUF with Q8 and a 128-token
microbatch. The 12.21 GiB of weights are constant across rows.

| Tokens | Cache and state (MiB) | Compute (MiB) | Total (GiB) | Metal portion (GiB) |
| ---: | ---: | ---: | ---: | ---: |
| 4,096 | 114.56 | 128.67 | 12.45 | 11.73 |
| 8,192 | 225.06 | 132.67 | 12.56 | 11.84 |
| 16,384 | 446.06 | 140.67 | 12.78 | 12.06 |
| 32,768 | 888.06 | 156.67 | 13.23 | 12.50 |

The difference from 4K to 32K is **801.5 MiB**. In a replay with 4.16 GiB
free or cached after loading weights, 2.16 GiB remains above the reserve.
The 32K cache, state and scratch buffers need about 1.02 GiB. With enough
Metal and room in the original budgets, the retry selects 32,768. The
additional 3.50 GiB of pageable app memory in the reported 7.66 GiB
total does not fund this expansion. These are budget checks using a
reported snapshot. Live memory changes between loading and generation.

With the wider total held at 7.66 GiB and the initial budgets above,
the same search measured the following windows directly from the GGUF.
The replay assumes a 24 GiB Metal recommendation, no other allocations
in the app and warning pressure. At normal pressure the 4.16 GiB example
also reached 32,768 tokens.

| Free and cached after weights (GiB) | Selected tokens |
| ---: | ---: |
| 2.00 | 4,096 |
| 2.50 | 13,568 |
| 2.75 | 22,784 |
| 3.00 | 32,000 |
| 4.16 | 32,768 |

### Growing a loaded 4K chat while idle

The old 4K window stays allocated until the new window works. A separate
replay used the same GGUF estimates, normal pressure, enough Metal space
and a 64 MiB state copy. The idle fit leaves 3 GiB for the host.

| Free and cached with 4K loaded (GiB) | Selected tokens |
| ---: | ---: |
| 3.25 | 4,096 |
| 3.50 | 11,264 |
| 3.75 | 20,480 |
| 4.00 | 29,696 |
| 4.16 | 32,768 |

The state copy depends on the chat. At 4.16 GiB with a 256 MiB copy,
the result drops to 28,672. At warning pressure optional growth waits.
The production search matched an exhaustive comparison of the measured
costs in 2,809 checks, including exact and one-byte-short budgets.

With a one-layer Metal fixture, two low-memory samples supplied to the
app reduced a 32,768-token window to 4,096 for a short chat and 16,384
for an 11,027-token input. The next send reprocessed the saved messages.
After the longer chat grew back to 32,768, it reused 11,109 of 11,221
input tokens. A separate run with the first message edited reused zero.

### Checking cache transfer on real models

On a 24 GiB M4 Pro, a CPU diagnostic memory-mapped Muse Glimmer with
weight repacking off, a Q8 cache and a 128-token microbatch. At 32,768
tokens it predicted “Paris” for “The capital of France is”. The diagnostic
asked the native runtime to shrink to 4,096, then replayed the first five
tokens. When pressure returned to normal, the runtime copied 142,864 bytes
of state and restored 32,768 tokens. It reused all five prefix tokens and
predicted the identical next token (13796). The weights stayed loaded.
This checks Muse’s cache on CPU. The app’s Metal load was 4,147 MiB short
in a separate attempt on the same Mac.

For the Metal path, a headless Hancho chat with Qwen 3.5 0.8B Q4_K_M
answered “42” for 17 + 25. After two simulated low readings it shrank
from 32,768 to 4,096, released 739.77 MiB of buffers and answered “84”
when asked to double the answer. The live timer restored 32,768 within
43 seconds of starting the test. The model reused 44 of 75 input tokens
and answered “85” when asked to add one. The return to 32,768 added
343 MiB because both resizes used a 128-token microbatch, down from 512
at load. A second timed run reproduced all three answers and the resize.
With sustained warning pressure a separate run stayed at 4,096.

### Checking generation at 32K

On the 24 GiB M4 Pro during this test, Hancho's Metal path reported a
9.07 GiB unified budget, below the 12.45 GiB minimum. A separate CPU
diagnostic memory-mapped the same GGUF with weight repacking off and
allocated a 32,768-token Q8 window. It returned “42” for 17 plus 25
after 651 seconds including load, using 166 input tokens and generating
31 tokens. Pressure stayed at warning. The CPU run confirms the model
can generate at this window size. Hancho uses Metal for chat.

To exercise the foreground retry on Metal under controlled conditions,
a one-layer fixture used Hancho’s session with the retry selected
explicitly. The first 4,577-token prompt previously overflowed the 4,096
window. The updated runtime started at 32,768 and answered it. A second
prompt with 31,202 input tokens plus a 2,048-token reply allowance
grew to 65,536. The runtime transferred 677,600 bytes of state and reused
all 4,578 tokens from the first exchange.

### Two live turns on a 24 GiB M4 Pro

Using the full checksum-verified file and Low reasoning, Hancho’s native
chat runtime loaded a 4,096-token window with 8-bit cache in 3.61 seconds.
It reported 12.44 GiB of buffers. The first prompt asked for 17 plus 25
and got “42” in 5.50 seconds. Asked to double that answer, the model
replied “The double is 84.” in 5.42 seconds, reusing 164 input tokens.

Pressure rose from normal to warning at the start of generation and stayed
there through both replies. System swap usage grew by about 0.5 GiB during
that run. In separate attempts with less memory available, the ordinary
fit declined the load and a fixed-window diagnostic reached critical
pressure and was cancelled. The successful run used the bounded retry.
These timings are a single example with the model already in the file cache.
