//! Formatting happens on the HTTP runtime. The model worker emits only text and counts.
use super::{Error, ModelInfo, Protocol};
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

    fn details(&self) -> Value {
        json!({"format":"gguf","family":self.architecture,"families":[self.architecture]})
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
        json!({
            "details":self.details(), "capabilities":["completion"],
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
    pub input: u64,
    pub output: u64,
    pub truncated: bool,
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

    pub fn encode(&mut self, event: Event) -> String {
        if let Event::Failed(error) = event {
            let body = error.json(self.protocol);
            return match self.protocol {
                Protocol::OpenAI => format!("data: {body}\n\n"),
                _ => format!("{body}\n"),
            };
        }
        let (text, result) = match &event {
            Event::Delta(delta) => (delta.as_str(), None),
            Event::Complete(done) => (
                if self.stream { "" } else { done.text.as_str() },
                Some(done),
            ),
            Event::Failed(_) => unreachable!(),
        };
        let reason = if result.is_some_and(|c| c.truncated) {
            "length"
        } else {
            "stop"
        };
        let message = json!({"role":"assistant","content":text});
        if self.protocol != Protocol::OpenAI {
            let mut row = json!({
                "model":self.model,"created_at":timestamp(OffsetDateTime::now_utc()),"done":result.is_some()
            });
            if self.protocol == Protocol::Chat {
                row["message"] = message;
            } else {
                row["response"] = json!(text);
            }
            if let Some(done) = result {
                row["done_reason"] = json!(reason);
                row["prompt_eval_count"] = json!(done.input);
                row["eval_count"] = json!(done.output);
                row["total_duration"] = json!(self.started.elapsed().as_nanos() as u64);
            }
            return format!("{row}\n");
        }
        let mut body = String::new();
        if self.stream && !self.sent_role {
            body += &self.chunk(
                json!([{"index":0,"delta":{"role":"assistant"},"finish_reason":null}]),
                None,
            );
            self.sent_role = true;
        }
        if let Some(done) = result {
            let usage = json!({"prompt_tokens":done.input,"completion_tokens":done.output,
                               "total_tokens":done.input + done.output});
            if !self.stream {
                return json!({
                    "id":self.id,"object":"chat.completion","model":self.model,"created":self.created.unix_timestamp(),
                    "choices":[{"index":0,"message":message,"finish_reason":reason}],"usage":usage
                }).to_string();
            }
            body += &self.chunk(json!([{"index":0,"delta":{},"finish_reason":reason}]), None);
            if self.usage {
                body += &self.chunk(json!([]), Some(usage));
            }
            body += "data: [DONE]\n\n";
        } else {
            body += &self.chunk(
                json!([{"index":0,"delta":{"content":text},"finish_reason":null}]),
                None,
            );
        }
        body
    }
}
