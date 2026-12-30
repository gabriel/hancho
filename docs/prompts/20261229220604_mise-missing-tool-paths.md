# Missing mise tool paths

## User request

```text
hancho on  main is 📦 v0.1.0 via 🦀 v1.94.0
❯ git pull
Already up to date.
mise ERROR failed to parse template: '{{ tools['llama-cpp'].path }}'
mise ERROR error: Field `path` is not defined
 --> __tera_one_off:1:4
  |
1 | {{ tools['llama-cpp'].path }}
  |    ^^^^^^^^^^^^^^^^^
mise ERROR Version: 2026.8.8 macos-arm64 (2026-08-17)
mise ERROR Run with --verbose or MISE_VERBOSE=1 for more information
```

## Delegated PR verification

> Monitor all automatic PR checks for gabriel/hancho branch fix/mise-missing-tool-paths in /Users/gabe/.codex/worktrees/7df9/hancho. Confirm the Mac mini result and report the checked commit and run link. Fix change-related failures, commit and push any fixes, and monitor any new head again. Coordinate before edits. Follow AGENTS.md. Do not merge or launch apps or GUI tests locally. This prompt is logged.
