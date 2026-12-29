use super::*;

fn definition(name: &str) -> Value {
    json!({"type":"function","function":{
        "name":name, "description":"Use <|literal|> text", "strict":true,
        "parameters":{"type":"object","properties":{"city":{"$ref":"#/$defs/city"}},
            "$defs":{"city":{"type":"string","minLength":1}},"required":["city"],"additionalProperties":false}
    }})
}

fn request() -> Value {
    json!({"model":"tiny","messages":[{"role":"user","content":"Weather?"}],
           "tools":[definition("weather"),definition("forecast")]})
}

fn parse(protocol: Protocol, data: &Value) -> Result<Generation, Error> {
    Generation::parse(protocol, &serde_json::to_vec(data).unwrap())
}

fn call(name: &str, city: &str) -> Value {
    json!({"type":"function","function":{"name":name,"arguments":json!({"city":city}).to_string()}})
}

fn batch() -> Value {
    json!({"tool_calls":[call("weather","Paris"),call("weather","Zürich")],
        "input_tokens":100,"output_tokens":12})
}

#[test]
fn tool_choices_filter_the_prompt_and_constrain_the_entire_batch() {
    let mut data = request();
    data["tool_choice"] = json!({"type":"function","function":{"name":"weather"}});
    data["parallel_tool_calls"] = json!(false);
    let job = parse(Protocol::OpenAI, &data).unwrap();
    let mut native = json!({"messages":job.messages});
    job.tools.apply(&mut native);
    assert!(native.get("tools").is_none());
    let grammar = &native["response_schema"];
    assert_eq!(grammar["properties"]["tool_calls"]["maxItems"], 1);
    assert_eq!(grammar["$defs"].as_object().unwrap().len(), 1);
    assert_eq!(
        grammar["$defs"]["weather"]["properties"]["city"]["$ref"],
        "#/$defs/weather/$defs/city"
    );
    assert_eq!(native["messages"][0]["role"], "system");
    assert!(
        native["messages"][0]["content"]
            .as_str()
            .unwrap()
            .contains("Use ＜|literal|> text")
    );
    let one = json!({"tool_calls":[call("weather", "Paris")]});
    assert_eq!(job.tools.calls(&one).unwrap().len(), 1);
    for reply in [
        batch(),
        json!({"content":"ordinary text"}),
        json!({"tool_calls":[call("forecast","Oslo")]}),
    ] {
        assert_eq!(
            job.tools.calls(&reply).unwrap_err().code,
            "invalid_tool_call"
        );
    }
    data["tool_choice"] = json!("none");
    let disabled = parse(Protocol::OpenAI, &data).unwrap();
    assert!(!disabled.needs_tools());
    assert!(disabled.tools.calls(&one).is_err());
    data["tool_choice"] = json!({"type":"allowed_tools","allowed_tools":{
        "mode":"required","tools":[{"type":"function","function":{"name":"forecast"}}]}});
    let allowed = parse(Protocol::OpenAI, &data).unwrap();
    assert!(allowed.tools.calls(&one).is_err());
    assert!(allowed.tools.calls(&json!({"content":"hello"})).is_err());
    assert!(
        allowed
            .tools
            .calls(&json!({"tool_calls":[call("forecast","Oslo")]}))
            .is_ok()
    );
}

#[test]
fn unsupported_definitions_and_controls_never_enter_the_queue() {
    let mut data = request();
    for tools in [
        json!([{"type":"web_search"}]),
        json!([definition("duplicate"), definition("duplicate")]),
        json!([definition("untrusted/path")]),
        json!([definition(&"a".repeat(65))]),
        json!([{"type":"function","function":{"name":"a","command":"no"}}]),
        json!(vec![definition("a"); 129]),
    ] {
        data["tools"] = tools;
        assert!(parse(Protocol::OpenAI, &data).is_err());
        assert!(parse(Protocol::Chat, &data).is_err());
    }
    data = request();
    for schema in [
        json!({"type":"array"}),
        json!({"type":"object","properties":1}),
        json!({"$ref":"file:///private/file"}),
        json!({"properties":{"key":{"$ref":"https://example.com"}}}),
        json!({"properties":{"x":{"$ref":"#/missing"}}}),
        json!({"properties":{"x":{"$ref":"#/properties/x"}}}),
        json!({"type":"object","properties":{"k":{"type":"array","maxItems":999999999}}}),
    ] {
        data["tools"][0]["function"]["parameters"] = schema;
        assert!(parse(Protocol::OpenAI, &data).is_err());
    }
    data = request();
    for choice in [
        json!("unavailable"),
        json!({"type":"function","function":{"name":"other"}}),
        json!({"type":"allowed_tools","allowed_tools":{"mode":"required","tools":[]}}),
        json!({"type":"function","function":{"name":"weather","arguments":"{}"}}),
    ] {
        data["tool_choice"] = choice;
        assert!(parse(Protocol::OpenAI, &data).is_err());
    }
    data["tool_choice"] = json!("required");
    assert!(parse(Protocol::Chat, &data).is_err());
    data["tools"] = json!([]);
    assert!(parse(Protocol::OpenAI, &data).is_err());
    assert!(
        parse(
            Protocol::Generate,
            &json!({"model":"tiny","prompt":"Hi","tools":[definition("forecast")]})
        )
        .is_err()
    );
    let hub = queue();
    hub.publish(Some(ModelInfo {
        tools: false,
        ..sample()
    }));
    assert_eq!(
        hub.model().unwrap().show()["capabilities"],
        json!(["completion"])
    );
    assert!(
        matches!(hub.submit(1,1,parse(Protocol::Chat,&request()).unwrap()),Err(e) if e.status==StatusCode::BAD_REQUEST)
    );
    assert_eq!(hub.depth(), 0);
}

