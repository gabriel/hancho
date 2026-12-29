//! Stateless OpenAI Responses. Translate explicit input items into the same
//! validated dialogue as Chat Completions. No stored IDs or hosted tools.
use super::{
    Error,
    input::Generation,
    wire::{Completion, Event},
};
use serde::Deserialize;
use serde_json::{Value, json};
use time::OffsetDateTime;

const INPUT: &str = "Send text, function calls and their outputs in input. Hancho requires the full history and does not store responses.";
const FUNCTION: &str = "Use client-defined function tools with a flat name and parameters.";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    model: String,
    input: Value,
    instructions: Option<String>,
    tools: Option<Vec<Value>>,
    tool_choice: Option<Value>,
    parallel_tool_calls: Option<bool>,
    max_output_tokens: Option<i64>,
    stream: Option<bool>,
    store: Option<bool>,
    background: Option<bool>,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Item {
    Message {
        role: String,
        content: Value,
    },
    FunctionCall {
        call_id: String,
        name: String,
        arguments: String,
    },
    FunctionCallOutput {
        call_id: String,
        output: Value,
    },
}

fn text(content: Value) -> Result<String, Error> {
    match content {
        Value::String(s) => Ok(s),
        Value::Array(parts) => parts
            .into_iter()
            .map(|p| match p["type"].as_str() {
                Some("input_text" | "output_text") => p["text"]
                    .as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| Error::bad(INPUT)),
                _ => Err(Error::bad(INPUT)),
            })
            .collect(),
        _ => Err(Error::bad(INPUT)),
    }
}

fn messages(instructions: Option<&str>, input: Value) -> Result<Vec<Value>, Error> {
    let mut messages = Vec::new();
    if let Some(s) = instructions.filter(|s| !s.is_empty()) {
        messages.push(json!({"role":"system","content":s}));
    }
    let items = match input {
        Value::String(s) => vec![json!({"role":"user","content":s})],
        Value::Array(items) if items.len() <= 1002 => items,
        _ => return Err(Error::bad(INPUT)),
    };
    for mut raw in items {
        let fields = raw.as_object_mut().ok_or_else(|| Error::bad(INPUT))?;
        fields.entry("type").or_insert(json!("message"));
        // Replayed SDK output items carry an item ID and completion status.
        // The correlation key is call_id. We never dereference an item ID.
        fields.remove("id");
        fields.remove("parsed_arguments");
        if fields
            .remove("status")
            .is_some_and(|s| !s.is_null() && s != "completed")
        {
            return Err(Error::bad(INPUT));
        }
        match serde_json::from_value::<Item>(raw).map_err(|_| Error::bad(INPUT))? {
            Item::Message { role, content } => {
                if !matches!(role.as_str(), "developer" | "system" | "user" | "assistant") {
                    return Err(Error::bad(INPUT));
                }
                messages.push(json!({"role":role,"content":text(content)?}));
            }
            Item::FunctionCall {
                call_id,
                name,
                arguments,
            } => {
                // A response may contain assistant text plus several parallel calls.
                if messages.last().is_none_or(|m| m["role"] != "assistant") {
                    messages.push(json!({"role":"assistant","content":null}));
                }
                let assistant = messages.last_mut().unwrap();
                if assistant["tool_calls"].is_null() {
                    assistant["tool_calls"] = json!([]);
                }
                assistant["tool_calls"].as_array_mut().unwrap().push(json!({
                    "type":"function","id":call_id,"function":{"name":name,"arguments":arguments}
                }));
            }
            Item::FunctionCallOutput { call_id, output } => {
                messages
                    .push(json!({"role":"tool","tool_call_id":call_id,"content":text(output)?}));
            }
        }
    }
    Ok(messages)
}

fn function(mut tool: Value) -> Result<Value, Error> {
    if tool["type"] != "function" {
        return Err(Error::bad(FUNCTION));
    }
    tool.as_object_mut().unwrap().remove("type");
    Ok(json!({"type":"function","function":tool}))
}

fn choice(mut value: Value) -> Result<Value, Error> {
    match value["type"].as_str() {
        Some("function") => function(value),
        Some("allowed_tools") => {
            let obj = value.as_object_mut().unwrap();
            obj.remove("type");
            let allowed = obj.remove("tools").ok_or_else(|| Error::bad(FUNCTION))?;
            let Value::Array(tools) = allowed else {
                return Err(Error::bad(FUNCTION));
            };
            obj.insert(
                "tools".into(),
                Value::Array(tools.into_iter().map(function).collect::<Result<_, _>>()?),
            );
            Ok(json!({"type":"allowed_tools","allowed_tools":value}))
        }
        None if value.is_string() => Ok(value),
        _ => Err(Error::bad(FUNCTION)),
    }
}

pub(super) struct Responses {
    response: Value,
    message_id: String,
    sequence: u64,
    sent_text: bool,
}

