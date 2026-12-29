# How much memory can Hancho use?

Two loads of the same Muse Glimmer file began with **15.55 and 15.58 GiB
available** on a 24 GiB Mac. The first hit critical pressure. The second
answered three questions. The biggest visible difference was the mix of
cached files and private app pages. The second run had 3.59 GiB more free
or cached memory. File cache, other apps and swap changed between runs.

## Read Model Status

Click the memory percentage in the toolbar to see memory pressure, how
much RAM is free or cached, and whether a local model is running. A loaded
model also shows its buffers and context. If a load fails, any measured
shortfall stays visible here.

Choose **Show details** for peak pressure, load estimates, the model’s
memory breakdown, and system readings such as swap and Metal. Scroll to
reach the system readings when a model is loaded. **Hide details** returns
to the summary, which is also what you see each time you open the popover.

- The toolbar shows **free + cached** as a share of installed RAM.
  **Including pageable** adds private app pages that may need to be
  compressed or moved to disk. On a 32 GiB Mac, 4.16 GiB free or cached
  gives 13%. With 3.50 GiB of pageable app memory, the wider total is
  7.66 GiB, or 24%.
- **Memory pressure** is the current macOS level. **Peak pressure** is the
  highest level observed during the latest load or send, including when
  a warning has since cleared. Critical pressure can also release an idle
  model. An unavailable reading cannot establish a byte shortfall.
- If a load fails, compare the estimated unified memory and Metal requirements
  with their respective budgets at that moment. The figures stay visible
  after dismissal until the next attempt or app exit. Each shortfall rounds
  up to MiB. On a busy Mac, one Qwen4 35B attempt exceeded its unified
  budget by 3,996 MiB and its Metal budget by 1,260 MiB. These figures
  overlap because Metal uses unified memory. A live reading taken after
  unload can be quite different.
- **Model buffers** includes resident weights, KV cache and state, and compute
  buffers. On-demand weights appear separately. **Batch / microbatch** shows
  the logical and physical batch sizes reported by the loaded context.
  The cache row distinguishes 16-bit F16 from 8-bit Q8_0.
- **Context used** includes the last input and output. Cached tokens are
  part of the input. Remaining space includes room the next reply will need.
  If the runtime fits 4,664 tokens into a usable 4,864-token block, the extra
  200 tokens are already included. A follow-up requiring 4,704 can use
  the same allocation. A model limit may leave some allocated space unusable.
- Load estimates describe the selected window before allocation. **Minimum /
  target** distinguishes the smallest required context from the requested
  window. **Expanded after load** means a retry found room for a larger
  window with the weights resident. **RAM / Metal for context** gives the
  remaining budgets for cache, state and computation at that check.
  The two budgets overlap. For a successful resize with state transfer,
  the estimates cover new buffers.
  The existing weights remain resident and the budgets reserve space for
  copying the previous state.
- The system readings update about once per second while open. **Host
  estimate** is the starting point for ordinary fitting, before reserves.
  Recent swap traffic covers the whole Mac since the last reading. Metal
  allocations belong to the Hancho process. They overlap with the model
  buffers in unified memory.

## Check a Mac during chat

