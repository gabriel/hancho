# Default chat evals

## User

are evals running stuff better than add two numbers?

```
Checking size and SHA-256 of Muse-Glimmer-1.5-30B-UD-IQ2_XS.gguf
  Starting memory monitor · 17.32 GiB free and cached · normal pressure
  Loading verified weights into a fresh Hancho host
  Loading 25%
  Loading 50%
  Loading 75%
  Loading 100%
  Loaded in 1.0s · 32,768 token context
  Buffers · 10.71 GiB weights · 1.62 GiB context (standard KV) · 0.52 GiB compute · 512 tokens per microbatch
  Turn 1/1 · What is 17 + 25? Reply with only the number.
  pass · reply '42' · expected 42 · 166 input / 76 output tokens · 8.0s
  Removed temporary weights
```

## Follow-up

yeah make the nine tests the default and add some more realistic tasks too

## Delegated to GPT-6 Luna

Monitor the PR for branch codex/default-chat-evals through completion using gh. Diagnose and fix any failures, commit and push fixes, and monitor again until green. Follow AGENTS.md and use runner-ci for any GUI testing. Report the final checks and head SHA.
