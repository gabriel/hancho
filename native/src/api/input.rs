//! The public wire format is deliberately separate from the app's path-capable commands.
use super::{
    Error, Protocol,
    messages::{Message, dialogue},
    tools::{Function, Tool, Tools},
};
use fritz_gguf::literal_text;
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    model: String,
    stream: Option<bool>,
    stream_options: Option<StreamOptions>,
    messages: Option<Vec<Message>>,
    prompt: Option<String>,
    system: Option<String>,
    tools: Option<Vec<Tool>>,
    tool_choice: Option<Value>,
    parallel_tool_calls: Option<bool>,
    functions: Option<Vec<Function>>,
    function_call: Option<Value>,
    max_tokens: Option<i64>,
    max_completion_tokens: Option<i64>,
    options: Option<Options>,
    store: Option<bool>,
    n: Option<u32>,
    think: Option<bool>,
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

pub(super) struct Generation {
    pub model: String,
    pub messages: Vec<Value>,
    pub tools: Tools,
    pub output_schema: Option<super::responses::OutputSchema>,
    pub limit: Option<usize>,
    pub stream: bool,
    pub usage: bool,
    pub disable_thinking: bool,
}

const FIELDS: &str = "Use a model ID, text messages and optional function tools. Images, raw templates, custom sampling and model lifecycle options are unsupported.";
const LIMIT: &str = "Set one integer output limit from 1 to 32768. Use max_completion_tokens or max_tokens with OpenAI, or options.num_predict with Ollama.";

impl Generation {
    pub fn parse(protocol: Protocol, bytes: &[u8]) -> Result<Self, Error> {
        let input: Input = serde_json::from_slice(bytes).map_err(|_| Error::bad(FIELDS))?;
        Self::validate(protocol, input)
    }

    pub fn from_responses(chat: Value) -> Result<Self, Error> {
        let input: Input = serde_json::from_value(chat).map_err(|_| Error::bad(FIELDS))?;
        Self::validate(Protocol::OpenAI, input)
    }

    fn validate(protocol: Protocol, input: Input) -> Result<Self, Error> {
        let openai = protocol == Protocol::OpenAI;
        let stream = input.stream.unwrap_or(!openai);
        if input.stream_options.is_some() && !(openai && stream) {
            return Err(Error::bad(
                "stream_options requires an OpenAI streaming request.",
            ));
        }
        if input.n.is_some_and(|n| !openai || n != 1)
            || input.store.is_some_and(|v| !openai || v)
            || input.think.is_some_and(|v| openai || v)
        {
            return Err(Error::bad(
                "Hancho supports one unstored reply and optional think: false for Ollama.",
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
        let tools = Tools::parse(
            protocol,
            input.tools,
            input.tool_choice,
            input.parallel_tool_calls,
            input.functions,
            input.function_call,
        )?;
        let messages = if protocol == Protocol::Generate {
            if input.messages.is_some() {
                return Err(Error::bad(
                    "Use prompt and optional system text with /api/generate.",
                ));
            }
            let mut messages = Vec::new();
            if let Some(system) = input.system.filter(|s| !s.trim().is_empty()) {
                messages.push(json!({"role":"system","content":literal_text(&system)}));
            }
            let prompt = input
                .prompt
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| {
                    Error::bad("Supply a nonempty text prompt. Load models in Hancho.")
                })?;
            messages.push(json!({"role":"user","content":literal_text(&prompt)}));
            messages
        } else {
            if input.system.is_some() || input.prompt.is_some() {
                return Err(Error::bad(FIELDS));
            }
            dialogue(protocol, input.messages.ok_or_else(|| Error::bad(FIELDS))?)?
        };
        Ok(Self {
            model: input.model,
            messages,
            tools,
            output_schema: None,
            limit: limit.map(|n| n as usize),
            stream,
            usage: input
                .stream_options
                .and_then(|o| o.include_usage)
                .unwrap_or(false),
            disable_thinking: input.think == Some(false),
        })
    }

    pub fn needs_tools(&self) -> bool {
        self.tools.enabled() || self.messages.iter().any(|m| m["role"] == "tool")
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
