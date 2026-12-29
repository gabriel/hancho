//! The public wire format is deliberately separate from the app's path-capable commands.
use super::{Error, Protocol};
use fritz_gguf::literal_text;
use serde::{Deserialize, Serialize, de::IgnoredAny};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    model: String,
    stream: Option<bool>,
    stream_options: Option<StreamOptions>,
    messages: Option<Vec<Message>>,
    prompt: Option<String>,
    system: Option<String>,
    tools: Option<Vec<IgnoredAny>>,
    max_tokens: Option<i64>,
    max_completion_tokens: Option<i64>,
    options: Option<Options>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Options {
    num_predict: Option<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StreamOptions {
    include_usage: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Message {
    role: Role,
    content: Content,
}

#[derive(Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Role {
    System,
    User,
    Assistant,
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

#[derive(Serialize)]
pub(super) struct Turn {
    role: Role,
    content: String,
}

pub(super) struct Generation {
    pub model: String,
    pub messages: Vec<Turn>,
    pub limit: Option<usize>,
    pub stream: bool,
    pub usage: bool,
}

const TEXT: &str = "Send text only. Use an optional initial system message, then alternating user and assistant messages ending with a user message.";
const FIELDS: &str = "Use a model ID and text only. Tools, images, raw templates, sampling and model lifecycle options are unsupported.";
const LIMIT: &str = "Set one integer output limit from 1 to 32768. Use max_completion_tokens or max_tokens with OpenAI, or options.num_predict with Ollama.";

impl Generation {
    pub fn parse(protocol: Protocol, bytes: &[u8]) -> Result<Self, Error> {
        let input: Input = serde_json::from_slice(bytes).map_err(|_| Error::bad(FIELDS))?;
        if input.tools.is_some_and(|tools| !tools.is_empty()) {
            return Err(Error::bad(FIELDS));
        }
        let openai = protocol == Protocol::OpenAI;
        let stream = input.stream.unwrap_or(!openai);
        if input.stream_options.is_some() && !(openai && stream) {
            return Err(Error::bad(
                "stream_options requires an OpenAI streaming request.",
            ));
        }
        if input.max_tokens.is_some() && input.max_completion_tokens.is_some()
            || !openai && (input.max_tokens.is_some() || input.max_completion_tokens.is_some())
            || openai && input.options.is_some()
        {
            return Err(Error::bad(LIMIT));
        }
        let limit = input
            .max_completion_tokens
            .or(input.max_tokens)
            .or_else(|| input.options.and_then(|o| o.num_predict));
        if limit.is_some_and(|n| !(1..=32_768).contains(&n)) {
            return Err(Error::bad(LIMIT));
        }
        let mut messages = Vec::new();
        if protocol == Protocol::Generate {
            if input.messages.is_some() {
                return Err(Error::bad(
                    "Use prompt and optional system text with /api/generate.",
                ));
            }
            if let Some(system) = input.system.filter(|s| !s.trim().is_empty()) {
                messages.push(Turn {
                    role: Role::System,
                    content: literal_text(&system),
                });
            }
            let prompt = input
                .prompt
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| {
                    Error::bad("Supply a nonempty text prompt. Load models in Hancho.")
                })?;
            messages.push(Turn {
                role: Role::User,
                content: literal_text(&prompt),
            });
        } else {
            if input.system.is_some() || input.prompt.is_some() {
                return Err(Error::bad(TEXT));
            }
            let turns = input.messages.ok_or_else(|| Error::bad(TEXT))?;
            if turns.len() > 1002 {
                return Err(Error::bad(
                    "Send at most 1001 dialogue turns and one system message.",
                ));
            }
            let mut expected = Role::User;
            for message in turns {
                match (&message.role, &expected) {
                    (Role::System, _) if messages.is_empty() => {}
                    (Role::User, Role::User) => expected = Role::Assistant,
                    (Role::Assistant, Role::Assistant) => expected = Role::User,
                    _ => return Err(Error::bad(TEXT)),
                }
                let text = match message.content {
                    Content::Text(text) => text,
                    Content::Parts(parts) if openai && parts.iter().all(|p| p.kind == "text") => {
                        parts.into_iter().map(|p| p.text).collect()
                    }
                    _ => return Err(Error::bad(TEXT)),
                };
                if text.trim().is_empty() {
                    return Err(Error::bad(TEXT));
                }
                messages.push(Turn {
                    role: message.role,
                    content: literal_text(&text),
                });
            }
            if expected != Role::Assistant {
                return Err(Error::bad(TEXT));
            }
        }
        Ok(Self {
            model: input.model,
            messages,
            limit: limit.map(|n| n as usize),
            stream,
            usage: input
                .stream_options
                .and_then(|o| o.include_usage)
                .unwrap_or(false),
        })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Show {
    #[serde(alias = "name")]
    pub model: String,
    #[serde(default)]
    pub verbose: bool,
}
