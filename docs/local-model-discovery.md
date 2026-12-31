# Choosing a local model

**Models → Local Models…** starts with **GGUF**. Use the format menu to
browse [MLX or Safetensors downloads](getting-started.md#safetensors-and-mlx)
separately in either layout. Switching formats leaves downloads running.
The chat picker includes installed models from all three formats.
**Refresh Catalog** (⌘R) updates all three lists together. It leaves your
downloaded files in place.

The catalog opens in **Recommended** with the highest base
model **Score** first. Click a heading to sort by that column, then click it again
to reverse the order. Missing values stay at the end in either direction.
Hancho remembers your choice of variants, sort and layout.

## Recommended variants

**Recommended** shows one file per model and repository. Select it to see
how much of the model budget is likely to remain at the estimated context
length. When the cache size is unknown, the estimate covers weights alone.
Choose **All Variants** above the list or in the file details to compare
other builds. Your search and filters still apply.

Hancho applies those filters first and considers only files that likely fit
at the reference window. It skips known runtime failures and files that
failed most of the three chat checks. If none qualify, the model drops out
of Recommended. Close other apps and refresh the catalog to check again,
or choose **All Variants** to see what ruled a file out.

Within each group, Hancho favors more passed chat checks, then a recorded
run on the same chip and RAM size. It prefers at least 1 GiB of headroom,
then higher precision up to four bits. Among otherwise equal options it
prefers installed files, faster estimates and smaller downloads, in that
order. This is a rule of thumb. The runtime measures actual memory at load
time. Sorting the list leaves the choice of file alone.

## Compare quantizations

In **All Variants**, expand a model with a variant count in **List** or **Families** to see
its files. Hancho groups builds with the same catalog display name and
source repository. The parent shows shared details such as score and
popularity once. Each file shows its quantization, estimated speed,
estimated RAM, memory fit and download status. Select a file to see its benchmarks and setup.
Closing the group leaves active downloads running.

Search and filters apply to individual files. A single matching file opens
directly. Sorting orders files within each group and places the group by
its first file. For example, sorting by **Download** puts the model with
the smallest matching file first. **For This Mac** marks the recommended
file in each group of picks.

## Estimated speed

**Est. t/s** shows one estimate of output tokens per second on your Mac
in **List** and **Families**. Hover for the full range. For example, a range
of 10–17 tokens per second has a midpoint of **13.5**. Click the heading or
choose **Est. tokens/s** from the sort menu for fastest first. Click again
for slowest first. Hancho breaks ties by model name.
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
across the source repository since publication. Counts of 1,000 or more
appear as **10.3K**, **3.7M** and so on. Hover for the exact count, repository
name and snapshot date. Sorting uses the full count. Quantizations from
the same repository share one total. Different publishers can have
different totals for the same model. A dash means the count is unavailable.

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
previous layout and its saved groups. Shuffle can reveal a variant in a closed model group within the visible results.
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

The file label includes both method and grade, such as **UD-IQ3_XXS**.
Choose **Quant** or **Variant** from the sort menu to sort by either part.
In **Families**, choose **Size**, **Active**, **Context** or **Released**
to see that column in place of **Est. RAM**.

**Family** and **Version** stay in the sort menu without separate columns.
Choose **Version** to put newer versions first, such as 3.10 before 3.9.
Choose it again to reverse the order. The sort menu also includes fields
hidden in a narrow window.

## How the score works

**Score** sorts by the base model’s
[Artificial Analysis Intelligence Index](https://artificialanalysis.ai/methodology/intelligence-benchmarking)
from the signed catalog. Hover over a model heading’s score for the tested
configuration, source and date. The heading shows a score only when the
files agree on that result. A dash means there is no shared result.
Models without a score sort last in either direction.

Individual files leave **Score** blank, even when a search or filter leaves
a single download. For example, **24** in the December 29, 2026 snapshot
belongs to [Qwen4 35B A3B at Xhigh](https://artificialanalysis.ai/models/qwen4-35b-a3b).
IQ1_M and IQ3_XXS have their own chat checks. Hancho starts
[IQ1_M](local-inference.md#qwen4-35b-a3b-iq1_m) with thinking Off.

[Kingy AI](https://kingy.ai/local-ai-scoreboard/) measurements show tokens
per second for the listed hardware and files. In a short window, choose
**Throughput** to see them. The details distinguish this download from
other builds of the same release. The [chat check results](https://github.com/gabriel/fritz/blob/d1c57ba71d0a40be88fae7d8a82d90c144b885ce/evals/results/2026-12-14-local-models.md)
inform **For This Mac** separately.

The Kingy AI results and [Epoch AI data](https://epoch.ai/data/eci_scores.csv)
are attributed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## For This Mac

Choose **For This Mac** from the sort menu for a short list of compatible
models with recorded chat results. The chat picker uses this order for
available downloads. Under **Installed**, the models you selected most
recently come first. Models with no selection history follow in descending
**Score** order, with unscored models last. Ties keep the **For This Mac** order.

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

In **List**, **Est. RAM** stays visible beside **Download** even in narrow
windows. Click the heading for the smallest estimates first, then click
again for the largest. **Download** shows the file size on disk.

**Est. RAM** combines resident weights and the KV cache at the reference
window. Hover for the token count and cache details. If the cache estimate
is unavailable, the column shows weights alone.

**Likely fits** and automatic picks use the reference window. In **All Variants**,
**Filters → Runnable on This Mac**
also includes models estimated to fit with a shorter window or 8-bit cache.
All three use the budget beside the Mac’s installed RAM.
Hancho caps it at 75% of installed RAM,
reserves 2 GiB of available system memory and leaves at least 4 GiB or a
quarter of Metal's recommended working set free, whichever is larger. The
lower of the system and Metal budgets applies because they share memory.

The budget already counts reclaimable file cache and purgeable pages as
available. It treats other apps’ private memory as occupied, even if macOS
could page it out. For example, a 32 GB Mac showing 7.6 GiB for models may
have more room after you close other apps and refresh the catalog.

For example, Qwopus Flash 3.8 27B needs an estimated 15.66 GiB for weights
and 16.15 GiB for cache at 262,144 tokens. The combined 31.80 GiB rounds
to **32G**. With an 18.72 GiB budget on a 32 GB Mac, the row shows **Less
context** and still appears under **Runnable**. At 4,096 tokens the estimated
standard cache drops to about 0.25 GiB, leaving room for the weights.

**Runnable** checks the recommended RAM and Metal support. When the reference
window is too large, Hancho scales the smaller available cache estimate to
4,096 tokens or the model’s maximum, whichever is lower. The weights stay
fixed. The combined estimate must stay below the budget. For files without
a cache estimate, Hancho can check only the weights.

If the weights alone reach the current budget but would fit with other apps
closed, the row shows **May fit**. **Low memory** means the Mac has no model
budget left after reserves or the weights would use up the maximum budget
even without competing allocations. Neither qualifies for **Runnable** or
automatic picks.

**Test** reports historical minimum available memory. Current warnings take
priority, and the expanded row keeps the recorded measurements. The
[runtime](local-inference.md) measures the full allocation at load time,
including compute buffers. It chooses the window and cache precision
automatically and can decline a load if memory is tight.

The [GGUF chat checks](https://hancho.app/evals#checks) show the selected
window, cache, memory and actual reply to one short prompt. For example,
[Qwen4 UD-IQ4_NL](https://hancho.app/evals?model=qwen4-35b-a3b-ud-iq4_nl#checks)
exceeded the available Metal budget by 498 MiB on the first attempt.
With more free and cached memory on the same 32 GB M2 Pro, it answered
correctly at 4,096 tokens with an 8-bit KV cache. Pressure reached the
warning level. Both attempts are visible in the table.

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
  destination and actions. Arrow keys change selection. Click the row again,
  click its disclosure arrow or press Escape to hide the details.
- **Download progress** stays with the model. A known total produces a bar and
  percentage. An unknown total uses an indeterminate bar, following Apple's
  [progress guidance](https://developer.apple.com/design/human-interface-guidelines/progress-indicators).
  Expand for bytes, speed, remaining time when available, and Stop or Retry.
  After download, choose **Use Model** to select it for chat or **Load Model**
  to select it and load it immediately.
