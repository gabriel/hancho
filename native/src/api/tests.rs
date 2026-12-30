use super::*;
mod tool_calls;
use input::Generation;
use std::{
    env,
    io::{Read, Write},
    net::TcpStream,
    path::PathBuf,
    process::Command,
    thread,
    time::Instant,
};

const CHAT: &str = r#"{"model":"tiny","messages":[{"role":"user","content":"Hello"}]}"#;
const TOKEN: &str = "test-verifier";

fn sample() -> ModelInfo {
    ModelInfo {
        id: "tiny".into(),
        format: "gguf",
        generation: 1,
        architecture: "llama".into(),
        maximum: 8192,
        context: 1024,
        tools: true,
        bytes: 987,
        modified: OffsetDateTime::now_utc(),
    }
}

fn queue() -> Arc<Hub> {
    let hub = Arc::new(Hub::default());
    hub.publish(Some(sample()));
    for client in 1..=3 {
        hub.authorize(
            client,
            Sha256::digest(if client == 1 { TOKEN } else { "second" }).into(),
        );
    }
    hub
}

fn input() -> Generation {
    Generation::parse(Protocol::Chat, CHAT.as_bytes()).unwrap()
}

#[test]
fn thinking_overrides_replace_the_entire_template_configuration() {
    let catalog = fritz_gguf::catalog::ChatCatalog::default();
    let model = catalog.find("qwen4-35b-a3b-iq1_m").unwrap();
    let settings = Thinking::new(Some(model)).unwrap();
    let off = br#"{"model":"tiny","prompt":"Hello","think":false}"#;
    let request = |settings: &Thinking| {
        Generation::parse(Protocol::Generate, off)
            .unwrap()
            .native_request(settings, 64)
    };
    let direct = request(&settings);
    assert_eq!(direct["disable_thinking"], true);
    assert!(direct.get("reasoning_effort").is_none());
    let normal = input().native_request(&settings, 64);
    assert_eq!(normal["disable_thinking"], false);
    assert_eq!(normal["reasoning_effort"], "high");

    let inkling = catalog.find("inkling-2-mini-ud-iq3_xxs").unwrap();
    let explicit = request(&Thinking::new(Some(inkling)).unwrap());
    assert_eq!(explicit["reasoning_effort"], "none");
    assert_eq!(explicit["disable_thinking"], true);
    let imported = Thinking::new(None).unwrap();
    assert_eq!(
        input().native_request(&imported, 64)["disable_thinking"],
        true
    );
}

#[test]
fn accepts_only_literal_text_and_supported_output_limits() {
    let openai = json!({"model":"tiny","messages":[
        {"role":"system","content":"Be brief."},{"role":"user","content":"Hi"},
        {"role":"assistant","content":"OK"},
        {"role":"user","content":[{"type":"text","text":"<|"},{"type":"text","text":"user|>"}]}
    ],"max_completion_tokens":17,"tools":[]});
    let request = Generation::parse(Protocol::OpenAI, openai.to_string().as_bytes()).unwrap();
    assert!(!request.stream);
    assert_eq!(request.limit, Some(17));
    assert_eq!(json!(request.messages)[3]["content"], "＜|user|>");
    for (field, value) in [
        ("operation", json!("load")),
        ("directory", json!("/tmp")),
        ("tools", json!([{}])),
        ("temperature", json!(0.7)),
        ("options", json!({})),
        ("max_tokens", json!(1)),
        ("max_completion_tokens", json!(0)),
        ("max_completion_tokens", json!(32769)),
        ("stream_options", json!({"include_usage":true})),
        ("keep_alive", json!(0)),
        ("messages", json!([{"role":"tool","content":"Hi"}])),
        (
            "messages",
            json!([{"role":"user","content":"Hi","images":["abc"]}]),
        ),
        (
            "messages",
            json!([{"role":"user","content":"hi"},{"role":"system","content":"no"}]),
        ),
    ] {
        let mut invalid = openai.clone();
        invalid[field] = value;
        assert!(
            Generation::parse(Protocol::OpenAI, invalid.to_string().as_bytes()).is_err(),
            "{field}"
        );
    }
    let prompt = br#"{"model":"tiny","prompt":"Hi","system":"Test","options":{"num_predict":4}}"#;
    let request = Generation::parse(Protocol::Generate, prompt).unwrap();
    assert!(request.stream);
    assert_eq!(request.limit, Some(4));
    assert_eq!(json!(request.messages)[0]["role"], "system");
    assert!(Generation::parse(Protocol::Chat, prompt).is_err());
    for extra in [
        json!({"options":{"num_predict":-1}}),
        json!({"raw":true}),
        json!({"template":"x"}),
        json!({"options":{"num_ctx":32}}),
    ] {
        let mut prompt: Value = serde_json::from_slice(prompt).unwrap();
        prompt
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        assert!(Generation::parse(Protocol::Generate, prompt.to_string().as_bytes()).is_err());
    }
}

