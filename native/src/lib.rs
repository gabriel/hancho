//! One app-owned model, no agent, provider connections, tools or routing.
//! Network operations are limited to user-requested GGUF discovery and downloads.
use anyhow::{Context, Result, ensure};
use fritz_gguf::{
    catalog::{CHAT_MODELS, chat_model},
    hugging_face, literal_text,
    native::{ContextFit, ContextOverflow, LocalMemoryWarning, Model, gguf_metadata},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    ffi::{c_char, c_void},
    path::{Path, PathBuf},
    slice,
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "lowercase", deny_unknown_fields)]
enum Request {
    Download {
        directory: PathBuf,
        model: String,
    },
    Lookup {
        repository: String,
    },
    Import {
        directory: PathBuf,
        repository: String,
        revision: String,
        file: String,
    },
    Inspect {
        model: PathBuf,
    },
    Load {
        directory: PathBuf,
        model: String,
        #[serde(default)]
        quantized: bool,
    },
    Unload {},
    Chat {
        directory: PathBuf,
        model: String,
        messages: Vec<Message>,
        effort: Option<String>,
        #[serde(default)]
        quantized: bool,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Message {
    role: Role,
    content: String,
}

#[derive(Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Role {
    User,
    Assistant,
}

struct Loaded {
    path: PathBuf,
    model: Arc<Model>,
    model_limit: usize,
    // Compare the user's preference, not the cache selected by the fitter.
    // A model automatically running Q8 should stay warm on the next turn.
    force_quantized: bool,
}

impl Loaded {
    async fn reply(
        &self,
        settings: &Value,
        messages: &[Message],
        emit: &(impl Fn(Value) + Sync),
    ) -> Result<()> {
        let mut request = settings.clone();
        request["messages"] = json!(messages);
        request["limit"] = json!((self.model.context_size / 2).clamp(1, 2048));
        request["reuse_prompt"] = json!(true);
        emit(json!({"type":"generating"}));
        let start = Instant::now();
        let first_text = OnceLock::new();
        let result = self
            .model
            .chat(request, &|event| {
                if event["type"] == "delta" {
                    first_text.get_or_init(|| start.elapsed());
                }
                emit(event);
            })
            .await?;
        let content = result["content"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .context("The model returned no text. Try a shorter question or another model.")?;
        emit(json!({
            "type":"complete", "text":content, "truncated":result["truncated"],
            "timing":{
                "elapsed":start.elapsed().as_secs_f64(),
                "firstText":first_text.get().map(Duration::as_secs_f64)
            },
            "usage":{
                "inputTokens":result["input_tokens"],
                "cachedInputTokens":result["cached_input_tokens"],
                "outputTokens":result["output_tokens"]
            }
        }));
        Ok(())
    }
}

// Don't reserve a huge KV cache for short chats. Grow only on a measured
// overflow, leaving room for follow-ups and respecting the model's own limit.
const INITIAL_CONTEXT: usize = 32_768;
const MAX_CONTEXT: usize = 262_144;
const CONTEXT_ERROR: &str =
    "This conversation exceeds the available context. Shorten your message or start a new chat.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Window {
    target: usize,
    minimum: usize,
}

impl Window {
    fn initial(model_limit: usize) -> Self {
        let target = INITIAL_CONTEXT.min(model_limit);
        Self {
            target,
            minimum: target.min(4096),
        }
    }

    fn expanded(required: usize, model_limit: usize) -> Result<Self> {
        let maximum = MAX_CONTEXT.min(model_limit);
        ensure!(required > 0 && required <= maximum, CONTEXT_ERROR);
        Ok(Self {
            target: required.next_power_of_two().min(maximum),
            minimum: required,
        })
    }
}

#[derive(Default)]
pub struct Session {
    loaded: Option<Loaded>,
}

fn validate_file(path: &Path) -> Result<()> {
    ensure!(
        path.is_absolute()
            && path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("gguf")),
        "Choose a local GGUF chat model."
    );
    ensure!(
        path.is_file(),
        "This model is missing. Choose another file or download it in Local Models."
    );
    Ok(())
}

