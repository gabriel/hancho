# Window memory status

## User request

> When a model is running.. change the memory status UI in the window to match the menubar.

## Scope clarification

Which part of the window’s memory status should match the menu bar while a model is loaded or generating?

> Both the toolbar readings and the popover

## Delegated PR verification

> Monitor all automatic checks for the gabriel/hancho PR on codex/window-memory-status in /Users/local/projects/hancho-window-memory using GitHub CLI. Follow the Mac mini checks through completion, verify the chat memory tests, and report the tested SHA and run link. Coordinate before editing, fix related failures, commit, push and recheck any updated head. Do not merge, launch apps, run local GUI tests or disturb unrelated work. Reap monitoring processes. This prompt is logged.

## User follow-up

> When model is loading show that progress too.
> Move the load/unload action into the model picker itself.
> Add right click to the entries in the model picker, to Copy the name, open it in the model catalog, Open in Finder, and whatever you think is useful.

## Picker scope clarification

Hancho has a searchable chat picker and an installed-model picker in the menu bar. Where should Load, Unload, and the right-click actions appear?

> Both pickers

## Delegated PR recheck for picker actions

> Recheck gabriel/hancho PR #76 after the picker and progress update in /Users/local/projects/hancho-window-memory. Follow the updated head with GitHub CLI through all checks including the new picker, catalog, memory popover and real GGUF menu tests. Coordinate before edits, fix related failures, commit, push, and recheck each new head. Do not merge, deploy, launch apps, run GUI tests locally or disturb unrelated work. Reap monitoring processes. Report the SHA and links. This prompt is logged.

## Delegated PR recheck for repeated models

> Monitor the new head of gabriel/hancho PR #76 after the duplicate picker row fix. Verify all checks, including the updated chat picker test and absence of LazyVStackLayout duplicate ID warnings. Coordinate before editing, fix related failures, commit, push and recheck all updates. Use GitHub CLI in /Users/local/projects/hancho-window-memory, no merge, deployments, app launches or local GUI tests. Clean up monitoring processes and report the SHA and run link. This prompt is logged.

## Delegated picker identity fix

> Please implement the proposed section-and-model composite ID fix in ModelPicker.swift in /Users/local/projects/hancho-window-memory, retaining the repeated row regression test. Include my updated prompt log with your commit, push, recheck all checks and verify the duplicate warnings disappear. Coordinate further edits. This prompt is logged.

## User follow-up

> Make it "Recover Memory" not "Recover Memory..."

## Delegated PR recheck for the recovery label

> Monitor the updated gabriel/hancho PR #76 for the Recover Memory label in /Users/local/projects/hancho-window-memory. Follow all checks with GitHub CLI through completion. Verify both recovery button tests, coordinate before edits, fix related failures, commit, push and recheck any updated head. No merge, deployments, app launches or local GUI tests. Clean up monitoring processes and report the tested SHA and run link. This prompt is logged.
