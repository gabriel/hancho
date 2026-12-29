//! The pinned bridge always enables parallel calls in its native auto mode.
//! For stronger choice policies use its JSON grammar on the same generation.
//! Only this explicit format is decoded here. Never interpret assistant prose.
use super::{MAX_CALLS, Signature};
use serde_json::{Value, json};

fn object(key: &str, schema: Value) -> Value {
    json!({"type":"object","properties":{(key):schema},"required":[key],"additionalProperties":false})
}

// Each tool's schema originally has its own document root. Keep references
// such as #/$defs/Location local to it when combining the alternatives.
fn rebase(root: &str, schema: &mut Value) {
    match schema {
        Value::Object(map) => {
            for (key, value) in map {
                if key == "$ref" {
                    if let Some(path) = value.as_str().and_then(|s| s.strip_prefix('#')) {
                        *value = json!(format!("{root}{path}"));
                    }
                } else {
                    rebase(root, value);
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(|v| rebase(root, v)),
        _ => {}
    }
}

pub(super) fn prepare(
    request: &mut Value,
    functions: &[Signature],
    required: bool,
    parallel: bool,
) {
    let mut definitions = json!({});
    let mut choices = Vec::new();
    let count = if parallel {
        "one or more functions"
    } else {
        "exactly one function"
    };
    let mut policy = format!(
        "Request {count} with a JSON object of the form {{\"tool_calls\":[{{\"FUNCTION_NAME\":{{...arguments...}}}}]}}. Use actual function names and arguments. Wait for the client to supply results."
    );
    if !required {
        policy.push_str(" If no call is needed, reply with {\"content\":\"your answer\"}.");
    }
    policy.push_str("\nAvailable functions:\n");
    for f in functions {
        let function = &f.definition["function"];
        policy.push_str(&function.to_string());
        policy.push('\n');
        let root = format!("#/$defs/{}", f.name);
        let mut schema = function["parameters"].clone();
        rebase(&root, &mut schema);
        definitions[&f.name] = schema;
        choices.push(object(&f.name, json!({"$ref":root})));
    }
    let mut array = json!({"type":"array","minItems":1,"items":{"oneOf":choices}});
    if !parallel {
        array["maxItems"] = json!(1);
    }
    let mut grammar = object("tool_calls", array);
    if !required {
        grammar = json!({"oneOf":[grammar, object("content",json!({"type":"string"}))]});
    }
    grammar["$defs"] = definitions;
    request["response_schema"] = grammar;
    request["disable_thinking"] = json!(true);
    let messages = request["messages"].as_array_mut().unwrap();
    if messages[0]["role"] == "system" {
        let system = messages[0]["content"].as_str().unwrap();
        messages[0]["content"] = json!(format!("{system}\n\n{policy}"));
    } else {
        messages.insert(0, json!({"role":"system","content":policy}));
    }
}

/// Restore the parser's canonical shape before common validation. An incomplete
/// private envelope must never leak as text or as an actionable partial batch.
pub(super) fn unpack(response: &mut Value) -> Option<()> {
    if response["tool_calls"]
        .as_array()
        .is_some_and(|v| !v.is_empty())
    {
        return None;
    }
    let raw = response["content"].take();
    if response["truncated"] == true {
        return Some(());
    }
    let value: Value = serde_json::from_str(raw.as_str()?).ok()?;
    if value.as_object()?.len() != 1 {
        return None;
    }
    if let Some(text) = value["content"].as_str() {
        response["content"] = json!(text);
        return Some(());
    }
    let calls = value["tool_calls"].as_array()?;
    if !(1..=MAX_CALLS).contains(&calls.len()) {
        return None;
    }
    let mut normalized = Vec::new();
    for call in calls {
        let map = call.as_object()?;
        if map.len() != 1 {
            return None;
        }
        let (name, args) = map.iter().next()?;
        normalized
            .push(json!({"type":"function","function":{"name":name,"arguments":args.to_string()}}));
    }
    response["tool_calls"] = Value::Array(normalized);
    Some(())
}
