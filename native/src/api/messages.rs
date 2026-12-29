//! Validate replayed dialogues and convert only recognized fields to llama.cpp chat messages.
use super::{
    Error, Protocol,
    tools::{Kind, MAX_CALLS, valid_name},
};
use fritz_gguf::literal_text;
use serde::{Deserialize, de::IgnoredAny};
use serde_json::{Value, json};
use std::collections::HashSet;

const DIALOGUE: &str = "Start with optional system text, then alternate user and assistant messages. End with a user message or all results for the last tool calls.";
const HISTORY: &str = "Match each assistant function call to exactly one tool result. Use tool_call_id for OpenAI and tool_name or call order for Ollama.";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Message {
    role: Role,
    content: Option<Content>,
    name: Option<String>,
    tool_calls: Option<Vec<HistoryCall>>,
    tool_call_id: Option<String>,
    tool_name: Option<String>,
    function_call: Option<Invocation>,
    // SDKs may include empty metadata when replaying a typed assistant message.
    #[serde(rename = "refusal")]
    _refusal: Option<()>,
    #[serde(rename = "audio")]
    _audio: Option<()>,
    #[serde(rename = "parsed")]
    _parsed: Option<()>,
    annotations: Option<Vec<IgnoredAny>>,
    images: Option<Vec<IgnoredAny>>,
    thinking: Option<String>,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Role {
    System,
    Developer,
    User,
    Assistant,
    Tool,
    Function,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Content {
    Text(String),
    Parts(Vec<Part>),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Part {
    #[serde(rename = "type")]
    kind: String,
    text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HistoryCall {
    id: Option<String>,
    #[serde(rename = "type")]
    kind: Option<Kind>,
    function: Invocation,
    #[serde(rename = "index")]
    _index: Option<usize>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Invocation {
    name: String,
    arguments: Value,
    #[serde(rename = "index")]
    _index: Option<usize>,
    // OpenAI's parse helper attaches a second copy. Trust only arguments.
    #[serde(rename = "parsed_arguments")]
    _parsed: Option<IgnoredAny>,
}

struct Pending {
    id: String,
    name: String,
    legacy: bool,
    result: Option<Value>,
}

impl Message {
    fn text(&mut self, openai: bool) -> Result<String, Error> {
        if self.images.as_ref().is_some_and(|v| !v.is_empty())
            || self.annotations.as_ref().is_some_and(|v| !v.is_empty())
            || self.thinking.as_ref().is_some_and(|v| !v.is_empty())
            || self.name.as_ref().is_some_and(|s| !valid_name(s))
        {
            return Err(Error::bad(DIALOGUE));
        }
        let text = match self.content.take() {
            None if self.role == Role::Assistant => String::new(),
            Some(Content::Text(text)) => text,
            Some(Content::Parts(parts)) if openai && parts.iter().all(|p| p.kind == "text") => {
                parts.into_iter().map(|p| p.text).collect()
            }
            _ => return Err(Error::bad(DIALOGUE)),
        };
        Ok(literal_text(&text))
    }

    fn result(self, openai: bool, pending: &mut [Pending], text: String) -> Result<(), Error> {
        let legacy = self.role == Role::Function;
        if legacy && (!openai || self.name.is_none() || self.tool_call_id.is_some())
            || openai && !legacy && self.tool_call_id.is_none()
            || openai && self.tool_name.is_some()
            || self.tool_name.is_some() && self.name.is_some()
        {
            return Err(Error::bad(HISTORY));
        }
        let name = self.tool_name.or(self.name);
        let call = pending
            .iter_mut()
            .find(|p| {
                p.result.is_none()
                    && legacy == p.legacy
                    && self.tool_call_id.as_ref().is_none_or(|id| *id == p.id)
                    && name.as_ref().is_none_or(|n| *n == p.name)
            })
            .ok_or_else(|| Error::bad(HISTORY))?;
        call.result =
            Some(json!({"role":"tool","content":text,"tool_call_id":call.id,"name":call.name}));
        Ok(())
    }
}

fn history_call(
    call: HistoryCall,
    openai: bool,
    legacy: bool,
    index: usize,
    ids: &mut HashSet<String>,
) -> Result<(Value, Pending), Error> {
    let Invocation {
        name, arguments, ..
    } = call.function;
    if !valid_name(&name) || openai && !legacy && (call.id.is_none() || call.kind.is_none()) {
        return Err(Error::bad(HISTORY));
    }
    let id = call.id.unwrap_or_else(|| format!("history_{index}"));
    if id.is_empty()
        || id.len() > 256
        || !id.bytes().all(|b| b.is_ascii_graphic())
        || id.contains("<|")
        || !ids.insert(id.clone())
    {
        return Err(Error::bad(HISTORY));
    }
    let args = match arguments {
        Value::String(s) if openai => serde_json::from_str(&s).map_err(|_| Error::bad(HISTORY))?,
        args if !openai => args,
        _ => return Err(Error::bad(HISTORY)),
    };
    if !args.is_object() {
        return Err(Error::bad(HISTORY));
    }
    let function = json!({"name":name, "arguments":literal_text(&args.to_string())});
    Ok((
        json!({"type":"function","id":id,"function":function}),
        Pending {
            id,
            name,
            legacy,
            result: None,
        },
    ))
}

pub(super) fn dialogue(protocol: Protocol, turns: Vec<Message>) -> Result<Vec<Value>, Error> {
    if turns.len() > 1002 {
        return Err(Error::bad(
            "Send at most 1002 messages including tool calls and results.",
        ));
    }
    let openai = protocol == Protocol::OpenAI;
    let mut messages = Vec::<Value>::new();
    let mut pending = Vec::<Pending>::new();
    let mut ids = HashSet::new();
    let mut expect_assistant = false;
    for mut turn in turns {
        let text = turn.text(openai)?;
        let mut calls = turn.tool_calls.take().unwrap_or_default();
        let legacy = turn.function_call.is_some();
        if let Some(function) = turn.function_call.take() {
            if !openai || !calls.is_empty() {
                return Err(Error::bad(HISTORY));
            }
            calls.push(HistoryCall {
                id: None,
                kind: None,
                function,
                _index: None,
            });
        }
        if calls.len() > MAX_CALLS || !calls.is_empty() && turn.role != Role::Assistant {
            return Err(Error::bad(HISTORY));
        }
        if matches!(turn.role, Role::Tool | Role::Function) {
            turn.result(openai, &mut pending, text)?;
            // Some templates only associate results by order, even when the
            // client supplies IDs. Restore call order for out-of-order replies.
            if pending.iter().all(|p| p.result.is_some()) {
                messages.extend(pending.drain(..).map(|p| p.result.unwrap()));
                expect_assistant = true;
            }
            continue;
        }
        if !pending.is_empty() || turn.tool_call_id.is_some() || turn.tool_name.is_some() {
            return Err(Error::bad(HISTORY));
        }
        if calls.is_empty() && text.trim().is_empty() {
            return Err(Error::bad(DIALOGUE));
        }
        let role = match turn.role {
            Role::System | Role::Developer if openai || turn.role == Role::System => {
                if let Some(previous) = messages.last_mut() {
                    if previous["role"] != "system" {
                        return Err(Error::bad(DIALOGUE));
                    }
                    let prefix = previous["content"].as_str().unwrap();
                    previous["content"] = json!(format!("{prefix}\n\n{text}"));
                    continue;
                }
                "system"
            }
            Role::User if !expect_assistant => {
                expect_assistant = true;
                "user"
            }
            Role::Assistant if expect_assistant => {
                expect_assistant = false;
                "assistant"
            }
            _ => return Err(Error::bad(DIALOGUE)),
        };
        let mut message = json!({"role":role, "content":text});
        if let Some(name) = turn.name {
            message["name"] = json!(name);
        }
        if !calls.is_empty() {
            let mut native = Vec::new();
            for call in calls {
                let (value, link) = history_call(call, openai, legacy, ids.len(), &mut ids)?;
                native.push(value);
                pending.push(link);
            }
            message["tool_calls"] = Value::Array(native);
        }
        messages.push(message);
    }
    if !pending.is_empty() {
        return Err(Error::bad(HISTORY));
    }
    if !expect_assistant {
        return Err(Error::bad(DIALOGUE));
    }
    Ok(messages)
}
