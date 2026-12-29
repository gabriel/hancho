import assert from "node:assert/strict";
import { Ollama } from "ollama";
import OpenAI from "openai";

const host = "http://127.0.0.1:" + process.env.HANCHO_TEST_PORT;
const client = new OpenAI({ baseURL: host + "/v1", apiKey: process.env.HANCHO_TEST_OPENAI, maxRetries: 0 });
const local = new Ollama({ host, headers: { Authorization: "Bearer " + process.env.HANCHO_TEST_OLLAMA } });
const model = (await client.models.list()).data[0].id;
assert.equal((await client.models.retrieve(model)).id, model);
assert.equal((await local.list()).models[0].model, model);
assert.equal((await local.ps()).models[0].model, model);
const { capabilities } = await local.show({ model });
assert.ok(capabilities.includes("completion"));
const question = "Reply with only the word OK.";
const messages = [{ role: "user", content: question }];
const answer = await client.chat.completions.create({ model, messages, max_tokens: 8 });
assert.equal(answer.choices[0].message.content, "OK");
const chunks = await Array.fromAsync(await client.chat.completions.create({
  model, messages, stream: true, stream_options: { include_usage: true },
}));
assert.equal(chunks[0].choices[0].delta.role, "assistant");
assert.equal(chunks.map(c => c.choices[0]?.delta.content).join(""), "OK");
assert.equal(chunks.at(-2).choices[0].finish_reason, "stop");
assert.equal(chunks.at(-1).usage.completion_tokens, 1);
assert.equal((await local.chat({ model, messages })).message.content, "OK");
assert.equal((await local.generate({ model, prompt: question })).response, "OK");
const chat = await Array.fromAsync(await local.chat({ model, messages, stream: true }));
assert.equal(chat.map(row => row.message.content).join(""), "OK");
assert.ok(chat.at(-1).done);
const prompt = await Array.fromAsync(await local.generate({ model, prompt: question, stream: true }));
assert.equal(prompt.map(row => row.response).join(""), "OK");
assert.ok(prompt.at(-1).done);
await assert.rejects(local.generate({ model: "unloaded", prompt: question }), error => error.status_code === 404);
if (capabilities.includes("tools")) {
  const tools = [{ type: "function", function: {
    name: "get_weather", description: "Look up current weather for one city.", strict: true,
    parameters: {
      type: "object", properties: { city: { type: "string" } },
      required: ["city"], additionalProperties: false,
    },
  } }];
  const messages = [{ role: "user", content: "Call get_weather for Paris. After you receive the result reply with only OK." }];
  const response = await client.chat.completions.create({ model, messages, tools, tool_choice: "auto" });
  const { message, finish_reason } = response.choices[0];
  assert.equal(finish_reason, "tool_calls");
  assert.equal(message.tool_calls.length, 1);
  const [call] = message.tool_calls;
  assert.ok(call.id);
  assert.equal(call.function.name, "get_weather");
  assert.deepEqual(JSON.parse(call.function.arguments), { city: "Paris" });
  const result = { role: "tool", tool_call_id: call.id, content: "Sunny" };
  const reply = await client.chat.completions.create({ model, messages: [...messages, message, result] });
  assert.equal(reply.choices[0].message.content.trim(), "OK");
  const stream = client.chat.completions.stream({ model, messages, tools, parallel_tool_calls: false });
  const completed = await stream.finalChatCompletion();
  assert.equal(completed.choices[0].finish_reason, "tool_calls");
  const [streamed] = completed.choices[0].message.tool_calls;
  assert.notEqual(streamed.id, call.id);
  assert.deepEqual(JSON.parse(streamed.function.arguments), { city: "Paris" });

  const flat = [{ type: "function", ...tools[0].function }];
  const events = client.responses.stream({ model, input: messages[0].content, tools: flat, store: false });
  const args = [];
  for await (const event of events) {
    if (event.type === "response.function_call_arguments.delta") args.push(event.delta);
  }
  const final = await events.finalResponse();
  assert.equal(final.status, "completed");
  const invocation = final.output.find(item => item.type === "function_call");
  assert.equal(invocation.name, "get_weather");
  assert.equal(invocation.arguments, args.join(""));
  assert.deepEqual(JSON.parse(invocation.arguments), { city: "Paris" });
  const receipt = { type: "function_call_output", call_id: invocation.call_id, output: "Sunny" };
  const followup = await client.responses.create({ model, input: [...messages, ...final.output, receipt] });
  assert.equal(followup.output_text.trim(), "OK");

  const chat = await local.chat({ model, messages, tools });
  assert.equal(chat.message.tool_calls.length, 1);
  const fn = chat.message.tool_calls[0].function;
  assert.equal(fn.name, "get_weather");
  assert.deepEqual(fn.arguments, { city: "Paris" });
  const tool = { role: "tool", tool_name: fn.name, content: "Sunny" };
  const after = await local.chat({ model, messages: [...messages, chat.message, tool], tools });
  assert.equal(after.message.content.trim(), "OK");
  const rows = await Array.fromAsync(await local.chat({ model, messages, tools, stream: true }));
  assert.ok(rows.at(-1).done && !rows.at(-1).message.tool_calls);
  assert.deepEqual(rows.flatMap(row => row.message.tool_calls ?? []).map(c => c.function), [fn]);
  console.log("Node function calls and replay passed");
}
console.log("Node clients passed");
