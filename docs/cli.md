# Hancho in Terminal

Use `hancho run` to load a model directly on your Mac, `hancho chat` to
reuse weights already in memory, or `hancho serve` to keep a model available
to other clients. The Rust CLI uses Hancho's Metal runtime on Apple silicon
with macOS 15 or later.

## Install

In a build that includes the CLI, open **Hancho → Settings → General →
Command Line** and click **Install**. This creates a link at
`~/.local/bin/hancho`. If another file or link already occupies that path,
Hancho leaves it alone. **Uninstall** removes only this app's link. Uninstall
before moving the app, then install again from its new location.

If your shell can't find the command, add the first line to `~/.zshrc` or
run it in the current terminal.

~~~sh
export PATH="$HOME/.local/bin:$PATH"
hancho --version
hancho --help
hancho run --help
~~~

[Building from source](development.md#build-from-source)? Run
`mise run build-cli` and use `dist/hancho` directly. Keep `hancho-memory`
beside it. The app's separate menu bar option for installing `hancho-memory`
is optional.

## Find and download a model

~~~sh
hancho search --recommended --limit 5
hancho search qwen --quant Q4_K_M --runnable
hancho show qwen3.5-2b-q4_k_m
hancho pull qwen3.5-2b-q4_k_m
hancho list
hancho run qwen3.5-2b-q4_k_m "Explain the tides in two sentences."
~~~

Use the exact ID from the last column. `pull` can resume an interrupted
download and checks SHA-256 for new files, including split weights.
For an installed model, `pull` reuses the `dev.fritz.Hancho.verified-sha256`
extended attribute when size, modification time and catalog hash match.
Use trusted storage since these attributes can be copied or edited.
`list` recognizes installed catalog files by name and size. It also finds
other GGUF files and MLX model folders in the model folder. Use `hancho verify ID` for a full
checksum check of a catalog model or a Hugging Face import. This refreshes
the attribute on filesystems that support it.

`search` matches every word, ignoring case. It runs offline and sorts by
download size. Use `--family`, `--quant`, `--installed`, `--limit` and
`--sort size|name|score` to narrow the results. `--all` includes archived
entries. `--installed` also includes archived downloads. Choose at most
one memory filter.

| Filter | What it checks |
| --- | --- |
| `--recommended` | One likely fit per model and publisher, highest base model scores first. It considers chat checks, tests on matching hardware, headroom, quantization, installed files and weight size. |
| `--fits` | Resident weights and the standard cache at the catalog's reference context fit the current budget. |
| `--runnable` | Also considers a shorter initial context and an 8-bit cache. |
| `--max-ram 12` | At most 12 GiB of estimated RAM at the reference context, independent of current free memory. |

Estimates use [Hancho's memory reserves](local-model-discovery.md#reading-the-memory-estimate)
and cover weights alone when cache data is missing. A direct CLI run cannot
reclaim another process's loaded weights. Close other models or use
[the loaded model](#use-the-loaded-model) if memory is tight. The loader
measures the actual buffers when a model starts.

`hancho update` checks for a newer signed **model catalog**. It shares the
app's cached catalog and keeps the bundled version available offline.
Downloading weights requires an explicit `pull` or `import`.

## Use your own files

~~~sh
hancho show ./model.gguf
hancho run ./model.gguf
hancho lookup unsloth/Qwen3-0.6B-GGUF
hancho import unsloth/Qwen3-0.6B-GGUF Qwen3-0.6B-Q4_K_M.gguf
~~~

An explicit path opens an existing GGUF in place. The
[built-in MLX backend](getting-started.md#safetensors-and-mlx) works with
`show`, `run`, `bench` and `serve`. Pass a model folder or its
`model.safetensors` file. Use `hancho run ./mlx-model` for interactive chat.

For a public Hugging Face repository, use an exact single-file path from `lookup`. `import` resolves
the current revision or accepts `--revision` with a 40-character commit ID.
It checks the published hash and GGUF metadata and prints an `hf-…` ID you
can pass to `run`. The CLI leaves the app's chat and import database alone.

`hancho rm ID` permanently deletes the files for a catalog or import ID
after confirmation. Scripts must pass `--yes`. Removal refuses arbitrary
paths, symbolic links and locked files. Unload the model first. Deleting
shared weights affects every app that uses them.

## Chat and resume

~~~sh
hancho run ./model.gguf --session ideas.json
hancho run ./model.gguf "Expand the second idea" --session ideas.json
hancho run ./model.gguf "Summarize" --file notes.txt --max-tokens 256
git diff | hancho run ./model.gguf "Review this change" --system "Be concise."
~~~

With no prompt on a terminal, `run` and `chat` start a conversation.
Use `/help`, `/undo`, `/clear`, `/stats` and `/exit`. Ctrl-C interrupts a
reply and Ctrl-D exits at the prompt. Direct chat keeps the model loaded
and can reuse earlier tokens until the command exits.

A command-line prompt precedes any piped text, separated by a blank line.
`--file PATH` reads a UTF-8 file instead of the pipe. `--file -` explicitly
reads stdin. Use `-i` to keep talking after an initial prompt or to read one
turn per line from a pipe. Use `--` before a prompt starting with a dash.

- `--system` sets instructions for the entire session. `--effort` selects
  a supported reasoning setting from `hancho show ID`. The Local API accepts
  only `--effort none` or the model default.
- `--max-tokens` sets an output limit of 1 to 32,768 tokens. The default is
  half the loaded context capped at 2,048. The prompt and reply must fit.
- `--no-stream` waits for a complete reply. `--stats` prints timing and
  token counts on stderr.
- History stays in memory unless you use `--session FILE`. The file contains
  **plaintext** prompts, replies and system instructions. Hancho writes it
  privately (mode 0600) after complete turns, `/undo` and `/clear`. Use the
  same model to resume. Interrupted replies are discarded. Keep sensitive
  prompts out of shell history by using stdin or a file.

## Use the loaded model

Enable the [Local API](local-api.md#connect-a-client), load a model, and
create a dedicated key in **Settings → Local API**. Supply the key through
`HANCHO_API_KEY` or a private file. In zsh you can enter it without echoing
it or putting it in your command history.

~~~sh
read -rs 'HANCHO_API_KEY?Hancho client key: '
echo
export HANCHO_API_KEY
hancho status
hancho chat "Suggest three project names"
hancho chat --model "$(hancho status -q)" --session names.json
unset HANCHO_API_KEY
~~~

`status` reports the model, loaded context and tool support. `chat` sends
each turn to that model over authenticated IPv4 loopback. `--model ID`
requires the running ID to match. These commands never load or switch app
models. A chat is separate from the app's transcript. The [API limits](local-api.md#compatibility)
apply, including the 1 MiB request limit.

## Serve a model without the app

Create a separate key once. This example refuses to overwrite an existing
file. `keygen` creates a random secret for the foreground server. App keys
are managed separately in Settings.

~~~sh
(
  umask 077
  set -C
  hancho keygen > "$HOME/.hancho-serve-key"
)
hancho serve ./model.gguf --key-file "$HOME/.hancho-serve-key" --port 11438
~~~

Leave that terminal open. In a second terminal run

~~~sh
export HANCHO_API_KEY_FILE="$HOME/.hancho-serve-key"
export HANCHO_PORT=11438
hancho status
hancho chat "Hello"
~~~

Use `--port 0` on the server to request a free port and use the printed
port on clients. OpenAI and Ollama clients can use the [same HTTP endpoints](local-api.md#compatibility)
with this key. A file loaded by path gets an opaque API ID for this server
process. Stop it with Ctrl-C or SIGTERM to release its port and weights.
The command installs no service and accepts no remote connections.

## Measure speed and memory

~~~sh
hancho memory 3
hancho bench qwen3.5-2b-q4_k_m ./model.gguf --runs 5 --max-tokens 128
hancho bench ./model.gguf --prompt "Explain gravity" --json
~~~

`memory` samples unified memory once per second. `bench` loads each model
in turn, generates one warm-up reply, then measures three replies by
default. Each trial starts with the full prompt and no cached tokens.
Load time is separate. Median time to first text and output tokens per
second include prompt evaluation. Results vary with response length,
reasoning settings and memory pressure. JSON includes the measured buffers
and every timed trial, without the prompt or generated text.

## Scripting

`--json` emits a JSON array for model lists, searches and benchmarks, a
single object for other data commands, and one object per completed chat
turn or memory sample. Sizes use bytes and elapsed times use seconds.
`--quiet` hides progress and emits just IDs for `list`, `search` and
`status`. Diagnostics go to stderr. Check the exit status before using a
streamed reply. Runtime errors return 1, argument errors return 2 and
interrupting a one-shot generation returns 130.

~~~sh
hancho list -q
hancho search --recommended --json
printf 'Hello\nFollow up\n' | hancho run ./model.gguf -i --json
hancho completions zsh > _hancho
~~~

Place `_hancho` in a directory on zsh's `fpath` before running `compinit`.
See `hancho completions --help` for other shells.

| Setting | Precedence and default |
| --- | --- |
| Model folder | `--models-dir DIR`, then `HANCHO_MODELS_DIR`, then the app's Models setting, then `~/Models` |
| Catalog cache folder | `HANCHO_DATA_DIR` or `~/Library/Application Support/Hancho` |
| Local API key | `--key-file FILE`, then `HANCHO_API_KEY_FILE`, then `HANCHO_API_KEY` |
| Local API port | `--port`, then `HANCHO_PORT`, then `11437` |