Open **Activity Monitor → Memory** and watch [Memory Pressure and Swap Used](https://support.apple.com/guide/activity-monitor/view-memory-usage-actmntr1004/mac).
For a one-second trace, start this read-only command before loading a model.
The optional number specifies how many samples to take.

```sh
xcrun swift scripts/memory.swift 60
```

The [sampler](../scripts/memory.swift) uses the host page size. All sizes
are in GiB. The columns overlap, so adding them would count pages twice.

| Reading | What it tells you |
| --- | --- |
| Pressure | Current macOS level. A warning allows chat to continue. Critical pressure cancels work and unloads the model. An unknown level blocks startup. |
| Unused | Mach free pages less speculative pages. macOS often puts otherwise unused RAM to work caching files. |
| Free+cache | Unused pages plus file-backed and purgeable pages, capped by both the host estimate and Available. Reclaiming these can still cost I/O. |
| Host est. | Physical RAM less wired, internal and physically compressed pages, adding back purgeable pages. This is the starting point for ordinary fitting. |
| Available | Free + active + inactive pages, the Model Status total. This includes private app pages that macOS may need to compress or swap out. |
| Wired / Compressed | Pages that must stay resident and physical space occupied by the compressor, respectively. |
| Swap / Swap-in / Swap-out | Space currently used on disk, followed by page traffic since the preceding sample. These counters cover all processes. |

Watch **traffic** as well as the total. One Qwen4 chat finished with
0.46 GiB less swap in use even though 1.49 GiB came in and 1.03 GiB went
out. For a quick check without a compiler, run `vm_stat` and
`sysctl kern.memorystatus_vm_pressure_level vm.swapusage`.

### Why can the Mac say 74% free with 0.20 GiB unused?

On this Mac, `memory_pressure -Q` and `sysctl kern.memorystatus_level`
both reported 74. In the same check the sampler saw 17.49 GiB available,
7.03 GiB free or cached and 0.20 GiB unused. The published macOS kernel
[includes active and inactive pages](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_page.h#L1528-L1549)
in the numerator of its [integer percentage](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_pageout.c#L4732-L4738).
That explains how it can report 74% while most of those pages are in use.

The denominator matters too. macOS [distinguishes installed RAM from the
amount usable by the VM](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/bsd/kern/kern_mib.c#L974-L981).
On this Mac, `sysctl hw.memsize hw.memsize_usable` gave 24.00 and
23.48 GiB. Dividing 17.49 by 23.48 gives about 74.5%. The 528 MiB
difference between the RAM totals also explains most of the gap between
the host estimate (7.54 GiB, based on installed RAM) and Free+cache.
The higher Metal allowance uses the smaller of the two estimates.

[Mach includes speculative pages in free_count](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/kern/host.c#L816-L874)
and [also counts them as file-backed](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_resident.c#L5937-L5940).
Subtract them from free pages before adding file-backed pages.
The VM counters [can be cached](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/kern/host.c#L752-L799).
These estimates cannot predict the cost of reclaiming every page. The macOS SDK marks
[`os_proc_available_memory`](https://developer.apple.com/documentation/os/os_proc_available_memory)
unavailable on macOS. It describes a process limit on supported platforms.

## When does pressure become critical?

On a Mac using compression, the published XNU implementation compares
the [uncompressed pool](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_page.h#L1528-L1529)
with the combined uncompressed and compressed pools. Call their sizes
`A` (Available) and `C` (Compressed). With the published
[desktop defaults](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_compressor.c#L1062-L1079)
above 3 GiB and the [threshold formulas](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_compressor_xnu.h#L444-L447),
`A / (A + C)` below 50% can signal a warning. Below about 34% can
signal critical pressure. The [transition logic](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_pageout.c#L10299-L10362)
also checks for [compressor exhaustion](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_compressor.c#L569-L573)
and requires more headroom to recover.

The first Muse load showed a warning at 6.48 GiB available with 6.57 GiB
compressed (50%), then critical at 3.03 GiB with 6.21 GiB compressed (33%).
Another load kept generating at 1.93 GiB available with 3.11 GiB compressed
(38%). The tested kernel was newer than the public source, and samples
can lag transitions. Hancho uses the OS level and
[Dispatch events](https://developer.apple.com/documentation/dispatch/dispatchsource/memorypressureevent)
for decisions. The ratios help explain the trace.

## What the 75% limits mean

On [unified memory hardware](https://developer.apple.com/documentation/metal/mtldevice/hasunifiedmemory)
the CPU and GPU share RAM. The runtime checks the device portion against
Metal and the combined buffers against system memory. A GPU buffer appears
in both checks and occupies the shared pool once.

| On this 24 GiB M4 Pro | GiB | Meaning |
| --- | ---: | --- |
| Metal recommended working set | 17.76 | Apple's [performance estimate](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize), 74% of RAM here. |
| Maximum individual Metal buffer | 13.32 | [One buffer](https://developer.apple.com/documentation/metal/mtldevice/maxbufferlength). Larger models can span several. |
| Ordinary device budget | 13.32 | Reserve 25% of the recommendation or 4 GiB, whichever is greater. |
| Foreground retry ceiling | 15.10 | Reserve 15% of the recommendation or 2 GiB, whichever is greater, under the conditions below. |

These budgets assume no existing allocations. [llama.cpp subtracts current Metal allocations](https://github.com/ggml-org/llama.cpp/blob/6a72ead8115d17ffe8d37bd32d49cd1135548f96/ggml/src/ggml-metal/ggml-metal-device.m#L1519-L1525).
Its [overlapping views](https://github.com/ggml-org/llama.cpp/blob/6a72ead8115d17ffe8d37bd32d49cd1135548f96/ggml/src/ggml-metal/ggml-metal-device.m#L2402-L2451)
allow a large mapped tensor to fit wholly in one view. Consequently
[`currentAllocatedSize`](https://developer.apple.com/documentation/metal/mtldevice/currentallocatedsize)
can exceed the estimated device bytes. It measures allocated resources.
The sampler runs separately and omits this
process-specific figure.

The catalog still limits recommendations to 75% of installed RAM and
checks other constraints. On an explicit load or send that misses the
[ordinary fit](local-inference.md#runtime-policy), Hancho tries the smallest
window that preserves the prompt, with a 128-token microbatch and Q8 cache
if supported. Two checks must pass.

1. The combined estimate must fit within the smaller of Available and
   Host est. + 25% of RAM, with 2 GiB subtracted for the host.
2. To exceed the ordinary Metal budget, pressure must be normal and
   Free+cache must cover the entire device estimate. The ceiling applies
   to that estimate. The same system reserve still applies.

Once weights are loaded, Hancho checks whether the context can grow
before allocating it. The additional buffers must fit within **Free+cache**
less 2 GiB and the remaining Metal budget. The whole load still has to
fit its original budgets. See the [4K to 32K comparison](local-inference.md#why-a-new-chat-can-use-more-than-4096-tokens).

No system-wide GPU settings were changed. The host reserve is a preflight
allowance. Other processes can consume it after the check.

## When the window changes between replies

While a model is loaded, Hancho checks about every five seconds, even
with Model Status closed. Two consecutive idle readings must agree.
Starting a send resets that count. A critical event still stops inference
and releases the model immediately.

| Free and cached memory | macOS pressure | What Hancho can do |
| --- | --- | --- |
| Below 2 GiB | Normal | Shrink the window. |
| Below 2.5 GiB | Warning | Shrink the window. |
| At least 3 GiB | Normal | Measure a larger window and grow only if it fits. |
| Other readings, including unknown values | | Keep the current window. |

Hancho waits 30 seconds after a shrink check before trying another resize.
It waits 60 seconds between growth checks, but can still shrink sooner.
These thresholds are app policy. They do not predict when macOS will
raise a pressure warning.

For example, with 4.16 GiB free and cached, optional growth can spend
up to 1.16 GiB on the **entire** new cache, compute buffers and a temporary
copy of the active tokens. The old window stays usable until the new one
is ready. Metal must have room under its ordinary budget. A warning or
another app taking that space can delay growth, even with 3.50 GiB of
additional pageable app memory.

**Idle resize** shows the most recent change to this allocation. **Buffers
released** or **Buffers added** compares the two sets of model buffers.
Other apps and macOS can use released space immediately, so the change
in free memory may differ. A shrink frees the old cache first. Hancho
retains the chat and draft and rebuilds the prompt on the next send.
The last load or send and its peak pressure remain available separately.

## What ran on the 24 GiB Mac

The following are individual trials on an M4 Pro with macOS 27.3. A
headless probe linked Hancho’s llama.cpp runtime and tested each candidate
in a fresh process. It sampled VM, swap, pressure and Metal at roughly
125 ms intervals, cancelled on critical pressure and released the model
before the next run. These comparisons include configurations that the old
or current budget would reject. The trials used real weights, a 128-token
microbatch and 8-bit cache except where marked. File cache and other apps
varied. All sizes below are GiB.

| Model and context | Start available | Start free+cache | Estimated Metal | Peak Metal | Minimum available | Swap change | Peak pressure | Replies |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| [Muse Glimmer 30B IQ3][iq], 4K | 15.55 | 9.34 | 11.73 | 11.51 | 3.03 | +1.75 | Critical | 0 |
| Muse Glimmer 30B IQ3, 4K | 15.58 | 12.93 | 11.73 | 11.72 | 3.58 | +0.06 | Warning | 3 |
| [Mistral Small 3.2 24B Q4][mi], 4K | 17.33 | 15.26 | 13.40 | 13.39 | 3.90 | 0.00 | Normal | 3 |
| [Muse Glimmer 30B INT4][int], 4K | 17.46 | 15.01 | 14.12 | 14.81 | 1.93 | +0.49 | Warning | 3 |
| Muse Glimmer 30B INT4, 4K | 18.10 | 15.37 | 14.12 | 14.81 | 2.25 | +0.14 | Warning | 8 |
| [Qwen4 35B IQ3][qw], 4K | 18.33 | 15.18 | 14.55 | 15.06 | 3.05 | 0.00 | Warning | 3 |
| Qwen4 35B IQ3, 32K | 18.72 | 14.30 | 14.92 | 15.42 | 2.23 | +0.27 | Warning | 8 |
| Qwen4 35B IQ3, 32K | 18.06 | 15.68 | 14.92 | 15.42 | 2.29 | −0.46 | Warning | 8 |
| Qwen4 35B IQ3, 32K standard | 18.97 | 13.20 | 15.28 | 15.78 | 2.00 | +0.88 | Critical | 0 |

The 85% ceiling falls between the two 32K estimates (84.00% and 86.04%).
It is a policy choice for foreground retries. A fresh chat still tries to
reduce context before using this allowance. The first successful
32K trial lacked enough free and cached pages to qualify for the higher
limit under the new policy. The second had enough. The standard-cache
trial stopped on the first decode. Both the cache choice and starting
memory differed, so these numbers cannot identify a universal cutoff.

### Reproduce the conversation

Check the file’s SHA-256 against the linked revision. Open the file in
Hancho or select the installed build. Start the sampler, then load the
model. Use a fresh chat per trial. Record the window and cache type in
**Model Status**. The longest prompt in the 32K trials used 3,298 tokens.
Hancho selects the window automatically.

1. Ask “What is 17 plus 25? Reply with just the number.”
2. Ask “Double that answer. Reply in a short sentence.”
3. Ask for a one-sentence explanation of why snow is white.
4. For a longer test, list boxes numbered from 1 to 96 for Muse or 160
   for Qwen. In box `n` put `(7n + 3) mod 40 + 1` mugs and `1 + n mod 16`
   saucers. Ask how many mugs are in box 47, subtract five, ask how to
   pack them, recall the box number and request a label with the count.

Muse INT4 returned 13, then 8, then “Box 47: 8 mugs” after the intervening
turns. Its eight-turn run took about 64 seconds including the load. Qwen4’s
last turn in the second 32K run reused 3,270 of 3,298 input tokens. The
Muse probes used Low effort. INT4 is available through **Open GGUF**
as a local file, where catalog-specific effort settings are unavailable.

### Check the app's load and send paths

I also ran Hancho's Swift workspace and native runtime headlessly with
isolated chat databases. The installed IQ3 model at Low took 13.86 seconds
to load. The first two answers took 4.58 and 5.39 seconds. In another
process, sending directly returned “42” in 7.73 seconds including the load.
Both runs continued under warning pressure. They started with 10.17 and
12.72 GiB free or cached. System swap grew by 1.12 and 0.15 GiB respectively.

With a [smaller 10 GiB Muse file][iq2] opened through **Open GGUF**, a
busy Mac reached critical pressure at 3.96 GiB available and 7.53 GiB
compressed. The test watchdog stopped that run. When the other workload
was idle, the same file gave two correct replies, starting with slightly
less free or cached memory (7.38 versus 7.91 GiB) but much less compressed
memory (1.72 versus 5.03 GiB). Even a count of reclaimable pages cannot
replace monitoring pressure while the model runs.

### Other configurations

- With residency sets disabled for one diagnostic process, the GPU still
  reached 11.72 GiB during Muse IQ3 decoding. Delaying residency did little
  for the peak. [Metal residency requests](https://developer.apple.com/documentation/metal/mtlresidencyset/requestresidency())
  are advisory.
- With 40 layers on the GPU and the rest on the CPU, Muse IQ3 still used
  12.44 GiB of model buffers. Metal fell to 9.27 GiB. Starting with only
  6.62 GiB free or cached, the system swapped out 2.24 GiB. The trial was
  stopped after 36 seconds of generation without a complete answer. This
  experimental split is outside the shipped retry policy.

[iq]: https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF/blob/3fd47b689ebdc2e160b537717cae869a85e1811a/Muse-Glimmer-1.5-30B-UD-IQ3_XXS.gguf
[iq2]: https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF/blob/3fd47b689ebdc2e160b537717cae869a85e1811a/Muse-Glimmer-1.5-30B-UD-IQ2_XXS.gguf
[mi]: https://huggingface.co/bartowski/mistralai_Mistral-Small-3.2-24B-Instruct-2506-GGUF/blob/b3592d09be469bedab6be51f577824b3b6b76ba1/mistralai_Mistral-Small-3.2-24B-Instruct-2506-Q4_K_M.gguf
[int]: https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF/blob/916bf4e6737f6e99751310a7d4c569f21da516aa/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf
[qw]: https://huggingface.co/bartowski/Qwen4-35B-A3B-GGUF/blob/beca70cfdea28322e3ed11e224848936fb0ccfc6/Qwen4-35B-A3B-IQ3_XXS.gguf
