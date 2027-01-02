# Hancho in the macOS menu bar

Click Hancho’s menu bar icon to open the panel, even while another app is in front.
Click it again or click outside the panel to close it. You can also
click the top edge of the screen directly above the icon. You can still
open the panel after you close the chat window. Quitting Hancho stops
monitoring. Hide or restore the item in **Hancho → Settings → Menu Bar**.

The memory button in the Hancho window opens the same panel, even when
the menu bar item is hidden. Click the **Details** row to expand or collapse
the readings. Hancho remembers your choice in both places and across launches.
Opening an alert reveals its details without changing your saved choice.

## Load and unload a model

Click **Choose Model…** or the current model name below the readings.
The selected model appears first, followed by recently chosen models and
then the remaining installed models. Search or click a model to select it
and return to the readings. The back arrow keeps the previous selection.

**Load** stays beside the dropdown and becomes available when you select a
model. Click it to start loading. Watch the progress or click **Cancel**.
Once the model is loaded, the button changes to **Unload**.
Choosing or loading a model here leaves the chat’s selection unchanged.

Right-click a model to copy its name, copy the file path, show it in Finder
or open it in the model catalog. Privacy Mode replaces names with numbers
and hides these actions.

Use **Open** to return to Hancho, **Models** to browse local models, or
**Memory** (circled up arrow) to review memory savings. The circular arrow refreshes readings.
The gear opens settings and other actions. Available updates appear beside
the version number at the bottom.

## Reading the strip

Choose a style in **Hancho → Settings → Menu Bar**. Set **Preview** to
**Current Readings** to compare your own pins, or try a sample such as
**Loading** or **Warning + Update**. Click any row to apply that style.
Switching styles keeps your pins and their order. The panel’s
**Settings → Display** also has a live preview.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/menu-bar-styles-dark.webp">
  <img src="images/menu-bar-styles.webp" width="872" alt="Five menu bar styles across 13 states. The blue row shows a pressure warning and update with 17% free memory, 8.4 GiB of model buffers and a 32K context.">
</picture>

| Style | What appears in the menu bar |
| --- | --- |
| Icon Only | One status symbol. Hover for readings. |
| Compact (default) | The first pinned value, normally the percentage of RAM that’s free or cached. If model buffers are pinned, loading progress temporarily takes its place. |
| Stacked | The first value with up to two more beside it. With the default pins, model buffers sit above the context window. |
| Standard | One symbol per source, with pairs of readings arranged top to bottom. |
| Detailed | A short label above each value. |

With the default pins, a down arrow means the model is loading. An
hourglass appears while Hancho prepares the context. Once the model is
loaded, the chip fills in the first three styles. A waveform indicates
generation and a stop symbol indicates unloading. Standard and Detailed
show activity beside the model.

A triangle or octagon replaces the first icon when macOS reports warning
or critical pressure. A dot on the icon means an update is available.
Neither indicator takes up extra space.

Hover for names and units, including pins that don’t fit. For example,
**8.4G** means 8.4 GiB of model buffers and **32K** means 32,768 tokens.
A dash marks an unavailable reading. Unloading removes model and context
readings until the next load. The chat toolbar keeps its source readings
when you choose a smaller menu bar style.

The panel starts with the RAM bar, alerts and pinned readings. Click
**Details** to see readings grouped by source. Click a card heading
with a chevron for details such as the context fit, resize or last attempt.
Click a capacity reading to flip between used and left. Click an attempt
time to switch between relative and clock time.

- The **Free** reading in the strip and customization settings includes cached
  memory. The bar separates unused RAM from caches.
  Pageable app memory is in use. Including it shows how much macOS might
  make available through compression or swap. Click the heading for up
  to one minute of readings. Hover over the graph to inspect a sample.
  The scale runs from zero to installed RAM. The history stays in memory
  and clears when monitoring stops.
- **Model** adds weights, cache and state, and compute buffers. Disk-backed
  weights are counted separately.
- **Context** shows the current usable window. The last completed turn
  contributes its input and output once, including any reused prompt.
  Resizing changes the window between replies. An idle shrink clears the
  runtime cache while preserving the saved conversation.
- **Metal** compares allocations in Hancho with the device's recommended
  working set. Metal shares RAM with the CPU. The recommendation can be
  exceeded.
- **Swap** shows system-wide disk usage and traffic between samples.
- **Last Attempt** keeps the result and peak pressure of the latest load
  or reply. RAM and Metal shortfalls can overlap. Adding them together
  would overstate the memory needed.

## Recover memory

Choose **Memory** in the panel to review apps and processes, even with no model loaded.

The RAM bar shows **Unused** in green, **Cached** in teal, **Apps** in blue
and **Other** recoverable memory in purple. Gray is the rest of installed
RAM. The **Free** percentage combines **Unused** and **Cached**.
**After recovery** adds memory from closing apps and pages macOS could compress
or swap to disk. That estimate counts each category once. Using it all
could slow down your Mac. It does not change Hancho’s model budgets.
If the menu bar panel shows **Used**, click the RAM reading to return to
**Left** and see the breakdown.

Expand an app to see its helpers and child processes. Hancho checks the
app bundle and parent process, then asks macOS which app is responsible
for detached services. For example, **Tart** can include its virtual machines
and GPU helpers, and **Safari** can include its WebKit processes.
Independent terminal jobs with the same executable name share a row.
Expand the row to select individual jobs by process ID.

