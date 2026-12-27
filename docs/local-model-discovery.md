# Choosing a local model

**Models → Local Models…** opens in **List** with the highest estimated
**Score** first. Click a heading to sort by that column, then click it again
to reverse the order. Missing values stay at the end in either direction.
Hancho remembers your sort and layout.

## Compare one family

In **Families**, click the disclosure arrow next to **Qwen** to hide its
models. The group stays closed across searches, catalog refreshes and
relaunches. Its heading still shows the number of matches. **Filters →
Expand All Families** reopens every group.

Choose **Show Only** on the heading, even while it’s closed. You can also
choose a family from **All Families** in either layout or Control-click a
model. Search, filters and **Archived Models** still apply within the
selected family. Choose **All Families** or click the × to return to the
previous layout and its saved groups. Shuffle picks only visible results.
Hiding a selected model closes its details and leaves any transfer running.

| Model | Family | Version | Size | Active | Quant | Variant |
| --- | --- | --- | --- | --- | --- | --- |
| Qwen4 35B-A3B (IQ3_XXS) | Qwen | 4 | 35B | 3B | IQ3 | XXS |
| Qwen 4 35B-A3B (IQ1_M) | Qwen | 4 | 35B | 3B | IQ1 | M |

**Size** counts parameters in billions (B) or millions (M). **Active**
counts the parameters used per token, including effective counts where
published. **Download** sorts by file bytes. **Quant** identifies the
quantization method and **Variant** its grade. Versions sort in numeric
parts, so 3.10 follows 3.9. A narrow window keeps the active sort column
visible. Use the sort menu to choose another or expand a row for more detail.

## How the score works

**Score** is an estimated chat capability ranking out of 100. Expand a row
or hover over the score for its sources. Hardware fit, download progress,
release date and installation status do not change it.

- For an exact upstream model match, Hancho uses the general [Epoch AI
  Capabilities Index](https://epoch.ai/eci). It subtracts 60 and limits the
  result to 0–100. This describes the base model before GGUF quantization.
- **≈** marks a missing base benchmark. The fallback starts at 50 for 4B
  parameters, adding five points per doubling or subtracting five per
  halving, within 25–70. An import with unknown size starts at 50. Size is
  a rough proxy and cannot distinguish equally large models on its own.
- When this exact download has recorded [Fritz chat checks](https://github.com/gabriel/fritz/blob/d1c57ba71d0a40be88fae7d8a82d90c144b885ce/evals/results/2026-12-14-local-models.md),
  the baseline supplies 70% and each pass adds ten points. With no checks,
  the baseline stands alone. Hancho rounds once, then breaks ties by name.

For example, both Qwen4 downloads above share an ECI of 150.88. The IQ3_XXS
file passed all three checks, giving **94**. The IQ1_M file passed none,
giving **64**. The tests cover retaining details, revising an answer and
calculating a departure time. Hancho excludes the two file tasks. This one
run gives limited evidence about writing, coding and other tasks. Opening
a similarly named GGUF from disk never copies a catalog score or test result.

[Catalog version 47](https://github.com/gabriel/model-catalog/blob/8590ee71410031660b5bf26d608ebe053d4dac19/Sources/ModelCatalog/ModelCatalog.json)
has 46 current and six archived downloads. Eleven have a matching ECI, 38
have recorded chat checks and ten have both. The remaining 13 rely on size
alone. [SemiAnalysis GDPx](https://gdpx.semianalysis.com/) had no matching
entries for these downloads when checked on December 27, 2026. The
[Epoch AI data](https://epoch.ai/data/eci_scores.csv) retrieved that day
are attributed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
The conversion and weighting are Hancho’s own.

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

For example, Qwopus3.8 27B Flash needs an estimated 15.66 GiB for weights
and 16.15 GiB for cache at 262,144 tokens. The combined 31.80 GiB rounds
to **32G**. At an 18.72 GiB budget this shows **Less context**. A shorter
window may fit. If even the resident weights use up the budget, **Low memory**
takes its place. Both warnings leave the model available to browse.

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
