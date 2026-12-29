//! Stateless OpenAI Responses. Translate explicit input items into the same
//! validated dialogue as Chat Completions. No stored IDs or hosted tools.
use super::{
    Error,
    input::Generation,
    tools::{MAX_CALLS, object_validator, valid_name},
    wire::{Completion, Event},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use time::OffsetDateTime;

const INPUT: &str = "Send text, function calls and their outputs in input. Hancho requires the full history and does not store responses.";
const FUNCTION: &str = "Use client-defined function tools, optionally grouped in a namespace.";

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
    // Codex sends these hints even for custom local providers. Never store
    // session identifiers, cache client prompts or expose private reasoning.
    #[serde(rename = "prompt_cache_key")]
    _prompt_cache_key: Option<String>,
    client_metadata: Option<HashMap<String, Value>>,
    metadata: Option<HashMap<String, Value>>,
    #[serde(rename = "include")]
    _include: Option<Vec<Include>>,
    reasoning: Option<Reasoning>,
    text: Option<Text>,
}

// The interactive CLI requests a short JSON title in a separate, tool-free
// turn. Keep the same limits and offline validation as function parameters.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Text {
    format: Format,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Format {
    Text,
    JsonSchema {
        name: String,
        strict: bool,
        schema: Value,
    },
}

pub(super) struct OutputSchema {
    pub schema: Value,
    validator: jsonschema::Validator,
}

