//! The HTTP runtime formats validated model output for the requesting client.
use super::{
    Error, ModelInfo, Protocol,
    tools::{Call, Tools},
};
use hyper::StatusCode;
use serde_json::{Value, json};
use std::time::Instant;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

fn timestamp(date: OffsetDateTime) -> String {
    date.format(&Rfc3339).expect("modern UTC time")
}

impl Error {
    pub fn json(&self, protocol: Protocol) -> Value {
        if protocol == Protocol::OpenAI {
            let kind = match self.status {
                StatusCode::UNAUTHORIZED => "authentication_error",
                status if status.is_server_error() => "server_error",
                _ => "invalid_request_error",
            };
            json!({"error":{"message":self.message,"type":kind,"param":null,"code":self.code}})
        } else {
            json!({"error":self.message})
        }
    }
}

impl ModelInfo {
    pub fn openai(&self) -> Value {
        json!({"id":self.id, "object":"model", "owned_by":"hancho", "created":self.modified.unix_timestamp()})
    }

    // Codex uses a separate provider catalog for context limits, shell tools
    // and base instructions. Advertise the current allocation, not the GGUF
    // maximum, and leave permissions and execution to the client.
    pub fn codex(&self, managed: bool) -> Value {
        let slug = if managed {
            crate::codex::CURRENT
        } else {
            &self.id
        };
        json!({
            "slug":slug, "display_name":self.id, "description":"Local model served by Hancho.",
            "visibility":"list", "supported_in_api":true, "priority":1,
            "context_window":self.context, "max_context_window":self.context,
            "truncation_policy":{"mode":"tokens","limit":(self.context / 4).clamp(1, 2048)},
            "input_modalities":["text"], "supported_reasoning_levels":[],
            "default_reasoning_summary":"none", "support_verbosity":false,
            "shell_type":"unified_exec", "experimental_supported_tools":[],
            "base_instructions":"You are a coding assistant. Use exec_command with just cmd for shell commands in the working directory. Read the Output of each finished command. Answer in plain text as soon as you have the requested information."
        })
    }

    fn details(&self) -> Value {
        json!({"format":self.format,"family":self.architecture,"families":[self.architecture]})
    }

    pub fn ollama(&self, running: bool) -> Value {
        let mut entry = json!({
            "name":self.id, "model":self.id, "size":self.bytes, "details":self.details(),
            "modified_at":timestamp(self.modified)
        });
        if running {
            entry["context_length"] = json!(self.context);
        }
        entry
    }

    pub fn show(&self) -> Value {
        let mut capabilities = vec!["completion"];
        if self.tools {
            capabilities.push("tools");
        }
        json!({
            "details":self.details(), "capabilities":capabilities,
            "model_info":{
                "general.architecture":self.architecture,
                format!("{}.context_length", self.architecture):self.maximum
            }
        })
    }
}

#[derive(Debug)]
pub(super) struct Completion {
    pub text: String,
    pub calls: Vec<Call>,
    pub legacy: bool,
    pub input: u64,
    pub output: u64,
    pub truncated: bool,
}

impl Completion {
    pub fn from_native(response: &Value, tools: &Tools) -> Result<Self, Error> {
        Ok(Self {
            text: response["content"].as_str().unwrap_or_default().into(),
            calls: tools.calls(response)?,
            legacy: tools.legacy,
            input: response["input_tokens"].as_u64().unwrap_or_default(),
            output: response["output_tokens"].as_u64().unwrap_or_default(),
            truncated: response["truncated"] == true,
        })
    }
}

impl Call {
    fn openai(&self) -> Value {
        json!({"id":self.id,"type":"function","function":{
            "name":self.name,"arguments":self.arguments.to_string()
        }})
    }

    fn ollama(&self, index: usize) -> Value {
        json!({"id":self.id,"type":"function","function":{
            "index":index,"name":self.name,"arguments":self.arguments
        }})
    }
}

pub(super) enum Event {
    Delta(String),
    Complete(Completion),
    Failed(Error),
}

pub(super) struct Reply {
    pub protocol: Protocol,
    pub stream: bool,
    pub usage: bool,
    pub model: String,
    pub id: String,
    pub created: OffsetDateTime,
    pub started: Instant,
    pub sent_role: bool,
    pub responses: Option<super::responses::Responses>,
}

