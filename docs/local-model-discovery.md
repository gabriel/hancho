# Choosing a local model

**For This Mac** gives someone who wants to start chatting a short list of
compatible downloads with evidence behind them. The picks occupy at most
three ordinary rows. Every other matching download follows in the same list.
There is no carousel, automatic download or random change to the order.

![Local Models with a short list of picks above the other downloads](../website/public/models.webp)

## What changed on a 32 GB M2 Pro

The [catalog at version 46](https://github.com/gabriel/model-catalog/blob/387a61a166e636dd414a0292eeaa474a5e53237c/Sources/ModelCatalog/ModelCatalog.json)
contains 46 current Hancho downloads across 22 families and six archived
downloads. Of the 46, 44 meet the published RAM and Metal recommendations
on this Mac. With 23.40 GiB available and a 24.96 GiB Metal working set
before allocations, the model budget is 18.72 GiB. At that budget, 35 of
the 46 also fit at their reference context. The example below uses that
budget and an empty installation. Other apps can change which models qualify.

| First three rows | Released, newest first | For This Mac | Why it appears |
| --- | --- | --- | --- |
| 1 | OpenZeka Bilge 9B | Qwen4 35B-A3B (IQ3_XXS) | Passed three checks and ran on this chip and memory configuration |
| 2 | Ametrine 8B | Minico M2 1.7B (Q4_K_M) | Passed three checks, recent release and a 1.10 GB download |
| 3 | FineRich 4B | Inkling 2 Mini (UD-IQ3_XXS) | Next qualifying family after Qwen and Minico |

All three newest downloads lack results in this evaluation. They remain
searchable and appear first again with **Released**. The download size above
is useful context. The default order gives no preference to size.

## How the order works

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
4. For the unsearched default list, bring forward up to three current models
   from different families that meet the requirements, pass all three checks
   and have no recorded runtime failure. Each appears once. If none qualify,
   skip this section. The compact picker uses the same order within its usual
   recent, installed and available choices.

The [Fritz evaluation](https://github.com/gabriel/fritz/blob/d1c57ba71d0a40be88fae7d8a82d90c144b885ce/evals/results/2026-12-14-local-models.md)
tested retaining details, revising an answer across turns and calculating a
departure time. Hancho excludes both file tasks. A single run cannot establish
general intelligence, coding quality or speed. Results belong to the tested
file and quantization. A similarly named GGUF opened from disk inherits none
of them. Future evaluation suites need their own interpretation.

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
  ranked match. Search and selection survive the switch.
- **Released**, **Runnable** and **Pick a Random Model** answer separate
  questions. [LM Studio](https://lmstudio.ai/changelog/lmstudio) also separates
  hardware fit from sorting. [Google's guidance on ranking](https://developers.google.com/machine-learning/recommendation/dnn/re-ranking)
  treats freshness and diversity separately. Here one pick per family keeps
  variants from filling the shortlist. Shuffle samples the filtered results,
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
