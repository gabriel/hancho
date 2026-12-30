# Hancho in the macOS menu bar

Click the memory chip to check memory while another app is in front. The
panel stays available when you close the chat window. Quitting Hancho stops
monitoring. You can hide or restore the item in **Hancho → Settings → Menu Bar**.

## Load and unload a model

Choose an installed model from the picker below the readings and click
**Load**. The picker defaults to the current chat’s model when available.
Choosing another model here leaves the chat’s selection unchanged. Once a
model is loaded, its name and **Unload** replace the picker and **Load**.

Use the row below to **Open Hancho**, browse **Local Models** or open the
gear menu for settings and updates.

## Reading the strip

The default strip starts with the share of physical memory that is free or
cached. When a model loads, the chip and stack icons show its allocated
buffers and usable context window. Hover for labels and units. For example,
**13.2G** means 13.2 GiB of buffers and **32K** means 32,768 tokens. A pair
beside one symbol reads top to bottom. Choose **Display → Reading Style →
Labels** for a short name above each value instead.
A dash preserves a pin while its reading is unavailable, for example
before the first reply. Unloading removes the model and context from the
strip until the next load.

**Overview** collects readings that need attention and shows your other pins
below them. **Details** groups readings by source. Click a card heading
with a chevron for details such as the context fit, resize or last attempt.
Click a capacity reading to flip between used and left. Click an attempt
time to switch between relative and clock time.

- **Free** under **Unified Memory** includes cached memory, as in the chat toolbar.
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

## Customize

In **Details**, click **Customize**, check readings, then drag a card or
row by its handle. Changes apply immediately. **Open Settings** goes to
Display. The back arrow returns to the same list. **Done** finishes editing.

- Right-click a reading to pin, unpin or hide it. Hiding a reading excludes
  it from the strip, dashboard and notifications. Its pin and position
  return when you restore it in **Display → Manage Readings**.
- Select **Icon Only**, one to five sources or **All**. A combined card
  counts once. The first readings that fit take precedence on small screens.
  **Show Alerts Only** filters your pins to those needing attention.
- **Peak Marks** indicate session highs on capacity bars and rings. In
  **Left** mode a mark shows the least remaining space observed.
- The copy button renders **Overview** or a single card as a PNG without
  capturing other windows.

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
points to alert at that level again. Click a notification to open **Details**.

**Privacy Mode** masks model names in the menu and copied cards, switches to
an icon and silences menu alerts. **Mask During Screen Sharing** uses the
macOS Screen Sharing session signal and masks names in all copied cards.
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
