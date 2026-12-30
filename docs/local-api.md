# Local API

Use the model already running in Hancho from OpenAI Chat Completions, Responses and
Ollama clients on the same Mac. Both clients can stay connected to the same
service. Hancho runs one generation at a time on the same model as chat.

Use [`hancho status` and `hancho chat`](cli.md#use-the-loaded-model) to
connect from Terminal. [`hancho serve`](cli.md#serve-a-model-without-the-app)
hosts the same HTTP endpoints in the foreground without launching the app.

## Fritz

Load a model in Hancho, then choose it in the Fritz model picker on the same
Mac. Both apps need a signed version with automatic discovery. No API key,
port or provider setup is required. Unload the model or quit Hancho to stop
sharing. Switching models requires a new selection in Fritz.

While the model is loaded, a separate Unix socket in the user's temporary
directory accepts only the signed Fritz agent for that user. Both ends check
the connected peer's code signature. Fritz can read the running model ID,
context size and tool support and send chat requests through the same queue
as other clients. The Local API switch and bearer keys control the loopback
port independently. Isolated Hancho data directories disable sharing.

## Connect a client

For Codex desktop and CLI, use [Connect to Codex](#connect-to-codex) below.

1. In **Hancho → Settings → Local API**, turn on **Enable on this Mac**.
   The listener is off by default. Change its port while it is off if another
   app already uses 11437.
2. Choose **Load Model…** or send a message in chat. Selecting a model in
   the chat picker alone leaves the current model running. Copy the **Model
   ID** from Settings. Imported files get a stable opaque ID on this Mac.
3. Choose **Create Key…**, name the client and copy its key before closing
   the sheet. Save the key in that client's secret storage. Give each client
   its own key. Hancho stores a verifier in Keychain and can’t show the
   original key again.
4. Copy the **OpenAI base URL** or **Ollama host** into the client. Use the
   Hancho key in its API key field or as an `Authorization: Bearer …` header.
   Every request requires it, including model discovery. Ollama clients that
   only accept a host and cannot send the header are unsupported.

| Client | Default address | Text generation |
| --- | --- | --- |
| OpenAI | `http://127.0.0.1:11437/v1` | `POST /v1/chat/completions` and `POST /v1/responses` |
| Ollama | `http://127.0.0.1:11437` | `POST /api/chat` and `POST /api/generate` |

The server listens only on IPv4 loopback. Use the exact address from
Settings. Requests with a browser Origin or a different Host are rejected.
Use only trusted native clients on this Mac. Keep the port private, disable
proxying for 127.0.0.1 and never send a cloud key to Hancho. Local HTTP
doesn’t authenticate the server to your client.

**Stop** ends the current generation. **Revoke…** cancels that client’s work
and invalidates its key. Turning the API off ends all requests and closes
the listener. The model stays loaded for chat. Closing a window leaves
the API running. Quitting closes it and releases the model. If enabled,
the listener resumes at launch with an empty list until you load a model.

## Connect to Codex

Choose **Hancho → Settings → Local API → Connect to Codex**. This enables
the listener, adds a provider and creates a CLI profile. Hancho keeps your
current model, provider, sign-in, other profiles and client keys. You don't
need to edit a file, copy a key or set environment variables.

Load a model marked **Tool calling available** and leave Hancho running.

- **Desktop** — In [Codex Settings → Model Providers](https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway),
  open the menu for **Hancho** and choose **Switch provider**. Start a new
  chat and select the model shown in Hancho. Reopen Codex if the list hasn't
  refreshed. Switching the provider in Codex can change its default.
- **CLI** — Copy the command shown in Hancho, usually
  `codex --profile hancho --no-daemon`.
  The profile selects the loaded model for that session, even if your default
  model is pinned. It keeps your sandbox and approval preferences. For a
  read-only test, run `codex --profile hancho --no-daemon --sandbox read-only`.

**Test Connection** checks the provider, CLI profile, dedicated credential and
authenticated model discovery. It doesn't generate text or run commands.
The provider lists only the current model and its loaded context. Start a new
session when switching models. Codex runs tools and returns their results to
Hancho. Review calls carefully, especially with small models.

We tested **Qwen3.5 2B Q4_K_M** (`qwen3.5-2b-q4_k_m`). The 1.19 GiB GGUF
needed an estimated 2.53 GiB with a 32,768-token context and working buffers.
Check **Model Status** on your Mac. The smaller 0.8B model sometimes repeated
a tool call after receiving its result.

### What changes on this Mac

Hancho adds one provider to `~/.codex/config.toml` and creates
`~/.codex/hancho.config.toml`. It uses the Codex home visible to Hancho if
you already set `CODEX_HOME`. Both clients must use that same home. A name
collision gets a suffix such as `hancho-2`. Use the name and command in
Settings. Hancho refuses to replace linked files or unreadable configuration.
The CLI profile sets only `model_provider` and `model`. The provider's explicit
catalog lists the tool-capable model currently running in Hancho.

A dedicated key stays in macOS Keychain. The provider uses
[Codex command authentication](https://learn.chatgpt.com/docs/config-file/config-advanced)
to ask the Hancho executable for a token without launching the interface.
The files contain the helper path and client ID. Keep access to this Mac
and your Codex configuration private. Treat the helper as a credential source.

Codex owns both files after setup. Starting Hancho, opening Settings, testing
the connection and resuming the Local API leave them untouched.

- **Pause** access by turning off the Local API. Choose **Resume** to start it again.
- **Repair** restores missing registration details or updates the URLs and
  helper path after you change the port or move Hancho. It keeps preferences
  and comments. A missing CLI profile won't block desktop authentication.
  If the provider points elsewhere, the helper changed or you repurposed the
  profile, Hancho refuses to overwrite the conflicting entry. Disconnect and
  connect again to create a separate registration.
- **Disconnect** revokes the dedicated key and stops Codex requests. The
  provider, profile and current selection stay in Codex. If Hancho is your
  default, switch to another provider in Codex. Reconnecting to an intact
  registration issues a new key and reuses the existing files.

The [manual CLI profile](hancho.config.toml) remains available for
independent setups that supply their own key.

## Try both clients in Python

Install `openai` and `ollama` in a virtual environment. Set
`HANCHO_OPENAI_KEY` and `HANCHO_OLLAMA_KEY` to two keys created in Hancho.
Adjust the port below if you changed it.

```python
import os
from openai import OpenAI
from ollama import Client

host = "http://127.0.0.1:11437"
ai = OpenAI(base_url=host + "/v1", api_key=os.environ["HANCHO_OPENAI_KEY"])
local = Client(host=host, headers={
    "Authorization": "Bearer " + os.environ["HANCHO_OLLAMA_KEY"]
})

models = ai.models.list().data
if not models:
    raise SystemExit("Load a model in Hancho first.")
model = models[0].id
assert local.ps().models[0].model == model

messages = [{"role": "user", "content": "Suggest a name for a bookshop."}]
reply = ai.chat.completions.create(model=model, messages=messages)
print(reply.choices[0].message.content)

for chunk in local.chat(model=model, messages=messages, stream=True):
    print(chunk.message.content, end="", flush=True)
print()
```

Each request supplies its own conversation. Include earlier turns when you
want a follow-up. The API neither reads nor saves messages in Hancho’s chat
or archive. Switching between clients can discard the chat’s cached prompt,
so the next turn may spend more time processing input. The model weights
stay resident.

## Call functions from a client

Check **Settings → Local API → Connection** or look for `tools` in
`local.show(model).capabilities`. The running GGUF needs a supported tool
template. Hancho passes function descriptions to that template and returns
the model’s proposed calls. It never runs a function or opens a connection
on its behalf. Your client chooses which requests to authorize, runs them
and sends back the results. Treat generated arguments as untrusted input.

The following examples use the clients and model above. The sample client
allows one read-only lookup and answers from an in-memory table.

```python
import json

weather = {
    "name": "get_weather",
    "description": "Look up current weather for one city.",
    "strict": True,
    "parameters": {
        "type": "object",
        "properties": {"city": {"type": "string"}},
        "required": ["city"],
        "additionalProperties": False,
    },
}
tools = [{"type": "function", "function": weather}]
question = [{"role": "user", "content": "Use get_weather for Paris."}]

def lookup(name, arguments):
    if name != "get_weather" or arguments != {"city": "Paris"}:
        return "Lookup unavailable."
    return "Sunny, 18 °C."
```

With [OpenAI Chat Completions](https://developers.openai.com/api/docs/guides/function-calling),
keep the assistant message and match each result by ID. Arguments are JSON strings.

```python
answer = ai.chat.completions.create(model=model, messages=question, tools=tools)
message = answer.choices[0].message
if message.tool_calls:
    history = question + [message]
    for call in message.tool_calls:
        fn = call.function
        result = lookup(fn.name, json.loads(fn.arguments))
        history.append({"role": "tool", "tool_call_id": call.id, "content": result})
    message = ai.chat.completions.create(model=model, messages=history).choices[0].message
print(message.content)
```

With [Ollama chat](https://docs.ollama.com/capabilities/tool-calling), use
argument objects and return `tool_name`. Keep results in call order when names repeat.

```python
message = local.chat(model=model, messages=question, tools=tools).message
if message.tool_calls:
    history = question + [message]
    for call in message.tool_calls:
        fn = call.function
        result = lookup(fn.name, fn.arguments)
        history.append({"role": "tool", "tool_name": fn.name, "content": result})
    message = local.chat(model=model, messages=history).message
print(message.content)
```

With [OpenAI Responses](https://developers.openai.com/api/docs/guides/function-calling),
put the function fields directly on the tool. Replay output items and return
`call_id`. Hancho supports stateless requests only.

```python
reply = ai.responses.create(model=model, input=question, store=False,
                            tools=[{"type": "function", **weather}])
outputs = [
    {"type": "function_call_output", "call_id": item.call_id,
     "output": lookup(item.name, json.loads(item.arguments))}
    for item in reply.output if item.type == "function_call"
]
if outputs:
    reply = ai.responses.create(model=model, input=question + reply.output + outputs,
                                store=False)
print(reply.output_text)
```

For multiple rounds, include the tools again on each follow-up, supply all
results and stop at a client-defined limit. Include failed lookups as results.
After a disconnect, check for completed side effects before retrying.

### Choices, schemas and streams

- Send up to 128 function definitions. Use unique names of 1–64 ASCII letters,
  digits, hyphens or underscores. Supply an object JSON Schema for arguments.
  Omitting parameters describes a zero-argument function. Schema validation
  runs offline and accepts nonrecursive local references such as `#/$defs/City`.
  Allow up to 32 levels of nesting and 8,192 schema values across the selected
  tools, counting referenced values each time they appear.
- Responses accepts [namespaces of functions](https://developers.openai.com/api/docs/guides/function-calling).
  Each child counts toward the 128-tool limit. The internal name
  `namespace__function` must be unique and fit in 64 characters. Calls returned
  to the client keep separate `namespace` and `name` fields.
- OpenAI supports `tool_choice` modes `auto`, `none`, `required`, a named
  function or `allowed_tools`. To force a named function use
  `{"type":"function","function":{"name":"get_weather"}}` in Chat Completions
  or `{"type":"function","name":"get_weather"}` in Responses. Set
  `parallel_tool_calls: false` to allow at most one call. Legacy Chat
  Completions `functions` and `function_call` work separately from `tools`.
- Hancho checks the entire batch against the selection and argument schemas,
  including `strict` functions. Required calls, named choices and single-call
  limits use constrained JSON generation with thinking off. These modes
  buffer the response until validation finishes, including any text answer.
  Other requests use the native template and can stream text immediately.
- Calls are emitted once the entire batch is complete. Hancho never invents
  a replacement call or returns a partial batch. Chat Completions sends indexed `delta.tool_calls` with
  `finish_reason: "tool_calls"` in the following chunk. Ollama sends whole
  calls in a `done: false` record before the final metrics. Responses emits
  [output item and argument events](https://developers.openai.com/api/reference/resources/responses/streaming-events)
  followed by `response.completed`. Wait for successful completion before
  acting. Discard calls if the stream ends early or reports an error.

## Compatibility

| Request | Result |
| --- | --- |
| `GET /v1/models`, `GET /v1/models/{id}` | The resident model only. The list is empty while unloaded. |
| `GET /v1/codex/models` | Authenticated Codex catalog with the loaded context and text tools. Empty when unloaded or when the model lacks a supported tool template. |
| `GET /v1/codex/catalog`, `POST /v1/codex/responses` | The `hancho-current` alias selects the loaded tool-capable model. Hancho ignores cloud reasoning preferences and structured session metadata and omits the optional hosted search tool. |
| [OpenAI Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create) | One JSON choice by default. `stream: true` sends SSE role and text deltas, a finish reason and `[DONE]`. `stream_options.include_usage: true` adds a usage chunk with empty choices. |
| [OpenAI Responses](https://developers.openai.com/api/docs/guides/streaming-responses) | Text or explicit input items, optional instructions and function tools. JSON by default or SSE with `stream: true`. No stored responses, background work or `previous_response_id`. |
| `GET /api/tags`, `POST /api/show`, [`GET /api/ps`](https://docs.ollama.com/api/ps) | The same ID. `show` accepts `model` and reports the architecture limit. `ps` reports the context actually loaded. |
| [Ollama chat](https://docs.ollama.com/api/chat) and [generate](https://docs.ollama.com/api/generate) | NDJSON by default. `stream: false` returns one JSON object. Read `message.content` or `response` respectively. Final records include `done`, `done_reason`, token counts and total elapsed nanoseconds including queue time. |
| `HEAD /`, `GET /api/version` | Authenticated probes. The version identifies Hancho. |

- Supply the exact `model` ID. Chat accepts leading `system` text or OpenAI
  `developer` instructions, then alternating `user` and `assistant` turns
  ending in `user` or a complete set of tool results.
  Use text strings or, for OpenAI, arrays of text parts. For Ollama generate,
  provide `prompt` and optional `system` text. Templates vary by GGUF.
- Responses combines adjacent user items into one turn for Codex workspace
  context. Hancho accepts Codex's `prompt_cache_key`, `client_metadata`,
  automatic or disabled reasoning summary and `reasoning.encrypted_content`
  include hint. These do not enable storage, prompt reuse or reasoning output.
- For automatic conversation titles, `/v1/codex/responses` also accepts
  tool-free `text.format` requests with a strict JSON object schema. These
  run on the same model. Hancho validates the entire object before emitting
  any text. The schema has the same limits as function parameters.
- Set a positive output limit up to 32,768 tokens with `max_completion_tokens`,
  legacy `max_tokens`, Responses `max_output_tokens` or Ollama `options.num_predict`. The default is half
  the loaded context, capped at 2,048. The rendered prompt plus that allowance
  must fit. A context error reports both counts. Reduce the output allowance
  or shorten the prompt. API requests never resize the model or truncate input.
  Between requests, Hancho can adjust the window as memory changes. Check
  `/api/ps` or `/v1/codex/models` for the current allocation. An idle resize
  preserves the loaded model ID and queued requests.
- JSON bodies are limited to 1 MiB, headers to 16 KiB and dialogue to
  1,002 messages including tool calls and results. Header and body reads each have
  a 10-second deadline. Generation has a 10-minute deadline.
- Hancho uses the model’s default chat settings and accepts Ollama
  `think: false`. Ollama `/api/generate` is text only. Hosted tools, images,
  raw templates, custom sampling, general structured output, embeddings and
  model management are outside this release. Clients cannot load a path,
  download weights, keep a model alive or switch models.

## Troubleshooting

- **401** means the key is missing or invalid. **403** means the host or
  origin was rejected. **404** can mean the published model changed.
  Refresh the list and check the endpoint.
- **400** indicates unsupported input or an oversized context. **413** means
  the body is too large. Send JSON with `Content-Type: application/json`.
- **422** indicates that the model returned invalid arguments, an unavailable
  function or a reply that violated the selected tool policy. After text has
  streamed, the error appears inside the stream. A token limit produces
  `length` or `response.incomplete`. Increase the output budget and retry.
- **503** includes `Retry-After`. Up to four requests can wait, with at most
  two per client. Waiting expires after 30 seconds. A queued chat turn gets
  the next slot, then the scheduler favors a different client from the last
  one. A stopped, disconnected or stalled stream can end with an error or a
  closed connection. Treat a missing final marker as an interruption.
- Model changes invalidate outstanding work even when the same ID is loaded
  again. Critical memory pressure cancels generation and unloads the model.
  Check **Model Status** in Hancho for memory, time to first text, token
  counts and throughput. Request bodies and keys stay out of diagnostics.

## Verification

The hosted tests on the Mac mini move a real tiny GGUF out of reach after
the first chat turn, exercise both protocols and verify the next chat turn,
cache isolation, pressure handling, cancellation and model changes.

With Node 24 or newer and npm installed, run
`mise exec -- Tests/Clients/run.sh` for an opt-in native test. It installs the
pinned official Python and Node SDKs in a temporary directory and uses the
tool-capable variant of the tiny GGUF fixture. Both client processes run against one loopback
listener. The test checks the model object's identity, load count and API
cache usage. Pass an absolute path to a local GGUF for an additional run
with a model that answers the test prompt with the single token `OK`.
For tool-capable models the SDKs also check a weather lookup for Paris,
stream assembly and a client-supplied result.
The test uses temporary keys and opens no app windows.

To repeat the Codex desktop protocol and CLI test, use a directory that already contains the
catalog file `Qwen3.5-2B-Q4_K_M.gguf`. Quit any other copy of that model
before starting this separate test process. Put `codex` on your path or set
`HANCHO_CODEX` and `HANCHO_CODEX_DESKTOP` to the CLI and desktop app-server
executables. Each defaults to `codex`.

```sh
HANCHO_TEST_DIR="/absolute/path/to/models" mise exec -- scripts/with-build.sh \
  cargo test --locked --release api::tests::codex_cli -- --ignored --exact --nocapture
```

The test installs the provider and profile in a temporary home with a pinned
cloud model, then edits preferences in both files. A temporary command supplies
the test credential in place of Keychain. The CLI uses the profile while the
cloud default is still selected. The desktop app-server then switches the
default to Hancho and discovers the loaded model. Each client reads a file
that reveals a random filename, then reads that file to get a fresh code.
The test checks each command, both exact answers, six requests on one model
load and preservation of the desktop selection.