**Background Services** lists processes Hancho can’t match to an app or
eligible command. Search by app or process name and expand a matching
row to see individual footprints. Read-only rows have no checkbox.
Hancho excludes itself, Finder, other users’ processes and system services
from close requests.

The macOS process attribution API is undocumented. If it’s unavailable,
Hancho warns that app memory estimates may be inaccurate and continues
grouping by bundle and parent. VMs without a known owner appear under
the service name macOS supplies, such as **Virtual Machine Service for Tart**.

A dash under **Could free** means the process is excluded from estimated
savings. This includes read-only rows and helpers linked only by macOS
attribution, which may keep running after the app quits. Shut down VMs
through their host app or command-line tool, then refresh. Hancho never
sends a stop request to a VM service.

**Memory** shows the group’s memory footprint. **Could free** estimates
how much physical RAM closing the group would release. For each process,
Hancho counts resident memory up to the uncompressed part of its footprint,
then adds its estimated share of the RAM macOS uses for compressed pages.
Hancho uses the system average because compression varies by process.
For example, if 400 MiB of data occupies 100 MiB of compressor RAM across
the Mac, a process with 80 MiB of that data gets a 20 MiB estimate for it.

If compression readings are unavailable, Hancho uses the smaller of resident
size and footprint. **Other** is the pageable RAM left after counting the
closable processes’ resident memory. Only their share of compressor RAM adds
to **After recovery**. Shared pages, swap and helpers that stay open can
change the actual gain.

Select items, choose **Review & Close…**, then check the names and job
IDs before confirming. Apps receive a normal quit request so they can ask
you to save. Hancho leaves their helpers to the app. Selected commands
receive `SIGTERM` and may stop without asking, so save work and check for
active jobs first. Hancho skips changed or exited processes and never
force quits. **Refresh** (⌘R) updates the list and clears the selection.

Process scans run only while these views are open. The popovers show
aggregate sizes. Names and executable paths stay on this Mac, outside
diagnostic logs and copied images. Hancho does not read command arguments.

## Customize

Expand **Details**, then click **Customize**. Check readings and drag a card or
row by its handle. Changes apply immediately. **Open Settings** goes to
Display. The back arrow returns to the same list. **Done** finishes editing.

- Right-click a reading to pin, unpin or hide it. Hiding a reading excludes
  it from the strip, dashboard and notifications. Its pin and position
  return when you restore it in **Display → Manage Readings**.
- **Max Sources Shown** limits pins to one to five sources or **All**.
  A combined card counts once. The first readings that fit take precedence
  on small screens. **Show Alerts Only** filters your pins to those needing
  attention. In Standard and Detailed, **Show Model Name** adds the name
  when there’s room after the readings.
- **Peak Marks** indicate session highs on capacity bars and rings. In
  **Left** mode a mark shows the least remaining space observed.
- The footer copy button places the panel’s readings, selected model, status
  and version on the clipboard as Markdown. It includes all rows in the
  scrolling list and any expanded sections. Use a card’s copy button for a PNG.

## Alerts and privacy

Warning starts at 30% left and Critical at 10% left. Adjusting a threshold
keeps the two levels at least five points apart. They apply to physical
memory, Metal's recommendation and space after the last turn. The independent
**macOS pressure** reading comes directly from the operating system.
These preferences do not affect load budgets, context resizing or model
release. See [unified memory](unified-memory.md) for the runtime policy.

In **Alerts**, use the **Overview** column for the panel and **Notify** for
macOS notifications. Notifications are opt-in. The first request asks for
permission. A reading has to recover beyond its threshold by more than two
points to alert at that level again. Click a notification to open the panel with details expanded.

**Privacy Mode** masks model names in the menu, Markdown and copied cards, switches to
an icon and silences menu alerts. **Mask During Screen Sharing** uses the
macOS Screen Sharing session signal and masks names in all copied readings.
For third-party recording, conferencing or still screenshots, turn on
Privacy Mode yourself. Neither setting hides the main chat window.

## Optional terminal helper

**Advanced → Terminal Helper → Install** links the app's signed command at
~/.local/bin/hancho-memory. Run it without arguments for a single reading.
The sample count sets how many readings it takes, one second apart. Use
**Uninstall** to remove the link. The installer leaves existing commands
and your shell configuration alone.

~~~sh
~/.local/bin/hancho-memory 10
~/.local/bin/hancho-memory --json 3
~~~

The table uses GiB and JSON reports bytes. The command reads system
statistics directly without opening the app. Model buffers, live Hancho
Metal allocations, chats and other app data stay in the app.

**Advanced → Diagnostics** keeps up to 100 events in memory. Choose Error,
Warning, Info or Debug. Debug adds free and cached memory, Metal and swap
totals. The log excludes model names, file paths and chat text. Privacy
Mode pauses logging. Use **Copy Log** to inspect the entries or **Clear**
to discard them.

## Keyboard controls

| Keys | Action |
| --- | --- |
| ⌘, | Open or close memory settings |
| ⌘R | Refresh readings |
| ⌘Z | Undo a layout change |
| Space | Show or hide details on a focused card heading |
| Return | Finish customizing, go back from settings, or open Local Models |
| Esc | Cancel recording, go back, finish editing or close the panel |

To toggle the panel from another app, record a shortcut under **General**.
You can also opt in to launching Hancho at login. Right-click or
Control-click the item to get to settings and quit.

The layout, compact paired readings, customization and settings take
inspiration from [OpenUsage](https://github.com/robinebers/openusage).
