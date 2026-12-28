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
assert.deepEqual((await local.show({ model })).capabilities, ["completion"]);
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
console.log("Node clients passed");
