# Local API

Use the model already running in Hancho from OpenAI Chat Completions and
Ollama clients on the same Mac. Both clients can stay connected to the same
service. Hancho runs one generation at a time on the same model as chat.

## Connect a client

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
| OpenAI | `http://127.0.0.1:11437/v1` | `POST /v1/chat/completions` |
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

## Compatibility

| Request | Result |
| --- | --- |
| `GET /v1/models`, `GET /v1/models/{id}` | The resident model only. The list is empty while unloaded. |
| [OpenAI Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create) | One JSON choice by default. `stream: true` sends SSE role and text deltas, a finish reason and `[DONE]`. `stream_options.include_usage: true` adds a usage chunk with empty choices. |
| `GET /api/tags`, `POST /api/show`, [`GET /api/ps`](https://docs.ollama.com/api/ps) | The same ID. `show` accepts `model` and reports the architecture limit. `ps` reports the context actually loaded. |
| [Ollama chat](https://docs.ollama.com/api/chat) and [generate](https://docs.ollama.com/api/generate) | NDJSON by default. `stream: false` returns one JSON object. Read `message.content` or `response` respectively. Final records include `done`, `done_reason`, token counts and total elapsed nanoseconds including queue time. |
| `HEAD /`, `GET /api/version` | Authenticated probes. The version identifies Hancho. |

- Supply the exact `model` ID. Chat accepts one optional leading `system`
  message, then alternating `user` and `assistant` turns ending in `user`.
  Use text strings or, for OpenAI, arrays of text parts. For Ollama generate,
  provide `prompt` and optional `system` text. Templates vary by GGUF.
- Set a positive output limit up to 32,768 tokens with `max_completion_tokens`,
  legacy `max_tokens` or Ollama `options.num_predict`. The default is half
  the loaded context, capped at 2,048. The rendered prompt plus that allowance
  must fit. A context error reports both counts. Reduce the output allowance
  or shorten the prompt. No automatic refit or truncation of input occurs.
- JSON bodies are limited to 1 MiB, headers to 16 KiB and dialogue to
  1,001 turns plus the system message. Header and body reads each have
  a 10-second deadline. Generation has a 10-minute deadline.
- Hancho uses the model’s default chat settings. Empty tool lists are
  accepted. Tools, images, raw templates, custom sampling, reasoning controls,
  structured output, Responses, embeddings and model management are outside
  this release. Clients cannot load a path, download weights, keep a model
  alive or switch models.

## Troubleshooting

- **401** means the key is missing or invalid. **403** means the host or
  origin was rejected. **404** can mean the published model changed.
  Refresh the list and check the endpoint.
- **400** indicates unsupported input or an oversized context. **413** means
  the body is too large. Send JSON with `Content-Type: application/json`.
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
same tiny GGUF fixture. Both client processes run against one loopback
listener. The test checks the model object's identity, load count and API
cache usage. Pass an absolute path to a local GGUF for an additional run
with a model that answers the test prompt with the single token `OK`.
The test uses temporary keys and opens no app windows.