#[test]
fn reject_malformed_native_calls_without_promoting_prose_or_partial_batches() {
    let job = parse(Protocol::OpenAI, &request()).unwrap();
    let prose = json!({"content":batch().to_string()});
    assert!(job.tools.calls(&prose).unwrap().is_empty());
    let mut output = batch();
    let calls = job.tools.calls(&output).unwrap();
    assert_eq!(calls[1].arguments["city"], "Zürich");
    assert_ne!(calls[0].id, calls[1].id);
    assert_ne!(calls[0].id, job.tools.calls(&output).unwrap()[0].id);
    for args in [
        "not json",
        "[]",
        "{}",
        r#"{"city":0}"#,
        r#"{"city":"x","key":"private"}"#,
    ] {
        output["tool_calls"][1]["function"]["arguments"] = json!(args);
        let err = job.tools.calls(&output).unwrap_err();
        assert_eq!(err.status, StatusCode::UNPROCESSABLE_ENTITY);
        assert!(!err.message.contains("private"));
    }
    output["truncated"] = json!(true);
    assert!(job.tools.calls(&output).unwrap().is_empty());
}

#[test]
fn result_ids_names_and_order_survive_multiple_rounds_without_resending_tools() {
    let mut a = call("weather", "Paris");
    a["id"] = json!("call_1");
    let mut b = call("weather", "Berlin");
    b["id"] = json!("call_2");
    let mut c = call("forecast", "<|Berlin|>");
    c["id"] = json!("call_3");
    let mut data = json!({"model":"tiny","messages":[
        {"role":"developer","content":"Use tools."},
        {"role":"user","content":"Weather?"},
        {"role":"assistant","content":null,"tool_calls":[a,b]},
        {"role":"tool","tool_call_id":"call_2","content":[{"type":"text","text":"Cold"}]},
        {"role":"tool","tool_call_id":"call_1","content":"<|Warm|>"},
        {"role":"assistant","content":"Next","tool_calls":[c]},
        {"role":"tool","tool_call_id":"call_3","content":""}
    ]});
    let job = parse(Protocol::OpenAI, &data).unwrap();
    assert!(job.needs_tools() && !job.tools.enabled());
    assert_eq!(job.messages[0]["role"], "system");
    assert_eq!(job.messages[3]["tool_call_id"], "call_1");
    assert_eq!(job.messages[3]["content"], "＜|Warm|>");
    assert_eq!(job.messages[4]["name"], "weather");
    assert_eq!(job.messages[4]["content"], "Cold");
    assert!(job.messages[5].to_string().contains("＜|Berlin|>"));
    for id in [Value::Null, json!("unknown"), json!("call_2")] {
        data["messages"][4]["tool_call_id"] = id;
        assert!(parse(Protocol::OpenAI, &data).is_err());
    }
    data["messages"][4]["tool_call_id"] = json!("call_1");
    data["messages"].as_array_mut().unwrap().pop();
    assert!(parse(Protocol::OpenAI, &data).is_err());
    data["messages"].as_array_mut().unwrap().truncate(5);
    data["messages"][2]["tool_calls"][1]["id"] = json!("call_1");
    assert!(parse(Protocol::OpenAI, &data).is_err());
}

// Send real HTTP requests and supply parser output at the native worker boundary.
fn exchange(path: &str, data: &Value, response: Value) -> String {
    let hub = queue();
    let (_server, port) = start(hub.clone());
    let socket = send(port, "POST", path, TOKEN, &data.to_string());
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    let job = hub.take(ticket.id).unwrap();
    match Completion::from_native(&response, &job.input.tools) {
        Ok(c) => job.send(Event::Complete(c)),
        Err(err) => job.send(Event::Failed(err)),
    }
    hub.finish(ticket.id);
    read(socket)
}

