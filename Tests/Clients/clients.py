"""Run against the ephemeral native test listener, never the user's service."""
import json
import os

import ollama
import openai

host = "http://127.0.0.1:" + os.environ["HANCHO_TEST_PORT"]
client = openai.OpenAI(base_url=host + "/v1", api_key=os.environ["HANCHO_TEST_OPENAI"], max_retries=0)
local = ollama.Client(host=host, headers={"Authorization": "Bearer " + os.environ["HANCHO_TEST_OLLAMA"]})
model = client.models.list().data[0].id
assert model.startswith("gguf-")
assert client.models.retrieve(model).id == local.list().models[0].model == local.ps().models[0].model == model
capabilities = local.show(model).capabilities
assert "completion" in capabilities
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

if "tools" in capabilities:
    functions = [{"type": "function", "function": {
        "name": "get_weather", "description": "Look up current weather for one city.", "strict": True,
        "parameters": {
            "type": "object", "properties": {"city": {"type": "string"}},
            "required": ["city"], "additionalProperties": False,
        },
    }}]
    question = [{"role": "user", "content": "Call get_weather for Paris. After you receive the result reply with only OK."}]
    choice = {"type": "function", "function": {"name": "get_weather"}}
    answer = client.chat.completions.parse(
        model=model, messages=question, tools=functions, tool_choice=choice, parallel_tool_calls=False,
    ).choices[0]
    assert answer.finish_reason == "tool_calls" and len(answer.message.tool_calls) == 1
    call = answer.message.tool_calls[0]
    assert call.id and call.type == "function" and call.function.name == "get_weather"
    assert call.function.parsed_arguments == json.loads(call.function.arguments) == {"city": "Paris"}
    result = {"role": "tool", "tool_call_id": call.id, "content": "Sunny"}
    followup = client.chat.completions.create(
        model=model, messages=question + [answer.message, result], tools=functions, tool_choice="none",
    ).choices[0]
    assert followup.finish_reason == "stop" and followup.message.content.strip() == "OK"
    with client.chat.completions.stream(
        model=model, messages=question, tools=functions, tool_choice="required", stream_options={"include_usage": True},
    ) as stream:
        completed = stream.get_final_completion()
    streamed = completed.choices[0].message.tool_calls[0]
    assert streamed.id and streamed.id != call.id and streamed.function.parsed_arguments == {"city": "Paris"}
    assert completed.choices[0].finish_reason == "tool_calls" and completed.usage.completion_tokens > 0

    flat = [{"type": "function", **functions[0]["function"]}]
    response = client.responses.parse(model=model, input=question, tools=flat, store=False,
                                      tool_choice={"type": "function", "name": "get_weather"})
    invocation, = (item for item in response.output if item.type == "function_call")
    assert invocation.call_id and invocation.name == "get_weather"
    assert invocation.parsed_arguments == {"city": "Paris"} and response.status == "completed"
    receipt = {"type": "function_call_output", "call_id": invocation.call_id, "output": "Sunny"}
    with client.responses.stream(model=model, input=question + response.output + [receipt]) as stream:
        text = "".join(e.delta for e in stream if e.type == "response.output_text.delta")
        assert text.strip() == "OK" and stream.get_final_response().output_text == text

    def get_weather(city: str) -> str:
        """Look up current weather for one city."""
        raise AssertionError("Only the client decides when to run a tool")

    reply = local.chat(model=model, messages=question, tools=[get_weather], think=False)
    assert reply.done and reply.done_reason == "stop" and len(reply.message.tool_calls) == 1
    function = reply.message.tool_calls[0].function
    assert function.name == "get_weather" and function.arguments == {"city": "Paris"}
    result = {"role": "tool", "tool_name": function.name, "content": "Sunny"}
    followup = local.chat(model=model, messages=question + [reply.message, result], tools=[get_weather])
    assert followup.message.content.strip() == "OK" and not followup.message.tool_calls
    rows = list(local.chat(model=model, messages=question, tools=[get_weather], stream=True))
    assert rows[-1].done and not rows[-1].message.tool_calls
    assert [c.function for r in rows if not r.done for c in r.message.tool_calls or []] == [function]
    print("Python function calls and replay passed")
print("Python clients passed")