impl OutputSchema {
    pub fn check(&self, response: &Value) -> Result<(), Error> {
        let object = response["content"]
            .as_str()
            .and_then(|s| serde_json::from_str::<Value>(s).ok());
        if response["truncated"] == true || !object.is_some_and(|v| self.validator.is_valid(&v)) {
            return Err(Error::new(
                hyper::StatusCode::UNPROCESSABLE_ENTITY,
                "invalid_output",
                "The model did not return a complete object matching the response schema.",
            ));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
enum Include {
    #[serde(rename = "reasoning.encrypted_content")]
    Reasoning,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Reasoning {
    effort: Option<String>,
    summary: Option<String>,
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
        namespace: Option<String>,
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
                let content = text(content)?;
                // Codex sends environment context and the user's request as
                // adjacent user items. Preserve both in one template turn.
                if role == "user"
                    && let Some(last) = messages.last_mut().filter(|m| m["role"] == "user")
                    && let Value::String(previous) = &mut last["content"]
                {
                    previous.push_str("\n\n");
                    previous.push_str(&content);
                } else {
                    messages.push(json!({"role":role,"content":content}));
                }
            }
            Item::FunctionCall {
                call_id,
                namespace,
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
                let name = match namespace {
                    Some(ns) => qualified(&ns, &name)?,
                    None => name,
                };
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

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Namespace {
    name: String,
    description: Option<String>,
    tools: Vec<Value>,
}

fn qualified(namespace: &str, name: &str) -> Result<String, Error> {
    if !valid_name(namespace) || !valid_name(name) {
        return Err(Error::bad(FUNCTION));
    }
    let full = format!("{namespace}__{name}");
    if !valid_name(&full) {
        return Err(Error::bad(
            "Use at most 64 characters for the combined namespace__function name.",
        ));
    }
    Ok(full)
}

// llama.cpp uses flat function names. Keep a request-local reverse map so
// streamed events and the final response both preserve the public namespace.
type Namespaces = HashMap<String, (String, String)>;

fn definitions(tools: &[Value]) -> Result<(Vec<Value>, Namespaces), Error> {
    let mut functions = Vec::new();
    let mut namespaces = Namespaces::new();
    // A namespace description is repeated in every child prompt. Bound the
    // expansion separately so a single large string cannot multiply 128x.
    let mut remaining = super::server::MAX_BODY;
    if tools.len() > MAX_CALLS {
        return Err(Error::bad(FUNCTION));
    }
    for mut tool in tools.iter().cloned() {
        if tool["type"] == "namespace" {
            tool.as_object_mut().unwrap().remove("type");
            let group: Namespace =
                serde_json::from_value(tool).map_err(|_| Error::bad(FUNCTION))?;
            if group.tools.is_empty() || group.tools.len() + functions.len() > MAX_CALLS {
                return Err(Error::bad(FUNCTION));
            }
            for mut child in group.tools {
                let name = child["name"]
                    .as_str()
                    .ok_or_else(|| Error::bad(FUNCTION))?
                    .to_owned();
                let flat = qualified(&group.name, &name)?;
                child["name"] = json!(flat);
                if let Some(prefix) = &group.description {
                    remaining = remaining
                        .checked_sub(prefix.len())
                        .ok_or_else(|| Error::bad(FUNCTION))?;
                    let description = match &child["description"] {
                        Value::Null => "",
                        Value::String(s) => s.as_str(),
                        _ => return Err(Error::bad(FUNCTION)),
                    };
                    child["description"] = json!(format!("{prefix}\n{description}"));
                }
                namespaces.insert(flat, (group.name.clone(), name));
                functions.push(function(child)?);
            }
        } else {
            functions.push(function(tool)?);
        }
    }
    Ok((functions, namespaces))
}

fn selected(mut tool: Value, namespaces: &Namespaces) -> Result<Value, Error> {
    let name = tool["name"]
        .as_str()
        .ok_or_else(|| Error::bad(FUNCTION))?
        .to_owned();
    if let Some(namespace) = tool.as_object_mut().unwrap().remove("namespace") {
        let ns = namespace.as_str().ok_or_else(|| Error::bad(FUNCTION))?;
        let flat = qualified(ns, &name)?;
        if !namespaces
            .get(&flat)
            .is_some_and(|(group, child)| group == ns && child == &name)
        {
            return Err(Error::bad(FUNCTION));
        }
        tool["name"] = json!(flat);
    } else if namespaces.contains_key(&name) {
        return Err(Error::bad(FUNCTION));
    }
    function(tool)
}

fn choice(mut value: Value, namespaces: &Namespaces) -> Result<Value, Error> {
    match value["type"].as_str() {
        Some("function") => selected(value, namespaces),
        Some("allowed_tools") => {
            let obj = value.as_object_mut().unwrap();
            obj.remove("type");
            let allowed = obj.remove("tools").ok_or_else(|| Error::bad(FUNCTION))?;
            let Value::Array(tools) = allowed else {
                return Err(Error::bad(FUNCTION));
            };
            obj.insert(
                "tools".into(),
                Value::Array(
                    tools
                        .into_iter()
                        .map(|t| selected(t, namespaces))
                        .collect::<Result<_, _>>()?,
                ),
            );
            Ok(json!({"type":"allowed_tools","allowed_tools":value}))
        }
        None if value.is_string() => Ok(value),
        _ => Err(Error::bad(FUNCTION)),
    }
}

pub(super) struct Responses {
    response: Value,
    namespaces: Namespaces,
    message_id: String,
    sequence: u64,
    sent_text: bool,
}

impl Responses {
    pub fn parse(bytes: &[u8]) -> Result<(Generation, Self), Error> {
        Self::request(bytes, false)
    }

    pub fn codex(bytes: &[u8]) -> Result<(Generation, Self), Error> {
        Self::request(bytes, true)
    }

    fn request(bytes: &[u8], codex: bool) -> Result<(Generation, Self), Error> {
        let req: Request = serde_json::from_slice(bytes).map_err(|_| Error::bad(INPUT))?;
        // Codex can carry reasoning preferences from another provider and
        // attach structured session metadata. Neither enters the model.
        if req.store == Some(true)
            || req.background == Some(true)
            || (!codex
                && (req.text.is_some()
                    || req.metadata.is_some()
                    || req
                        .client_metadata
                        .is_some_and(|m| m.values().any(|v| !v.is_string()))))
            || req.reasoning.is_some_and(|r| {
                !codex
                    && (r.effort.is_some()
                        || !matches!(r.summary.as_deref(), None | Some("auto" | "none")))
            })
        {
            return Err(Error::bad(INPUT));
        }
        let messages = messages(req.instructions.as_deref(), req.input)?;
        let selection = req.tool_choice.unwrap_or(json!("auto"));
        let mut tools = req.tools.unwrap_or_default();
        // Desktop offers provider-hosted search by default, even offline.
        // Only expose functions the client can execute. Keep explicit tool
        // selections strict and never claim a hosted search was performed.
        if codex && (selection == "auto" || selection == "none") {
            tools.retain(|tool| tool["type"] != "web_search");
        }
        let (functions, namespaces) = definitions(&tools)?;
        let chat = json!({
            "model":req.model,"messages":messages,"stream":req.stream,
            "tools":functions,
            "tool_choice":choice(selection.clone(), &namespaces)?,"parallel_tool_calls":req.parallel_tool_calls,
            "max_completion_tokens":req.max_output_tokens
        });
        let mut generation = Generation::from_responses(chat)?;
        let text = req.text.unwrap_or(Text {
            format: Format::Text,
        });
        if let Format::JsonSchema {
            name,
            strict,
            schema,
        } = &text.format
        {
            if !strict || !valid_name(name) || schema["type"] != "object" || !tools.is_empty() {
                return Err(Error::bad("Use a strict JSON object schema without tools."));
            }
            generation.output_schema = Some(OutputSchema {
                schema: schema.clone(),
                validator: object_validator(schema, &mut 8192)?,
            });
            generation.disable_thinking = true;
        }
        let now = OffsetDateTime::now_utc();
        let nonce = now.unix_timestamp_nanos();
        let response = json!({
            "id":format!("resp_{nonce}"),"object":"response","model":req.model,"created_at":now.unix_timestamp(),
            "status":"in_progress","error":null,"incomplete_details":null,"output":[],"usage":null,
            "tools":tools,"tool_choice":selection,"parallel_tool_calls":req.parallel_tool_calls.unwrap_or(true),
            "instructions":req.instructions,"max_output_tokens":req.max_output_tokens,"store":false,
            "background":false,"previous_response_id":null,"metadata":{},"text":text
        });
        Ok((
            generation,
            Self {
                response,
                namespaces,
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
            if let Some((namespace, name)) = self.namespaces.get(&call.name) {
                item["namespace"] = json!(namespace);
                item["name"] = json!(name);
            }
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
                        "item_id":id,"output_index":index,"arguments":arguments,"name":item["name"]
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