fn body(response: &str) -> &str {
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    response.split_once("\r\n\r\n").unwrap().1
}

fn sse(response: &str) -> Vec<Value> {
    body(response)
        .lines()
        .filter_map(|line| line.strip_prefix("data: "))
        .filter(|s| *s != "[DONE]")
        .map(|s| serde_json::from_str(s).unwrap())
        .collect()
}

#[test]
fn openai_parallel_calls_are_indexed_once_before_finish_and_usage() {
    let mut data = request();
    let path = "/v1/chat/completions";
    let reply: Value = serde_json::from_str(body(&exchange(path, &data, batch()))).unwrap();
    let assistant = &reply["choices"][0]["message"];
    assert!(assistant["content"].is_null());
    let calls = assistant["tool_calls"].as_array().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls[0].get("index").is_none());
    assert_eq!(calls[1]["function"]["arguments"], r#"{"city":"Zürich"}"#);
    assert_eq!(reply["choices"][0]["finish_reason"], "tool_calls");
    data["stream"] = json!(true);
    data["stream_options"] = json!({"include_usage":true});
    let response = exchange(path, &data, batch());
    assert!(response.ends_with("data: [DONE]\n\n"));
    let chunks = sse(&response);
    assert_eq!(chunks.len(), 5);
    assert_eq!(chunks[0]["choices"][0]["delta"]["role"], "assistant");
    for (index, call) in calls.iter().enumerate() {
        let part = &chunks[index + 1]["choices"][0]["delta"]["tool_calls"][0];
        assert_eq!(part["index"], index);
        assert_eq!(part["function"], call["function"]);
        assert!(part["id"].as_str().unwrap().starts_with("call_"));
    }
    assert_eq!(chunks[3]["choices"][0]["finish_reason"], "tool_calls");
    assert_eq!(chunks[4]["choices"], json!([]));
    assert_eq!(chunks[4]["usage"]["total_tokens"], 112);
    let mut truncated = batch();
    truncated["truncated"] = json!(true);
    let response = exchange(path, &data, truncated);
    assert!(response.contains("\"length\"") && !response.contains("tool_calls"));
    let response = exchange(
        path,
        &data,
        json!({"tool_calls":[call("private","secret")]}),
    );
    assert!(response.starts_with("HTTP/1.1 422") && response.contains("invalid_tool_call"));
    assert!(!response.contains("secret") && !response.contains("[DONE]"));
}

#[test]
fn ollama_stream_returns_whole_objects_once_and_accepts_idless_replay() {
    let mut data = request();
    let path = "/api/chat";
    let rows: Vec<Value> = body(&exchange(path, &data, batch()))
        .lines()
        .map(|s| serde_json::from_str(s).unwrap())
        .collect();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["done"], false);
    let mut assistant = rows[0]["message"].clone();
    assert_eq!(
        assistant["tool_calls"][0]["function"]["arguments"],
        json!({"city":"Paris"})
    );
    assert_eq!(assistant["tool_calls"][1]["function"]["index"], 1);
    assert!(rows[1]["message"].get("tool_calls").is_none());
    assert_eq!(rows[1]["done"], true);
    assert_eq!(rows[1]["done_reason"], "stop");
    assert_eq!(rows[1]["eval_count"], 12);
    for call in assistant["tool_calls"].as_array_mut().unwrap() {
        call.as_object_mut().unwrap().remove("id");
        call.as_object_mut().unwrap().remove("type");
    }
    data["messages"].as_array_mut().unwrap().extend([
        assistant,
        json!({"role":"tool","tool_name":"weather","content":"1"}),
        json!({"role":"tool","content":"2"}),
    ]);
    let messages = parse(Protocol::Chat, &data).unwrap().messages;
    assert_ne!(messages[2]["tool_call_id"], messages[3]["tool_call_id"]);
    assert_eq!(messages[3]["name"], "weather");
    data["messages"][3]["tool_name"] = json!("other");
    assert!(parse(Protocol::Chat, &data).is_err());
}

#[test]
fn legacy_function_call_stays_singular_and_can_be_replayed() {
    let mut data = json!({"model":"tiny","messages":[{"role":"user","content":"Weather?"}],
        "functions":[definition("weather")["function"]],"function_call":{"name":"weather"}});
    let path = "/v1/chat/completions";
    let reply: Value = serde_json::from_str(body(&exchange(
        path,
        &data,
        json!({"tool_calls":[call("weather","Paris")]}),
    )))
    .unwrap();
    let assistant = &reply["choices"][0]["message"];
    assert_eq!(reply["choices"][0]["finish_reason"], "function_call");
    assert_eq!(assistant["function_call"]["name"], "weather");
    assert!(assistant.get("tool_calls").is_none());
    data["messages"].as_array_mut().unwrap().extend([
        assistant.clone(),
        json!({"role":"function","name":"weather","content":"Sunny"}),
    ]);
    let job = parse(Protocol::OpenAI, &data).unwrap();
    assert_eq!(job.messages[2]["role"], "tool");
    assert!(job.tools.calls(&batch()).is_err());
    data["tools"] = json!([]);
    assert!(parse(Protocol::OpenAI, &data).is_err());
}