impl Reply {
    pub fn mime(&self) -> &'static str {
        match (self.stream, self.protocol) {
            (false, _) => "application/json",
            (true, Protocol::OpenAI) => "text/event-stream",
            (true, _) => "application/x-ndjson",
        }
    }

    fn chunk(&self, choices: Value, usage: Option<Value>) -> String {
        let mut data = json!({
            "id":self.id,"object":"chat.completion.chunk","model":self.model,
            "created":self.created.unix_timestamp(),"choices":choices
        });
        if self.usage {
            data["usage"] = usage.unwrap_or(Value::Null);
        }
        format!("data: {data}\n\n")
    }

    fn delta(&self, delta: Value) -> String {
        self.chunk(
            json!([{"index":0,"delta":delta,"finish_reason":null}]),
            None,
        )
    }

    pub fn encode(&mut self, event: Event) -> String {
        if let Some(responses) = &mut self.responses {
            return responses.encode(event, self.stream);
        }
        if let Event::Failed(error) = event {
            let body = error.json(self.protocol);
            return match self.protocol {
                Protocol::OpenAI => format!("data: {body}\n\n"),
                _ => format!("{body}\n"),
            };
        }
        if self.protocol == Protocol::OpenAI {
            self.openai(event)
        } else {
            self.ollama(event)
        }
    }

    fn ollama(&self, event: Event) -> String {
        let (text, result) = match &event {
            Event::Delta(delta) => (delta.as_str(), None),
            Event::Complete(done) => (
                if self.stream { "" } else { done.text.as_str() },
                Some(done),
            ),
            Event::Failed(_) => unreachable!(),
        };
        let mut row = json!({
            "model":self.model,"created_at":timestamp(OffsetDateTime::now_utc()),"done":false
        });
        if self.protocol == Protocol::Chat {
            row["message"] = json!({"role":"assistant","content":text});
        } else {
            row["response"] = json!(text);
        }
        let mut body = String::new();
        if let Some(done) = result {
            if !done.calls.is_empty() {
                row["message"]["tool_calls"] = Value::Array(
                    done.calls
                        .iter()
                        .enumerate()
                        .map(|(i, c)| c.ollama(i))
                        .collect(),
                );
                if self.stream {
                    // Ollama clients accumulate whole calls before the final metrics row.
                    body = format!("{row}\n");
                    row["message"] = json!({"role":"assistant","content":""});
                }
            }
            row["done"] = json!(true);
            row["done_reason"] = json!(if done.truncated { "length" } else { "stop" });
            row["prompt_eval_count"] = json!(done.input);
            row["eval_count"] = json!(done.output);
            row["total_duration"] = json!(self.started.elapsed().as_nanos() as u64);
        }
        format!("{body}{row}\n")
    }

    fn openai(&mut self, event: Event) -> String {
        let mut body = String::new();
        if self.stream && !self.sent_role {
            body += &self.delta(json!({"role":"assistant"}));
            self.sent_role = true;
        }
        let done = match event {
            Event::Delta(text) => {
                body += &self.delta(json!({"content":text}));
                return body;
            }
            Event::Complete(done) => done,
            Event::Failed(_) => unreachable!(),
        };
        let reason = if done.truncated {
            "length"
        } else if done.calls.is_empty() {
            "stop"
        } else if done.legacy {
            "function_call"
        } else {
            "tool_calls"
        };
        let usage = json!({"prompt_tokens":done.input,"completion_tokens":done.output,
                           "total_tokens":done.input + done.output});
        if !self.stream {
            let mut message = json!({"role":"assistant","content":done.text});
            if !done.calls.is_empty() {
                if done.text.is_empty() {
                    message["content"] = Value::Null;
                }
                if done.legacy {
                    message["function_call"] = done.calls[0].openai()["function"].take();
                } else {
                    message["tool_calls"] =
                        Value::Array(done.calls.iter().map(Call::openai).collect());
                }
            }
            return json!({
                "id":self.id,"object":"chat.completion","model":self.model,"created":self.created.unix_timestamp(),
                "choices":[{"index":0,"message":message,"finish_reason":reason}],"usage":usage
            }).to_string();
        }
        for (index, call) in done.calls.iter().enumerate() {
            let mut value = call.openai();
            body += &self.delta(if done.legacy {
                json!({"function_call":value["function"]})
            } else {
                value["index"] = json!(index);
                json!({"tool_calls":[value]})
            });
        }
        body += &self.chunk(json!([{"index":0,"delta":{},"finish_reason":reason}]), None);
        if self.usage {
            body += &self.chunk(json!([]), Some(usage));
        }
        body += "data: [DONE]\n\n";
        body
    }
}
