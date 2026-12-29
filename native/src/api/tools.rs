//! A request-local list of function signatures, never a registry of implementations.
mod constrained;
use super::{Error, Protocol};
use fritz_gguf::literal_text;
use hyper::StatusCode;
use jsonschema::{Draft, PatternOptions, Validator};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashSet;

pub(super) const MAX_CALLS: usize = 128;
const DEFINITION: &str = "Send up to 128 distinct function tools with names of 1–64 letters, digits, underscores or hyphens.";
const SCHEMA: &str = "Use a bounded object JSON Schema. Only local references are supported.";
const CHOICE: &str = "Choose auto, none, required or a function from the supplied tools.";

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Kind {
    Function,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Tool {
    #[serde(rename = "type")]
    _kind: Kind,
    function: Function,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Function {
    name: String,
    description: Option<String>,
    parameters: Option<Value>,
    strict: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Name {
    name: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NamedTool {
    #[serde(rename = "type")]
    _kind: Kind,
    function: Name,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Selection {
    Function { function: Name },
    AllowedTools { allowed_tools: Allowed },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Allowed {
    mode: String,
    tools: Vec<NamedTool>,
}

struct Signature {
    name: String,
    definition: Value,
    validator: Validator,
}

pub(super) struct Tools {
    functions: Vec<Signature>,
    required: bool,
    parallel: bool,
    pub legacy: bool,
}

#[derive(Debug)]
pub(super) struct Call {
    pub id: String,
    pub name: String,
    pub arguments: Value,
}

pub(super) fn valid_name(name: &str) -> bool {
    (1..=64).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

// Check before either the native grammar builder or the offline validator runs.
// A local schema must not be a way to request file/network access or a huge grammar.
fn bounded(root: &Value, value: &Value, depth: usize, budget: &mut usize) -> bool {
    if depth > 32 || *budget == 0 {
        return false;
    }
    *budget -= 1;
    match value {
        Value::Object(map) => map.iter().all(|(key, child)| {
            let allowed = match key.as_str() {
                // Charge referenced nodes as if inlined. This also rejects
                // recursive schemas before either validator traverses them.
                "$ref" => child
                    .as_str()
                    .and_then(|s| s.strip_prefix('#'))
                    .filter(|path| path.starts_with('/'))
                    .and_then(|path| root.pointer(path))
                    .is_some_and(|target| bounded(root, target, depth + 1, budget)),
                "$id" | "$dynamicRef" | "$recursiveRef" => false,
                "maxLength" | "minLength" | "maxItems" | "minItems" => {
                    child.as_u64().is_none_or(|v| v <= 32_768)
                }
                _ => true,
            };
            allowed && !key.contains("<|") && bounded(root, child, depth + 1, budget)
        }),
        Value::Array(items) => items.iter().all(|v| bounded(root, v, depth + 1, budget)),
        Value::String(s) => !s.contains("<|"),
        _ => true,
    }
}

pub(super) fn object_validator(schema: &Value, budget: &mut usize) -> Result<Validator, Error> {
    if !schema.is_object()
        || schema.get("type").is_some_and(|t| t != "object")
        || !bounded(schema, schema, 0, budget)
    {
        return Err(Error::bad(SCHEMA));
    }
    jsonschema::options()
        .with_draft(Draft::Draft202012)
        .with_pattern_options(
            PatternOptions::regex()
                .size_limit(262_144)
                .dfa_size_limit(262_144),
        )
        .build(schema)
        .map_err(|_| Error::bad(SCHEMA))
}

impl Function {
    fn compile(self, budget: &mut usize) -> Result<Signature, Error> {
        let mut schema = self.parameters.unwrap_or_else(|| json!({}));
        if schema == json!({}) {
            schema = json!({"type":"object","properties":{},"additionalProperties":false});
        }
        let validator = object_validator(&schema, budget)?;
        // Check all published argument objects, including strict requests. The
        // native template consumes only these three function fields.
        let mut function = json!({
            "name":self.name,
            "description":literal_text(&self.description.unwrap_or_default()),
            "parameters":schema
        });
        if let Some(strict) = self.strict {
            function["strict"] = json!(strict);
        }
        Ok(Signature {
            name: self.name,
            definition: json!({"type":"function","function":function}),
            validator,
        })
    }
}

impl Tools {
    pub fn parse(
        protocol: Protocol,
        tools: Option<Vec<Tool>>,
        choice: Option<Value>,
        parallel: Option<bool>,
        functions: Option<Vec<Function>>,
        function_call: Option<Value>,
    ) -> Result<Self, Error> {
        let legacy = functions.is_some() || function_call.is_some();
        if protocol != Protocol::OpenAI && (legacy || choice.is_some() || parallel.is_some())
            || legacy && (tools.is_some() || choice.is_some() || parallel.is_some())
            || protocol == Protocol::Generate && tools.is_some()
        {
            return Err(Error::bad(
                "Use tools with chat. Use tool_choice and parallel_tool_calls only with OpenAI tools. Do not mix functions and tools.",
            ));
        }
        let mut definitions = if legacy {
            functions.unwrap_or_default()
        } else {
            tools
                .unwrap_or_default()
                .into_iter()
                .map(|tool| tool.function)
                .collect()
        };
        let mut names = HashSet::new();
        if definitions.len() > MAX_CALLS
            || definitions
                .iter()
                .any(|f| !valid_name(&f.name) || !names.insert(&f.name))
        {
            return Err(Error::bad(DEFINITION));
        }
        let mut required = false;
        match choice.or(function_call) {
            None => {}
            Some(v) if v == "auto" => {}
            Some(v) if v == "none" => definitions.clear(),
            Some(v) if v == "required" && !legacy => required = true,
            Some(v) => {
                let invalid = |_| Error::bad(CHOICE);
                let selection = if legacy {
                    Selection::Function {
                        function: serde_json::from_value(v).map_err(invalid)?,
                    }
                } else {
                    serde_json::from_value(v).map_err(invalid)?
                };
                let allowed = match selection {
                    Selection::Function { function } => {
                        required = true;
                        vec![function.name]
                    }
                    Selection::AllowedTools { allowed_tools } => {
                        required = match allowed_tools.mode.as_str() {
                            "auto" => false,
                            "required" => true,
                            _ => return Err(Error::bad(CHOICE)),
                        };
                        allowed_tools
                            .tools
                            .into_iter()
                            .map(|t| t.function.name)
                            .collect()
                    }
                };
                if allowed.is_empty() || allowed.len() > definitions.len() {
                    return Err(Error::bad(CHOICE));
                }
                definitions.retain(|f| allowed.contains(&f.name));
                if definitions.len() != allowed.len() {
                    return Err(Error::bad(CHOICE));
                }
            }
        }
        if required && definitions.is_empty() {
            return Err(Error::bad(CHOICE));
        }
        let mut budget = 8192;
        Ok(Self {
            functions: definitions
                .into_iter()
                .map(|f| f.compile(&mut budget))
                .collect::<Result<_, _>>()?,
            required,
            parallel: !legacy && parallel.unwrap_or(true),
            legacy,
        })
    }

    pub fn enabled(&self) -> bool {
        !self.functions.is_empty()
    }

    pub fn constrained(&self) -> bool {
        self.enabled() && (self.required || !self.parallel)
    }

    pub fn apply(&self, request: &mut Value) {
        if self.constrained() {
            constrained::prepare(request, &self.functions, self.required, self.parallel);
        } else if self.enabled() {
            request["tools"] = Value::Array(
                self.functions
                    .iter()
                    .map(|f| f.definition.clone())
                    .collect(),
            );
        }
    }

    pub fn normalize(&self, response: &mut Value) -> Result<(), Error> {
        if self.constrained() {
            constrained::unpack(response).ok_or_else(invalid)?;
        }
        Ok(())
    }

    pub fn calls(&self, response: &Value) -> Result<Vec<Call>, Error> {
        // The parser may have seen a complete first call before a later one
        // was cut off. Do not return any part of a length-limited batch.
        if response["truncated"] == true {
            return Ok(Vec::new());
        }
        let calls = match &response["tool_calls"] {
            Value::Null => &[][..],
            Value::Array(calls) => calls,
            _ => return Err(invalid()),
        };
        if self.required && calls.is_empty()
            || !self.parallel && calls.len() > 1
            || calls.len() > MAX_CALLS
        {
            return Err(invalid());
        }
        calls
            .iter()
            .map(|call| {
                if call["type"] != "function" {
                    return Err(invalid());
                }
                let function = &call["function"];
                let signature = self
                    .functions
                    .iter()
                    .find(|f| function["name"] == f.name)
                    .ok_or_else(invalid)?;
                let arguments: Value =
                    serde_json::from_str(function["arguments"].as_str().ok_or_else(invalid)?)
                        .map_err(|_| invalid())?;
                if !arguments.is_object() || !signature.validator.is_valid(&arguments) {
                    return Err(invalid());
                }
                let mut nonce = [0; 12];
                getrandom::fill(&mut nonce).map_err(|_| invalid())?;
                Ok(Call {
                    id: format!("call_{}", hex::encode(nonce)),
                    name: signature.name.clone(),
                    arguments,
                })
            })
            .collect()
    }
}

fn invalid() -> Error {
    Error::new(
        StatusCode::UNPROCESSABLE_ENTITY,
        "invalid_tool_call",
        "The model did not return a valid call for the requested tools and tool choice.",
    )
}