impl Session {
    async fn load(
        &mut self,
        directory: &Path,
        id: &str,
        quantized: bool,
        expansion: Option<Window>,
        emit: &impl Fn(Value),
    ) -> Result<&Loaded> {
        ensure!(
            directory.is_absolute(),
            "Choose an absolute model directory."
        );
        let selected = Path::new(id);
        let (path, pin) = if selected.is_absolute() {
            (selected.to_owned(), None)
        } else {
            let pin = chat_model(id)?;
            (directory.join(&pin.file), Some(pin))
        };
        validate_file(&path)?;
        if expansion.is_some()
            || self
                .loaded
                .as_ref()
                .is_none_or(|loaded| loaded.path != path || loaded.force_quantized != quantized)
        {
            emit(json!({"type":"loading","fraction":0}));
            // A matching live prefix may fit inside a larger context with the same
            // weights. Otherwise release the old model before a fresh fit.
            let grown = match (expansion, self.loaded.take()) {
                (Some(window), Some(previous))
                    if previous.path == path && previous.force_quantized == quantized =>
                {
                    previous.model.try_grow_chat(window.target).await?
                }
                _ => None,
            };
            let (architecture, model_limit) = if let Some(pin) = pin {
                (pin.architecture.clone(), pin.context)
            } else {
                let (architecture, context) = gguf_metadata(&path).await?;
                (architecture, context as usize)
            };
            let window = expansion.unwrap_or_else(|| Window::initial(model_limit));
            ensure!(window.target <= model_limit, CONTEXT_ERROR);
            let model = match grown {
                Some(model) => model,
                None => {
                    Model::load_with_context_fit(
                        &path,
                        window.target,
                        window.minimum,
                        ContextFit::Adaptive,
                        Some(&architecture),
                        quantized,
                        false,
                        |fraction| emit(json!({"type":"loading","fraction":fraction})),
                    )
                    .await?
                }
            };
            self.loaded = Some(Loaded {
                path,
                model,
                model_limit,
                force_quantized: quantized,
            });
        }
        let loaded = self.loaded.as_ref().unwrap();
        emit(json!({"type":"loaded","modelMemory":loaded.model.memory}));
        Ok(loaded)
    }