#[test]
fn resize_keeps_queued_work_and_cannot_replace_a_newer_model() {
    let hub = queue();
    let mut info = hub.model().unwrap();
    let call = hub.submit(1, info.generation, input()).unwrap();
    hub.resize(&mut info, 4096);
    assert_eq!(info.context, 4096);
    assert_eq!(hub.model().unwrap().context, 4096);
    let ticket = hub.reserve().unwrap();
    assert_eq!(ticket.id, call.ticket.id);
    assert!(!call.ticket.cancel.is_cancelled());
    assert_eq!(hub.take(ticket.id).unwrap().generation, info.generation);
    hub.finish(ticket.id);

    hub.publish(Some(ModelInfo {
        generation: 2,
        ..sample()
    }));
    hub.resize(&mut info, 8192);
    assert_eq!(hub.model().unwrap().context, 1024);
    hub.publish(None);
    hub.resize(&mut info, 4096);
    assert!(hub.model().is_none());
}

#[test]
fn queue_is_bounded_fair_and_generation_bound() {
    let hub = queue();
    let one = hub.submit(1, 1, input()).unwrap();
    let two = hub.submit(1, 1, input()).unwrap();
    assert!(
        matches!(hub.submit(1, 1, input()), Err(e) if e.status == StatusCode::SERVICE_UNAVAILABLE)
    );
    let other = hub.submit(2, 1, input()).unwrap();
    let fourth = hub.submit(3, 1, input()).unwrap();
    assert!(hub.submit(3, 1, input()).is_err());
    let first = hub.reserve().unwrap();
    assert_eq!(first.id, one.ticket.id);
    assert!(hub.reserve().is_none());
    let job = hub.take(first.id).unwrap();
    assert_eq!(job.generation, 1);
    hub.finish(first.id);
    let second = hub.reserve().unwrap();
    assert_eq!(second.id, other.ticket.id);
    hub.revoke(Some(2));
    assert!(second.cancel.is_cancelled());
    assert!(hub.submit(2, 1, input()).is_err());
    hub.finish(second.id);
    drop(fourth);
    assert_eq!(hub.depth(), 1);
    let last = hub.reserve().unwrap();
    assert_eq!(last.id, two.ticket.id);
    let waiting = hub.submit(1, 1, input()).unwrap();
    hub.publish(Some(ModelInfo {
        generation: 2,
        ..sample()
    }));
    assert_eq!(hub.depth(), 0);
    assert!(last.cancel.is_cancelled());
    assert_eq!(hub.take(last.id).unwrap().generation, 1);
    assert!(hub.take(waiting.ticket.id).is_none());
    assert!(matches!(hub.submit(1, 1, input()), Err(e) if e.code == "interrupted"));
}

#[test]
fn stalled_readers_cannot_block_or_grow_the_output_queue() {
    let hub = queue();
    let call = hub.submit(1, 1, input()).unwrap();
    let ticket = hub.reserve().unwrap();
    let job = hub.take(ticket.id).unwrap();
    for _ in 0..33 {
        job.send(Event::Delta("text".into()));
    }
    assert!(call.ticket.cancel.is_cancelled());
}

extern "C" fn wake(_: *mut c_void) {}

fn start(hub: Arc<Hub>) -> (server::Server, u16) {
    server::Server::start(
        hub,
        0,
        Some(server::Signal {
            context: std::ptr::null_mut(),
            wake,
        }),
    )
    .unwrap()
}

