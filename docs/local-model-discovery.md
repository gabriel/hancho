# Choosing a local model

**Models → Local Models…** opens in **List** with the highest
**Score** first. Click a heading to sort by that column, then click it again
to reverse the order. Missing values stay at the end in either direction.
Hancho remembers your sort and layout.

## Estimated speed

**Est. tokens/s** shows the estimated range of output tokens per second on
your Mac in **List** and **Families**. Click the heading or choose it from
the sort menu to put the fastest models first. Click again for slowest first.
Hancho compares the midpoint of each range and breaks ties by model name.
Models without an estimate show a dash and sort last in both directions.
In narrow windows, use the sort menu to bring **Size** or **Active** into view.

The download dialog and **Model Status** show the same range. It assumes
a loaded model and a short conversation. Long prompts, cache settings, GPU
core count and other apps can change the rate.
**Last reply** measures a real response including prompt processing and
reasoning. Both exclude loading time.

Hancho calculates the estimate offline. It needs a recognized Apple silicon
chip, Metal, the recommended RAM and catalog parameter counts. A missing
estimate leaves the usual fit checks and model selection unchanged.

The starting point is the average [llama.cpp Metal generation rate](https://github.com/ggml-org/llama.cpp/discussions/4167)
for Llama 7B Q4_0 on the same chip, rounded across tested GPU configurations.
Hancho scales this by the ratio of the reference cost to the model’s cost.
For a model with active parameter fraction `f`, the approximate cost per
token in GiB equivalents is `resident GiB × f + 1 + 4.8 × (1 − f)`.
The dense reference costs `3.56 + 1`. The fixed term allows for work beyond
reading weights on small models. The sparse term accounts for the extra
work of selecting and running experts. It was tuned to the
[Qwen4 IQ3_XXS run on an M2 Pro](local-inference.md#follow-up-performance).
The displayed range extends 25% either side as a rough guide. Actual
speeds can fall outside it, especially on other sparse architectures.

## Popularity

**Popularity** shows the number of [Hugging Face downloads](https://huggingface.co/docs/hub/models-download-stats)
across the source repository since publication. Hover over a count for the
repository name and snapshot date. Quantizations from the same repository
share one total. Different publishers can have different totals for the
same model. A dash means the count is unavailable.

Click **Popularity** for the most downloads first and click again for
the fewest. **Score** continues to rank capability and **Download** sorts
by file size. The catalog supplies the counts, so browsing works offline.
Displaying them makes no request to Hugging Face.

## Compare one family

In **Families**, expand **Qwen → 4.x** to see the Qwen4 builds. Collapse
**4.x** to hide just that version or **Qwen** to hide all its versions.
Groups remember their state across searches, catalog refreshes and
relaunches. The number beside a family counts its matching models. Hover
over a version for its count. **Filters → Expand All Families** reopens
every group.

Click the filter icon at the right of a family row to show only that
family, even when it’s collapsed. You can also
choose a family from **All Families** in either layout or Control-click a
model. Search, filters and **Archived Models** still apply within the
selected family. Choose **All Families** or click the × to return to the
previous layout and its saved groups. Shuffle picks only visible results.
Hiding a selected model closes its details and leaves any transfer running.

[Unsloth’s Qwen4 35B A3B builds](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)
range from UD-IQ1_S through UD-Q8_K_XL. Each row installs two GGUF files
with one progress bar. The second holds a lookup table that llama.cpp maps
from disk. Download size includes both files. Resident weights exclude the
mapped table. These examples use decimal GB and exclude cache and runtime buffers.

| Recommended Mac RAM | Build | Resident weights | Download |
| ---: | --- | ---: | ---: |
| 24 GB | UD-IQ3_XXS | 17.3 GB | 28.8 GB |
| 32 GB | UD-IQ4_XS | 20.5 GB | 32.0 GB |
| 48 GB | UD-Q4_K_XL | 25.1 GB | 36.6 GB |

Keep both numbered files together. If a download stops, choose **Download**
again to resume. The existing single-file IQ3_XXS and IQ1_M downloads
remain available with their original IDs and chat history.

**Size** counts parameters in billions (B) or millions (M). **Active**
counts the parameters used per token, including effective counts where
published. **Download** sorts by file bytes. **Quant** identifies the
quantization method and **Variant** its grade.

**List** shows the build specs side by side. **Families** keeps them in
the model name. Choose **Size**, **Active**, **Quant**, **Variant**,
**Context** or **Released** from the sort menu to see that column in
place of **Est. RAM**.

Versions stay in model names. Choose **Version** in the sort menu to put
newer versions first, such as 3.10 before 3.9. Choose it again to reverse
the order. The sort menu also includes fields hidden in a narrow window.

## How the score works

Qwen4 35B A3B shows **24**, the [Artificial Analysis Intelligence Index](https://artificialanalysis.ai/models/qwen4-35b-a3b)
at Xhigh, checked December 29, 2026 UTC. All quantizations share this
base-model reference. It does not rate the individual files or change
Hancho’s default High reasoning effort. Local checks and speed measurements
remain separate. The index uses a different scale from the scores below.

Models without an index use a capability score out of 100. Expand a row for
the evidence behind it. In short windows, choose **Benchmarks** to see the
tested files and hardware. The details identify estimates and scores
measured on this download. Speed, fit, release date and download state have
no effect on the ranking. Small differences across builds or tests may
not carry over to your tasks.

### Consumer hardware results

[Kingy AI’s Local AI Scoreboard](https://kingy.ai/local-ai-scoreboard/)
runs nine practical tasks three times each using llama.cpp. Tasks include
building sites, fixing bugs, answering questions about a report and
using tools. Each task has equal weight. Hancho uses the median quality
across selected Mac configurations, or other non-rented consumer machines
where no Mac results exist. The measured tokens per second apply to the
listed hardware, model build and test settings.

The [reviewed edition](https://github.com/kingy-ai/open-data/tree/e2f698a066aaf0e6fd474f3f0e900c5e04004c65/datasets/kingy-local-ai-scoreboard)
uses job set 0.3 and the December 27, 2026 grading. If the GGUF’s full
SHA-256 matches, Hancho uses that result directly. For example, Kingy AI
measured Qwen3 8B Q4_K_M at 69.8, 66.1 and 73.8 across three Macs, giving a
median of **69.8**.

### Estimated scores

Hancho uses the first available baseline, in this order.

1. The Kingy AI median for other explicitly matched builds of the same
   release. The details list which files were actually tested.
2. The upstream model’s general [Epoch AI Capabilities Index](https://epoch.ai/eci),
   minus 60 and limited to 0–100. It describes the model before quantization.
3. A rough estimate starting at 50 for 4B parameters. Add five points per
   doubling or subtract five per halving, within 25–70. Unknown size starts
   at 50. This cannot distinguish equally large models on its own.

For estimates with [Fritz chat checks](https://github.com/gabriel/fritz/blob/d1c57ba71d0a40be88fae7d8a82d90c144b885ce/evals/results/2026-12-14-local-models.md)
on the exact download, the baseline contributes 70% and each pass adds
ten points. The checks cover retaining details, revising an answer and
calculating a departure time. Hancho excludes two file tasks. Without
checks, the baseline stands alone. Opening a similarly named GGUF from
disk never copies a catalog score or test result.

For Qwen4 35B-A3B, Kingy AI tested two **different** builds on Macs.

| Tested build | Mac mini | Quality | Tokens/s |
| --- | --- | ---: | ---: |
| UD-IQ2_XXS | M6, 24 GB | 96.5 | 47.9 |
| UD-Q4_K_M | M5 Pro, 64 GB | 95.7 | 55.8 |

These historical measurements apply to the tested builds. The single-file
IQ3_XXS passed all three Fritz chat checks and IQ1_M passed none.
Those checks still inform **For This Mac**. They do not alter the
Artificial Analysis score. The Kingy AI results and
[Epoch AI data](https://epoch.ai/data/eci_scores.csv) are attributed under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## For This Mac

Choose **For This Mac** from the sort menu for a short list of compatible
models with recorded chat results. The compact chat picker keeps this
hardware-aware order within its recent, installed and available choices.

1. Apply the chosen search, filters and archive view. **Runnable** is optional.
   Installed or running archived weights stay in the main list.
2. Put downloads meeting the hardware requirements and fitting the memory
   budget first. Within each group, order by conversation checks passed.
   The order is three, two, unknown, one, then zero. Unknown results get a
   chance ahead of models that missed most checks.
3. Break ties with a recorded run of that exact download on the same chip and
   memory size, then newer release date and model name. The budget updates
   when the window becomes active, the loaded model’s allocation changes or
   you choose **Refresh Catalog** (⌘R). Download progress and individual chat
   tokens leave the order alone.
4. For an unsearched list, bring forward up to three current models
   from different families that meet the requirements, pass all three checks
   and have no recorded runtime failure. Each appears once. If none qualify,
   skip this section.

## Reading the memory estimate

**Est. RAM** combines resident weights and the KV cache at the reference
window. Hover for the token count. **Likely fits**, **Runnable** and the
shortlist use the budget shown beside the Mac's installed RAM.
Hancho caps it at 75% of installed RAM,
reserves 2 GiB of available system memory and leaves at least 4 GiB or a
quarter of Metal's recommended working set free, whichever is larger. The
lower of the system and Metal budgets applies because they share memory.

The budget already counts reclaimable file cache and purgeable pages as
available. It treats other apps’ private memory as occupied, even if macOS
could page it out. For example, a 32 GB Mac showing 7.6 GiB for models may
have more room after you close other apps and refresh the catalog.

For example, Qwopus3.8 27B Flash needs an estimated 15.66 GiB for weights
and 16.15 GiB for cache at 262,144 tokens. The combined 31.80 GiB rounds
to **32G**. At an 18.72 GiB budget this shows **Less context**. A shorter
window may fit. If the weights alone reach the current budget but would
fit with other apps closed, the row shows **May fit**. **Low memory** means
the Mac has no model budget left after reserves or the weights would use
up the maximum budget even without competing allocations. None of these
states qualifies for **Runnable** or automatic picks.

**Test** reports historical minimum available memory. Current warnings take
priority, and the expanded row keeps the recorded measurements. The
[runtime](local-inference.md) measures the full allocation at load time,
including compute buffers. It chooses the window and cache precision
automatically and can decline a load if memory is tight.

## Why these controls

- **List and Families** present the same results. A [segmented control](https://developer.apple.com/design/human-interface-guidelines/segmented-controls)
  in the toolbar changes their arrangement. Each family follows its highest
  ranked match. Search and any still-visible selection survive the switch.
- **Released**, **Runnable** and **Pick a Random Model** answer separate
  questions. [LM Studio](https://lmstudio.ai/changelog/lmstudio) also separates
  hardware fit from sorting. [Google's guidance on ranking](https://developers.google.com/machine-learning/recommendation/dnn/re-ranking)
  treats freshness and diversity separately. Here one pick per family keeps
  variants from filling the shortlist. Shuffle samples the visible results,
  excluding the current selection, and only opens the row.
- **One expanded row** keeps nearby alternatives visible. It follows Apple's
  [disclosure guidance](https://developer.apple.com/design/human-interface-guidelines/disclosure-controls)
  and the [progressive disclosure principle](https://www.nngroup.com/articles/progressive-disclosure/).
  The selected row contains the description, evidence, memory recommendation,
  destination and actions. Arrow keys change selection. Escape or the
  disclosure arrow collapses the row.
- **Download progress** stays with the model. A known total produces a bar and
  percentage. An unknown total uses an indeterminate bar, following Apple's
  [progress guidance](https://developer.apple.com/design/human-interface-guidelines/progress-indicators).
  Expand for bytes, speed, remaining time when available, and Stop or Retry.
  Finishing a download leaves **Use Model** as a separate decision.