    async fn run(&mut self, request: Request, emit: &(impl Fn(Value) + Sync)) -> Result<()> {
        match request {
            Request::Download { directory, model } => {
                ensure!(
                    directory.is_absolute(),
                    "Choose an absolute model directory."
                );
                chat_model(&model)?.download(&directory, emit).await?;
            }
            Request::Lookup { repository } => {
                let result = hugging_face::lookup(&repository).await?;
                emit(json!({"type":"repository","repository":result}));
            }
            Request::Import {
                directory,
                repository,
                revision,
                file,
            } => {
                ensure!(
                    directory.is_absolute(),
                    "Choose an absolute model directory."
                );
                let pin = hugging_face::resolve(&repository, &revision, &file).await?;
                let (_, context) = pin.install(&directory, emit).await?;
                emit(json!({"type":"imported","file":{
                    "path":directory.join(pin.filename()),"name":pin.name,
                    "size":pin.size,"context":context,"repository":pin.repository
                }}));
            }
            Request::Inspect { model } => {
                validate_file(&model)?;
                let (_, context) = gguf_metadata(&model).await?;
                let name = model
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .context("Invalid GGUF file name.")?;
                emit(json!({"type":"imported","file":{
                    "path":model,"name":name,"size":model.metadata()?.len(),"context":context
                }}));
            }
            Request::Load {
                directory,
                model,
                quantized,
            } => {
                self.load(&directory, &model, quantized, None, emit).await?;
            }
            Request::Unload {} => {
                self.loaded = None;
                emit(json!({"type":"unloaded"}));
            }
            Request::Chat {
                directory,
                model,
                mut messages,
                effort,
                quantized,
            } => {
                ensure!(
                    messages.len() % 2 == 1
                        && messages.iter().enumerate().all(|(i, message)| {
                            (message.role == Role::User) == (i % 2 == 0)
                                && !message.content.trim().is_empty()
                        }),
                    "The conversation is incomplete. Start a new chat."
                );
                ensure!(
                    messages.len() <= 1001
                        && messages.iter().map(|m| m.content.len()).sum::<usize>() <= 2_000_000,
                    "This conversation is too large. Start a new chat."
                );
                for message in &mut messages {
                    message.content = literal_text(&message.content);
                }
                let settings = if Path::new(&model).is_absolute() {
                    ensure!(
                        effort.is_none(),
                        "This GGUF has no configured thinking levels."
                    );
                    json!({"disable_thinking":true})
                } else {
                    chat_model(&model)?.thinking(effort.as_deref())?
                };
                let loaded = self.load(&directory, &model, quantized, None, emit).await?;
                let error = match loaded.reply(&settings, &messages, emit).await {
                    Ok(()) => return Ok(()),
                    Err(error) => error,
                };
                // Only a measured overflow is guaranteed to precede any output.
                // Retry once, without truncating history or changing models.
                let Some(overflow) = error.downcast_ref::<ContextOverflow>() else {
                    return Err(error);
                };
                let window = Window::expanded(overflow.required_tokens, loaded.model_limit)?;
                self.load(&directory, &model, quantized, Some(window), emit)
                    .await?
                    .reply(&settings, &messages, emit)
                    .await?;
            }
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_catalog() -> *const c_char {
    CHAT_MODELS.as_ptr()
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_create() -> *mut Session {
    Box::into_raw(Box::new(Session::default()))
}

/// # Safety
/// The session was returned by hancho_create and has no other users.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_destroy(session: *mut Session) {
    unsafe { drop(Box::from_raw(session)) }
}

type Emit = extern "C" fn(*mut c_void, *const u8, usize);
type Cancelled = extern "C" fn(*mut c_void) -> bool;

struct Callbacks {
    context: *mut c_void,
    emit: Emit,
    cancelled: Cancelled,
}

// The host supplies a thread-safe stream continuation and cancellation flag.
// No callback or borrowed buffer survives the synchronous request.
unsafe impl Sync for Callbacks {}

impl Callbacks {
    fn send(&self, event: Value) {
        if !(self.cancelled)(self.context) {
            let bytes = event.to_string();
            (self.emit)(self.context, bytes.as_ptr(), bytes.len());
        }
    }
}

/// # Safety
/// The caller holds exclusive access to a live session. The input buffer and
/// thread-safe callback context must stay valid until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_request(
    session: *mut Session,
    input: *const u8,
    len: usize,
    context: *mut c_void,
    emit: Emit,
    cancelled: Cancelled,
) {
    let callbacks = Callbacks {
        context,
        emit,
        cancelled,
    };
    let result = (|| -> Result<()> {
        ensure!(
            !input.is_null() && !session.is_null(),
            "Missing local chat input."
        );
        let request = serde_json::from_slice(unsafe { slice::from_raw_parts(input, len) })
            .context("Invalid local model request.")?;
        let session = unsafe { &mut *session };
        // Dropping a cancelled request signals the shared native worker. The
        // runtime joins it before Swift can reuse the session or release it.
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        runtime.block_on(async {
            let send = |event| callbacks.send(event);
            let mut poll = tokio::time::interval(Duration::from_millis(40));
            tokio::select! {
                biased;
                _ = async { while !cancelled(context) { poll.tick().await; } } => Ok(()),
                result = session.run(request, &send) => result,
            }
        })
    })();
    if let Err(error) = result {
        let message = if error.is::<LocalMemoryWarning>() {
            "This model needs more memory than is available. Close other apps or choose a smaller model.".to_owned()
        } else {
            error.to_string()
        };
        callbacks.send(json!({"type":"error","message":message}));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn context_growth_respects_the_prompt_model_and_runtime_limits() {
        let small = Window::initial(1024);
        assert_eq!((small.minimum, small.target), (1024, 1024));
        let initial = Window::initial(1_048_576);
        assert_eq!((initial.minimum, initial.target), (4096, 32_768));
        let larger = Window::expanded(35_001, 1_048_576).unwrap();
        assert_eq!((larger.minimum, larger.target), (35_001, 65_536));
        assert_eq!(Window::expanded(35_001, 48_000).unwrap().target, 48_000);
        assert!(Window::expanded(1025, 1024).is_err());
        assert!(Window::expanded(MAX_CONTEXT + 1, 1_048_576).is_err());
    }

    #[test]
    fn requests_allow_plain_dialogue_only() {
        let chat = json!({
            "operation": "chat", "directory": "/models", "model": "/models/chat.gguf",
            "messages": [{"role":"user", "content":"Hello"}]
        });
        serde_json::from_value::<Request>(chat.clone()).unwrap();
        for key in [
            "tools",
            "endpoint",
            "provider",
            "orchestration",
            "overcommit",
        ] {
            let mut extra = chat.clone();
            extra[key] = json!(true);
            assert!(serde_json::from_value::<Request>(extra).is_err());
        }
        for role in ["system", "developer", "tool"] {
            let mut extra = chat.clone();
            extra["messages"][0]["role"] = json!(role);
            assert!(serde_json::from_value::<Request>(extra).is_err());
        }
    }

    #[test]
    fn loading_cannot_bypass_the_memory_budget() {
        let mut load = json!({
            "operation": "load", "directory": "/models", "model": "/models/chat.gguf"
        });
        serde_json::from_value::<Request>(load.clone()).unwrap();
        load["overcommit"] = json!(true);
        assert!(serde_json::from_value::<Request>(load).is_err());
    }

    #[tokio::test]
    async fn external_model_ids_cannot_start_inference_or_downloads() {
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().to_owned();
        let mut session = Session::default();
        for id in [
            "https://example.invalid/chat",
            "localhost:11434",
            "relative.gguf",
            "ollama",
            "bosun",
        ] {
            // A wrongly accepted pin would otherwise start an actual download.
            assert!(chat_model(id).is_err(), "unexpected local pin {id}");
            let chat = Request::Chat {
                directory: directory.clone(),
                model: id.into(),
                effort: None,
                quantized: false,
                messages: vec![Message {
                    role: Role::User,
                    content: "Hi".into(),
                }],
            };
            let download = Request::Download {
                directory: directory.clone(),
                model: id.into(),
            };
            for request in [chat, download] {
                assert!(
                    session
                        .run(request, &|_| panic!("work started for {id}"))
                        .await
                        .is_err()
                );
            }
        }
        assert_eq!(directory.read_dir().unwrap().count(), 0);
    }

    #[tokio::test]
    async fn model_operations_reject_endpoints_and_unscoped_paths() {
        let mut session = Session::default();
        for request in [
            json!({"operation":"inspect","model":"https://example.invalid/model.gguf"}),
            json!({"operation":"load","directory":"/models","model":"server:1234"}),
            json!({"operation":"import","directory":"relative","repository":"owner/repo","revision":"v1","file":"model.gguf"}),
            json!({"operation":"lookup","repository":"https://example.invalid/model"}),
        ] {
            let request = serde_json::from_value::<Request>(request).unwrap();
            assert!(
                session
                    .run(request, &|_| panic!("unexpected activity"))
                    .await
                    .is_err()
            );
            assert!(session.loaded.is_none());
        }
        assert!(
            serde_json::from_value::<Request>(json!({"operation":"unload","url":"foo"})).is_err()
        );
    }
}