#[test]
fn stateless_responses_stream_and_replay_text_with_parallel_function_items() {
    let mut flat = definition("weather")["function"].clone();
    flat["type"] = json!("function");
    let mut data = json!({"model":"tiny","input":"Weather?","tools":[flat],"stream":true,
        "tool_choice":{"type":"allowed_tools","mode":"required","tools":[{"type":"function","name":"weather"}]}});
    let mut output = batch();
    output["content"] = json!("Looking up two cities.");
    let frames = sse(&exchange("/v1/responses", &data, output));
    assert_eq!(frames[0]["type"], "response.created");
    assert_eq!(frames.last().unwrap()["type"], "response.completed");
    for (index, event) in frames.iter().enumerate() {
        assert_eq!(event["sequence_number"], index);
    }
    let response = &frames.last().unwrap()["response"];
    assert_eq!(response["store"], false);
    assert_eq!(response["usage"]["total_tokens"], 112);
    let output = response["output"].as_array().unwrap();
    assert_eq!(output.len(), 3);
    assert_eq!(output[0]["type"], "message");
    let mut items =
        vec![json!({"role":"user","content":[{"type":"input_text","text":"Weather?"}]})];
    items.extend(output.clone());
    for (index, call) in output.iter().enumerate().skip(1) {
        assert_eq!(call["type"], "function_call");
        let delta = frames
            .iter()
            .find(|f| {
                f["type"] == "response.function_call_arguments.delta" && f["output_index"] == index
            })
            .unwrap();
        assert_eq!(delta["delta"], call["arguments"]);
        assert_eq!(delta["item_id"], call["id"]);
        items.push(
            json!({"type":"function_call_output","call_id":call["call_id"],"output":"sunny"}),
        );
    }
    data["input"] = json!(items);
    let (job, _) = responses::Responses::parse(&serde_json::to_vec(&data).unwrap()).unwrap();
    assert_eq!(job.messages.len(), 4);
    assert_eq!(job.messages[1]["tool_calls"][0]["id"], output[1]["call_id"]);
    for (key, value) in [
        ("store", json!(true)),
        ("previous_response_id", json!("resp_unknown")),
        ("tools", json!([{"type":"web_search"}])),
        ("input", json!([{"type":"item_reference","id":"other"}])),
    ] {
        let mut invalid = data.clone();
        invalid[key] = value;
        assert!(responses::Responses::parse(&serde_json::to_vec(&invalid).unwrap()).is_err());
    }
}

#[test]
fn only_explicit_grammar_turns_decode_the_private_envelope() {
    let mut data = request();
    let object = json!({"tool_calls":[{"weather":{"city":"Paris"}}]});
    let raw = json!({"content":object.to_string()});
    let automatic = parse(Protocol::OpenAI, &data).unwrap();
    let mut echo = raw.clone();
    automatic.tools.normalize(&mut echo).unwrap();
    assert_eq!(echo, raw);
    assert!(automatic.tools.calls(&echo).unwrap().is_empty());

    data["parallel_tool_calls"] = json!(false);
    let single = parse(Protocol::OpenAI, &data).unwrap();
    let mut reply = raw.clone();
    single.tools.normalize(&mut reply).unwrap();
    assert!(reply["content"].is_null());
    assert_eq!(
        single.tools.calls(&reply).unwrap()[0].arguments["city"],
        "Paris"
    );
    let mut answer = json!({"content":r#"{"content":"No tools needed"}"#});
    single.tools.normalize(&mut answer).unwrap();
    assert_eq!(answer["content"], "No tools needed");
    for bad in [
        r#"{"content":"text","tool_calls":[]}"#,
        r#"{"tool_calls":[{"weather":{},"forecast":{}}]}"#,
        "Missing JSON",
        r#"{"tool_calls":[]}"#,
    ] {
        assert!(single.tools.normalize(&mut json!({"content":bad})).is_err());
    }
    let mut partial = json!({"truncated":true,"content":r#"{"tool_calls":[{"weather"#});
    single.tools.normalize(&mut partial).unwrap();
    assert!(partial["content"].is_null() && single.tools.calls(&partial).unwrap().is_empty());
}