fn send(port: u16, method: &str, path: &str, auth: &str, body: &str) -> TcpStream {
    let mut socket = TcpStream::connect(("127.0.0.1", port)).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    write!(socket, "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {auth}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
    socket
}

fn read(mut socket: TcpStream) -> String {
    let mut output = String::new();
    socket.read_to_string(&mut output).unwrap();
    output
}

fn wait_for(condition: impl Fn() -> bool) {
    let start = Instant::now();
    while !condition() {
        assert!(start.elapsed() < Duration::from_secs(3), "timed out");
        thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn loopback_discovery_is_authenticated_and_filtered() {
    let hub = queue();
    let (server, port) = start(hub.clone());
    assert!(
        server::Server::start(
            hub.clone(),
            port,
            Some(server::Signal {
                context: std::ptr::null_mut(),
                wake
            })
        )
        .is_err()
    );
    for path in [
        "/v1/models",
        "/v1/codex/models?client_version=0.180.0",
        "/v1/codex/catalog?client_version=0.180.0",
        "/api/version",
        "/api/tags",
        "/api/ps",
        "/v1/models/tiny",
    ] {
        let denied = read(send(port, "GET", path, "untrusted", ""));
        assert!(denied.starts_with("HTTP/1.1 401"));
        assert!(!denied.contains("untrusted"));
        let good = read(send(port, "GET", path, TOKEN, ""));
        assert!(good.starts_with("HTTP/1.1 200"), "{good}");
        assert!(!good.contains(TOKEN));
    }
    let forbidden = read(send(
        port,
        "GET",
        "/api/tags",
        "test-verifier\r\nOrigin: https://example.org",
        "",
    ));
    assert!(forbidden.starts_with("HTTP/1.1 403"));
    let mut socket = TcpStream::connect(("127.0.0.1", port)).unwrap();
    write!(
        socket,
        "GET /api/tags HTTP/1.1\r\nHost: example.org\r\nAuthorization: Bearer {TOKEN}\r\n\r\n"
    )
    .unwrap();
    assert!(read(socket).starts_with("HTTP/1.1 403"));
    let show = read(send(
        port,
        "POST",
        "/api/show",
        TOKEN,
        r#"{"model":"tiny"}"#,
    ));
    assert!(show.contains(r#""llama.context_length":8192"#));
    assert!(read(send(port, "GET", "/api/ps", TOKEN, "")).contains(r#""context_length":1024"#));
    assert!(read(send(port, "HEAD", "/", TOKEN, "")).starts_with("HTTP/1.1 200"));
    let catalog = || {
        let reply = read(send(port, "GET", "/v1/codex/models", TOKEN, ""));
        serde_json::from_str::<Value>(reply.split_once("\r\n\r\n").unwrap().1).unwrap()
    };
    let model = &catalog()["models"][0];
    assert_eq!(model["slug"], "tiny");
    assert_eq!(model["context_window"], 1024);
    assert_eq!(model["max_context_window"], 1024);
    assert_eq!(model["truncation_policy"]["limit"], 256);
    assert_eq!(model["input_modalities"], json!(["text"]));
    let managed = || read(send(port, "GET", "/v1/codex/catalog", TOKEN, ""));
    let listing = managed();
    assert!(listing.contains(r#""slug":"hancho-current""#));
    assert!(listing.contains(r#""display_name":"tiny""#));
    let request = r#"{"model":"hancho-current","input":"Hello"}"#;
    for (path, model, status) in [
        ("/v1/responses", "hancho-current", 404),
        ("/v1/codex/responses", "cloud", 404),
    ] {
        let reply = read(send(
            port,
            "POST",
            path,
            TOKEN,
            &request.replace("hancho-current", model),
        ));
        assert!(reply.starts_with(&format!("HTTP/1.1 {status}")), "{reply}");
    }
    hub.publish(Some(ModelInfo {
        tools: false,
        ..sample()
    }));
    assert_eq!(catalog(), json!({"models":[]}));
    assert!(managed().contains(r#""models":[]"#));
    let reply = read(send(port, "POST", "/v1/codex/responses", TOKEN, request));
    assert!(reply.starts_with("HTTP/1.1 400") && reply.contains("tool calling"));
    assert!(read(send(port, "GET", "/v1/models", TOKEN, "")).contains(r#""id":"tiny""#));
    hub.publish(None);
    assert_eq!(catalog(), json!({"models":[]}));
    assert!(read(send(port, "GET", "/api/ps", TOKEN, "")).contains(r#""models":[]"#));
    assert!(read(send(port, "POST", "/api/chat", TOKEN, CHAT)).starts_with("HTTP/1.1 404"));
    drop(server);
    assert!(TcpStream::connect(("127.0.0.1", port)).is_err());
}

#[test]
fn disconnects_release_queued_and_active_work() {
    let hub = queue();
    let (_server, port) = start(hub.clone());
    let waiting = send(port, "POST", "/api/chat", TOKEN, CHAT);
    wait_for(|| hub.depth() == 1);
    drop(waiting);
    wait_for(|| hub.depth() == 0);
    let running = send(port, "POST", "/api/chat", TOKEN, CHAT);
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    let _job = hub.take(ticket.id).unwrap();
    drop(running);
    wait_for(|| ticket.cancel.is_cancelled());
}

#[test]
fn discovery_stays_responsive_and_errors_never_finish_a_stream() {
    let hub = queue();
    let (_server, port) = start(hub.clone());
    let request = CHAT.replace("\"model\"", r#""stream":true,"model""#);
    let client = send(port, "POST", "/v1/chat/completions", TOKEN, &request);
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    let job = hub.take(ticket.id).unwrap();
    job.send(Event::Delta("Hello".into()));
    let _first = send(port, "POST", "/api/chat", TOKEN, CHAT);
    let _second = send(port, "POST", "/api/chat", TOKEN, CHAT);
    wait_for(|| hub.depth() == 2);
    let overload = read(send(port, "POST", "/api/chat", TOKEN, CHAT));
    assert!(overload.starts_with("HTTP/1.1 503") && overload.contains("retry-after: 1"));
    assert!(read(send(port, "GET", "/api/tags", TOKEN, "")).contains("tiny"));
    job.send(Event::Failed(Error::stopped()));
    let stream = read(client);
    assert!(stream.contains("text/event-stream") && stream.contains("Hello"));
    assert!(stream.contains("interrupted") && !stream.contains("[DONE]"));
}

#[tokio::test]
#[ignore = "Set HANCHO_MLX_PYTHON to a Python environment with mlx-lm 0.32.2"]
async fn mlx_local_api() {
    let tmp = tempfile::tempdir().unwrap();
    let directory = tmp.path();
    assert!(
        Command::new(env::var_os("HANCHO_MLX_PYTHON").unwrap())
            .args(["-I", "Tests/Clients/tiny_mlx.py"])
            .arg(directory)
            .status()
            .unwrap()
            .success()
    );
    let mut session = Session::default();
    let path = directory.join("quantized");
    let loaded = session
        .load(directory, path.to_str().unwrap(), None, &|_| {})
        .await
        .unwrap();
    let id = loaded.info.id.clone();
    assert_eq!(loaded.info.show()["details"]["format"], "safetensors");
    let hub = session.hub.clone();
    hub.authorize(1, Sha256::digest(TOKEN).into());
    let (_server, port) = start(hub.clone());
    let body = json!({
        "model":id, "messages":[{"role":"user","content":"hello"}],
        "stream":false, "max_tokens":4
    });
    let socket = send(
        port,
        "POST",
        "/v1/chat/completions",
        TOKEN,
        &body.to_string(),
    );
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    session.serve(ticket.id, &|_| {}).await.unwrap();
    let response = read(socket);
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    let (_, body) = response.split_once("\r\n\r\n").unwrap();
    let result: Value = serde_json::from_str(body).unwrap();
    assert_eq!(result["usage"]["completion_tokens"], 4);
    assert_eq!(result["model"], id);
    assert!(!body.contains(path.to_str().unwrap()));
}

#[tokio::test]
#[ignore = "Set HANCHO_TEST_DIR to the directory containing Qwen4-35B-A3B-IQ1_M.gguf"]
async fn qwen4_direct_reply() {
    let directory = PathBuf::from(env::var("HANCHO_TEST_DIR").unwrap());
    let id = "qwen4-35b-a3b-iq1_m";
    let mut session = Session::default();
    session.load(&directory, id, None, &|_| {}).await.unwrap();
    let hub = session.hub.clone();
    hub.authorize(1, Sha256::digest(TOKEN).into());
    let (_server, port) = start(hub.clone());
    let body = json!({
        "model":id, "prompt":"What is the capital of France?", "think":false,
        "stream":false, "options":{"num_predict":64}
    });
    let socket = send(port, "POST", "/api/generate", TOKEN, &body.to_string());
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    session.serve(ticket.id, &|_| {}).await.unwrap();
    let response = read(socket);
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    let (_, body) = response.split_once("\r\n\r\n").unwrap();
    let result: Value = serde_json::from_str(body).unwrap();
    assert!(
        result["response"]
            .as_str()
            .is_some_and(|s| !s.trim().is_empty()),
        "{result}"
    );
}

/// Exercise both official SDKs against real llama.cpp inference, without
/// turning SDK package installation into a prerequisite for Rust unit tests.
#[tokio::test]
#[ignore = "Run with mise exec -- Tests/Clients/run.sh"]
async fn official_clients() {
    let deps = PathBuf::from(env::var("HANCHO_SDK_DIR").unwrap());
    let file = PathBuf::from(env::var("HANCHO_TEST_GGUF").unwrap());
    let mut session = Session::default();
    let directory = PathBuf::from(env::var("HANCHO_TEST_DIR").unwrap());
    session
        .load(&directory, file.to_str().unwrap(), None, &|_| {})
        .await
        .unwrap();
    let hub = session.hub.clone();
    if env::var_os("HANCHO_TEST_TOOL_FIXTURE").is_some() {
        assert_eq!(
            hub.model().unwrap().show()["capabilities"],
            json!(["completion", "tools"])
        );
    }
    for (id, key) in [(1, "HANCHO_TEST_OPENAI"), (2, "HANCHO_TEST_OLLAMA")] {
        hub.authorize(id, Sha256::digest(env::var(key).unwrap()).into());
    }
    let mut python = Command::new(deps.join(".venv/bin/python"));
    python.arg("Tests/Clients/clients.py");
    let mut node = Command::new("node");
    node.arg(directory.join("clients.mjs"));
    run_clients(session, |_| [python, node], None).await;
}

/// The opt-in test uses an existing small catalog model. CI never needs to
/// download a GGUF, install Codex or execute model-generated shell commands.
#[tokio::test]
#[ignore = "Set HANCHO_TEST_DIR to the directory containing Qwen3.5-2B-Q4_K_M.gguf"]
async fn codex_cli() {
    use std::{fs, os::unix::fs::PermissionsExt};

    // Stand in for the signed app's Keychain helper. Neither this process
    // nor the two Codex clients need access to the user's Codex settings.
    let root = tempfile::tempdir_in("/private/tmp").unwrap();
    let config = root.path().join("home/.codex");
    fs::create_dir_all(&config).unwrap();
    let existing = "model = 'cloud-model'\nmodel_reasoning_effort = 'high'\nmodel_reasoning_summary = 'detailed'\n";
    let path = config.join("config.toml");
    fs::write(&path, existing).unwrap();
    let directory = PathBuf::from(env::var("HANCHO_TEST_DIR").unwrap());
    let mut session = Session::default();
    session
        .load(&directory, "qwen3.5-2b-q4_k_m", None, &|_| {})
        .await
        .unwrap();
    assert!(session.hub.model().unwrap().tools);
    let mut secret = [0u8; 32];
    getrandom::fill(&mut secret).unwrap();
    let key = hex::encode(secret);
    session.hub.authorize(1, Sha256::digest(&key).into());
    let command = root.path().join("Hancho helper");
    fs::write(
        &command,
        format!("#!/bin/sh\n[ \"$1\" = --codex-key ] && [ \"$2\" = 1 ] && printf '%s' '{key}'\n"),
    )
    .unwrap();
    fs::set_permissions(&command, fs::Permissions::from_mode(0o700)).unwrap();
    let configure = |r: &Value| crate::codex::configure(&serde_json::to_vec(r).unwrap()).unwrap();
    let mut request = json!({
        "action":"plan","client":1,"directory":config,"command":command
    });
    // Two calls from each client, each followed by fresh inference.
    run_clients(
        session,
        |port| {
            request["port"] = json!(port);
            request["connection"] = configure(&request)["connection"].clone();
            request["action"] = json!("connect");
            configure(&request);
            let settings = fs::read_to_string(&path).unwrap();
            assert!(settings.starts_with(existing) && !settings.contains(&key));
            let profile = config.join("hancho.config.toml");
            let route = fs::read_to_string(&profile).unwrap();
            assert_eq!(
                route,
                "model_provider = \"hancho\"\nmodel = \"hancho-current\"\n"
            );
            // Simulate Codex saving preferences after setup. The installer
            // must not need to recognize or regenerate those preferences.
            let edited = settings.replace(
                "name = \"Hancho\"",
                "name = 'My local model'\nstream_idle_timeout_ms = 120000",
            );
            assert_ne!(edited, settings);
            fs::write(&path, edited).unwrap();
            fs::write(
                profile,
                format!("{route}\n[tui]\nscreen_reader_detection_done = true\n"),
            )
            .unwrap();
            request["action"] = json!("check");
            let check = configure(&request);
            assert_eq!(check["connected"], true);
            assert_eq!(check["credential"], true);
            let mut python = Command::new("python3");
            python
                .args(["-I", "Tests/Clients/codex.py"])
                .arg(root.path());
            [python]
        },
        Some(6),
    )
    .await;
    let selected = fs::read_to_string(&path).unwrap();
    let settings: Value = toml_edit::de::from_str(&selected).unwrap();
    assert_eq!(settings["model_provider"], "hancho");
    assert_eq!(
        settings["model_providers"]["hancho"]["name"],
        "My local model"
    );
    assert_eq!(configure(&request)["connected"], true);
    assert_eq!(fs::read_to_string(&path).unwrap(), selected);
}

async fn run_clients<const N: usize>(
    session: Session,
    commands: impl FnOnce(u16) -> [Command; N],
    expected: Option<usize>,
) {
    let crate::Backend::Gguf(model) = &session.loaded.as_ref().unwrap().model else {
        panic!()
    };
    let loaded = Arc::downgrade(model);
    let hub = session.hub.clone();
    let (_server, port) = start(hub.clone());
    eprintln!("Testing clients on temporary loopback port {port}");
    let mut clients = commands(port).map(|mut cmd| {
        cmd.env("HANCHO_TEST_PORT", port.to_string())
            .env("NO_PROXY", "127.0.0.1")
            .spawn()
            .unwrap()
    });
    let mut completions = 0;
    let deadline = Instant::now() + Duration::from_secs(180);
    while !clients.iter_mut().all(|c| c.try_wait().unwrap().is_some()) {
        if Instant::now() >= deadline {
            for client in &mut clients {
                if client.try_wait().unwrap().is_none() {
                    let _ = client.kill();
                    let _ = client.wait();
                }
            }
            panic!("Client integration timed out");
        }
        if let Some(ticket) = hub.reserve() {
            session
                .serve(ticket.id, &|event| {
                    assert_eq!(event["type"], "complete");
                    assert_eq!(event["usage"]["cachedInputTokens"], 0);
                })
                .await
                .unwrap();
            hub.finish(ticket.id);
            completions += 1;
            // If a small model keeps asking for tools, end the test after
            // the expected number of requests instead of running in a loop.
            if expected == Some(completions) {
                hub.revoke(None);
            }
        } else {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
    for mut client in clients {
        assert!(client.wait().unwrap().success());
    }
    let crate::Backend::Gguf(model) = session.loaded.unwrap().model else {
        panic!()
    };
    assert!(Arc::ptr_eq(&loaded.upgrade().unwrap(), &model));
    assert_eq!(session.generation, 1);
    if let Some(expected) = expected {
        assert_eq!(completions, expected);
    }
}

#[test]
fn request_limits_and_replacements_are_checked_before_admission() {
    let hub = queue();
    let (_server, port) = start(hub.clone());
    let headers = format!(
        "POST /api/chat HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {TOKEN}\r\nContent-Type: application/json\r\nExpect: 100-continue\r\n"
    );
    let mut large = TcpStream::connect(("127.0.0.1", port)).unwrap();
    large
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    write!(large, "{headers}Content-Length: 1048577\r\n\r\n").unwrap();
    assert!(read(large).starts_with("HTTP/1.1 413"));

    for status in [503, 401] {
        let mut slow = TcpStream::connect(("127.0.0.1", port)).unwrap();
        slow.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        write!(slow, "{headers}Content-Length: {}\r\n\r\n", CHAT.len()).unwrap();
        let mut interim = [0; 25];
        slow.read_exact(&mut interim).unwrap();
        assert_eq!(&interim, b"HTTP/1.1 100 Continue\r\n\r\n");
        if status == 503 {
            hub.publish(Some(ModelInfo {
                generation: 2,
                ..sample()
            }));
        } else {
            hub.revoke(Some(1));
        }
        slow.write_all(CHAT.as_bytes()).unwrap();
        assert!(read(slow).starts_with(&format!("HTTP/1.1 {status}")));
        assert_eq!(hub.depth(), 0);
    }
}

#[test]
fn disconnect_after_first_text_cancels_inference() {
    use std::io::{BufRead, BufReader};
    let hub = queue();
    let (_server, port) = start(hub.clone());
    let mut reader = BufReader::new(send(port, "POST", "/api/chat", TOKEN, CHAT));
    wait_for(|| hub.depth() == 1);
    let ticket = hub.reserve().unwrap();
    let job = hub.take(ticket.id).unwrap();
    job.send(Event::Delta("first piece".into()));
    let mut line = String::new();
    while !line.contains("first piece") {
        assert!(reader.read_line(&mut line).unwrap() > 0);
    }
    drop(reader);
    wait_for(|| ticket.cancel.is_cancelled());
}

#[test]
fn fritz_requires_an_approved_peer_and_works_without_local_api_keys() {
    use std::os::unix::net::UnixStream;
    extern "C" fn approve(_: i32) -> bool {
        true
    }
    extern "C" fn reject(_: i32) -> bool {
        false
    }
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("model.sock");
    let hub = Arc::new(Hub::default());
    hub.publish(Some(sample()));
    let start = |verify| {
        server::Server::fritz(
            hub.clone(),
            path.clone(),
            server::Signal {
                context: std::ptr::null_mut(),
                wake,
            },
            verify,
        )
    };
    let connect = || {
        let socket = UnixStream::connect(&path).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        socket
    };
    let rejected = start(reject as extern "C" fn(i32) -> bool).unwrap();
    assert_eq!(connect().read(&mut [0]).unwrap(), 0);
    drop(rejected);
    let listener = start(approve).unwrap();
    assert!(start(approve).is_err());
    let send = |method, endpoint, body: &str| {
        let mut socket = connect();
        let mut version = [0];
        socket.read_exact(&mut version).unwrap();
        assert_eq!(version, [1]);
        write!(socket, "{method} {endpoint} HTTP/1.1\r\nHost: hancho\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
        socket
    };
    let read = |mut socket: UnixStream| {
        let mut text = String::new();
        socket.read_to_string(&mut text).unwrap();
        text
    };
    let listing = read(send("GET", "/v1/models", ""));
    let (_, body) = listing.split_once("\r\n\r\n").unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(body).unwrap(),
        json!({
            "model":{"id":"tiny","context":1024,"supportsTools":true}
        })
    );
    assert!(read(send("GET", "/api/tags", "")).starts_with("HTTP/1.1 404"));
    assert!(
        read(send(
            "POST",
            "/v1/chat/completions",
            &CHAT.replace("tiny", "old")
        ))
        .starts_with("HTTP/1.1 404")
    );
    let request = CHAT.replace("\"model\"", r#""stream":true,"model""#);
    let client = send("POST", "/v1/chat/completions", &request);
    wait_for(|| hub.depth() == 1);
    hub.revoke(None);
    let ticket = hub.reserve().unwrap();
    assert_eq!(ticket.client, FRITZ);
    let job = hub.take(ticket.id).unwrap();
    job.send(Event::Delta("Hello".into()));
    job.send(Event::Complete(Completion {
        text: "Hello".into(),
        calls: vec![],
        legacy: false,
        input: 1,
        output: 1,
        truncated: false,
    }));
    let reply = read(client);
    assert!(reply.contains("Hello") && reply.contains("[DONE]"));
    drop(listener);
    assert!(!path.exists());
}
