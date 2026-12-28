"""Run against the ephemeral native test listener, never the user's service."""
import os

import ollama
import openai

host = "http://127.0.0.1:" + os.environ["HANCHO_TEST_PORT"]
client = openai.OpenAI(base_url=host + "/v1", api_key=os.environ["HANCHO_TEST_OPENAI"], max_retries=0)
local = ollama.Client(host=host, headers={"Authorization": "Bearer " + os.environ["HANCHO_TEST_OLLAMA"]})
model = client.models.list().data[0].id
assert model.startswith("gguf-")
assert client.models.retrieve(model).id == local.list().models[0].model == local.ps().models[0].model == model
assert local.show(model).capabilities == ["completion"]
prompt = "Reply with only the word OK."
messages = [{"role": "user", "content": prompt}]

answer = client.chat.completions.create(model=model, messages=messages, max_completion_tokens=8)
assert answer.choices[0].message.content == "OK" and answer.usage.completion_tokens == 1
chunks = list(client.chat.completions.create(
    model=model, messages=messages, stream=True, stream_options={"include_usage": True}
))
assert chunks[0].choices[0].delta.role == "assistant"
assert "".join(c.choices[0].delta.content or "" for c in chunks if c.choices) == "OK"
assert chunks[-2].choices[0].finish_reason == "stop" and chunks[-1].usage.completion_tokens == 1
assert local.chat(model=model, messages=messages).message.content == "OK"
assert local.generate(model=model, prompt=prompt).response == "OK"
chat = list(local.chat(model=model, messages=messages, stream=True))
assert "".join(row.message.content for row in chat) == "OK" and chat[-1].done
generated = list(local.generate(model=model, prompt=prompt, stream=True))
assert "".join(row.response for row in generated) == "OK" and generated[-1].done
try:
    client.chat.completions.create(model=model, messages=messages, temperature=0.5)
    raise AssertionError("Unsupported sampling should fail")
except openai.BadRequestError:
    pass
print("Python clients passed")