impl Responses {
    pub fn parse(bytes: &[u8]) -> Result<(Generation, Self), Error> {
        let req: Request = serde_json::from_slice(bytes).map_err(|_| Error::bad(INPUT))?;
        if req.store == Some(true) || req.background == Some(true) {
            return Err(Error::bad(INPUT));
        }
        let messages = messages(req.instructions.as_deref(), req.input)?;
        let tools = req.tools.unwrap_or_default();
        let selection = req.tool_choice.unwrap_or(json!("auto"));
        let chat = json!({
            "model":req.model,"messages":messages,"stream":req.stream,
            "tools":tools.iter().cloned().map(function).collect::<Result<Vec<_>,_>>()?,
            "tool_choice":choice(selection.clone())?,"parallel_tool_calls":req.parallel_tool_calls,
            "max_completion_tokens":req.max_output_tokens
        });
        let generation = Generation::from_responses(chat)?;
        let now = OffsetDateTime::now_utc();
        let nonce = now.unix_timestamp_nanos();
        let response = json!({
            "id":format!("resp_{nonce}"),"object":"response","model":req.model,"created_at":now.unix_timestamp(),
            "status":"in_progress","error":null,"incomplete_details":null,"output":[],"usage":null,
            "tools":tools,"tool_choice":selection,"parallel_tool_calls":req.parallel_tool_calls.unwrap_or(true),
            "instructions":req.instructions,"max_output_tokens":req.max_output_tokens,"store":false,
            "background":false,"previous_response_id":null,"metadata":{},"text":{"format":{"type":"text"}}
        });
        Ok((
            generation,
            Self {
                response,
                message_id: format!("msg_{nonce}"),
                sequence: 0,
                sent_text: false,
            },
        ))
    }

    fn event(&mut self, name: &str, mut data: Value) -> String {
        data["type"] = json!(name);
        data["sequence_number"] = json!(self.sequence);
        self.sequence += 1;
        format!("event: {name}\ndata: {data}\n\n")
    }

    fn start_text(&mut self) -> String {
        self.sent_text = true;
        let mut frames = self.event(
            "response.output_item.added",
            json!({
                "output_index":0,"item":{"type":"message","id":self.message_id,
                "status":"in_progress","role":"assistant","content":[]}
            }),
        );
        frames += &self.event(
            "response.content_part.added",
            json!({
                "item_id":self.message_id,"output_index":0,"content_index":0,
                "part":{"type":"output_text","text":"","annotations":[],"logprobs":[]}
            }),
        );
        frames
    }

    pub fn encode(&mut self, event: Event, stream: bool) -> String {
        let mut frames = String::new();
        if stream && self.sequence == 0 {
            frames += &self.event("response.created", json!({"response":self.response}));
            frames += &self.event("response.in_progress", json!({"response":self.response}));
        }
        match event {
            Event::Failed(error) => {
                frames += &self.event(
                    "error",
                    json!({"code":error.code,"message":error.message,"param":null}),
                );
            }
            Event::Delta(text) => {
                if !self.sent_text {
                    frames += &self.start_text();
                }
                frames += &self.event("response.output_text.delta", json!({
                    "item_id":self.message_id,"output_index":0,"content_index":0,"delta":text,"logprobs":[]
                }));
            }
            Event::Complete(done) => frames += &self.finish(done, stream),
        }
        frames
    }

    fn finish(&mut self, done: Completion, stream: bool) -> String {
        let mut frames = String::new();
        let mut output = Vec::new();
        let status = if done.truncated {
            "incomplete"
        } else {
            "completed"
        };
        if !done.text.is_empty() || done.calls.is_empty() || self.sent_text {
            let part =
                json!({"type":"output_text","text":done.text,"annotations":[],"logprobs":[]});
            let message = json!({"type":"message","id":self.message_id,"status":status,"role":"assistant","content":[part]});
            if stream {
                if !self.sent_text {
                    frames += &self.start_text();
                }
                frames += &self.event("response.output_text.done", json!({
                    "item_id":self.message_id,"output_index":0,"content_index":0,"text":done.text,"logprobs":[]
                }));
                frames += &self.event(
                    "response.content_part.done",
                    json!({
                        "item_id":self.message_id,"output_index":0,"content_index":0,"part":part
                    }),
                );
                frames += &self.event(
                    "response.output_item.done",
                    json!({"output_index":0,"item":message}),
                );
            }
            output.push(message);
        }
        for call in done.calls {
            let index = output.len();
            let id = format!("fc_{}", call.id);
            let arguments = call.arguments.to_string();
            let mut item = json!({"type":"function_call","id":id,"call_id":call.id,"name":call.name,
                                  "arguments":"","status":"in_progress"});
            if stream {
                frames += &self.event(
                    "response.output_item.added",
                    json!({"output_index":index,"item":item}),
                );
                frames += &self.event(
                    "response.function_call_arguments.delta",
                    json!({
                        "item_id":id,"output_index":index,"delta":arguments
                    }),
                );
                frames += &self.event(
                    "response.function_call_arguments.done",
                    json!({
                        "item_id":id,"output_index":index,"arguments":arguments,"name":call.name
                    }),
                );
            }
            item["arguments"] = json!(arguments);
            item["status"] = json!("completed");
            if stream {
                frames += &self.event(
                    "response.output_item.done",
                    json!({"output_index":index,"item":item}),
                );
            }
            output.push(item);
        }
        self.response["status"] = json!(status);
        self.response["output"] = Value::Array(output);
        self.response["usage"] = json!({
            "input_tokens":done.input,"output_tokens":done.output,"total_tokens":done.input+done.output,
            "input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":0}
        });
        if done.truncated {
            self.response["incomplete_details"] = json!({"reason":"max_output_tokens"});
        } else {
            self.response["completed_at"] = json!(OffsetDateTime::now_utc().unix_timestamp());
        }
        if !stream {
            return self.response.to_string();
        }
        frames += &self.event(
            &format!("response.{status}"),
            json!({"response":self.response}),
        );
        frames
    }
}
