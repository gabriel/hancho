//! One app-owned model. The host never executes client tools.
//! An optional, key-protected loopback service shares the resident model.
mod api;
mod checkpoints;
mod codex;
pub mod mlx;

pub use api::LocalServer;

use anyhow::{Context, Result, ensure};
use fritz_gguf::{
    catalog::{BUNDLED_VERSION, CHAT_MODELS, ChatCatalog, MAX_BYTES},
    chat::{ChatTiming, ChatWindow},
    download::Verification,
    hugging_face, literal_text,
    native::{ContextFit, ContextOverflow, LocalMemoryWarning, Model, ModelMemory, gguf_metadata},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    ffi::{c_char, c_void},
    path::{Path, PathBuf},
    slice,
    sync::Arc,
    time::Duration,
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
    },
    #[cfg(feature = "eval-host")]
    #[serde(rename = "eval_load")]
    EvalLoad {
        directory: PathBuf,
        model: String,
        context: usize,
        fixed_config: Option<EvalConfig>,
    },
    Unload {},
    Resize {
        grow: bool,
    },
    Serve {
        ticket: u64,
    },
    Chat {
        directory: PathBuf,
        model: String,
        messages: Vec<Message>,
        effort: Option<String>,
    },
}

#[cfg(feature = "eval-host")]
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EvalConfig {
    kv_cache: EvalCache,
    microbatch_tokens: u32,
}

#[cfg(feature = "eval-host")]
#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum EvalCache {
    Standard,
    Q8_0,
}

#[derive(Clone, Copy)]
enum LoadPlan {
    Fit(ChatWindow),
    #[cfg(feature = "eval-host")]
    Exact {
        context: usize,
        fit: ContextFit,
        quantized: bool,
    },
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Message {
    pub role: Role,
    pub content: String,
}

#[derive(Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    User,
    Assistant,
}

/// Extra controls for a direct Rust client. The Swift bridge keeps its own
/// strict request schema and the default output budget.
#[derive(Default)]
pub struct ChatOptions<'a> {
    pub effort: Option<&'a str>,
    pub system: Option<&'a str>,
    pub max_tokens: Option<usize>,
    /// Evaluate the entire prompt every time when comparing inference speeds.
    pub fresh_prompt: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Usage {
    pub input_tokens: u64,
    pub cached_input_tokens: Option<u64>,
    pub output_tokens: u64,
}

#[derive(Serialize)]
pub struct Reply {
    pub text: String,
    pub truncated: bool,
    pub timing: ChatTiming,
    pub usage: Usage,
}

enum Backend {
    Gguf(Arc<Model>),
    Mlx(Box<mlx::Model>),
}

impl Backend {
    fn memory(&self) -> ModelMemory {
        match self {
            Self::Gguf(model) => model.memory,
            Self::Mlx(model) => model.memory,
        }
    }

    async fn timed_chat(
        &self,
        request: Value,
        emit: &(impl Fn(Value) + Sync),
    ) -> Result<(Value, ChatTiming)> {
        match self {
            Self::Gguf(model) => model.timed_chat(request, emit).await,
            Self::Mlx(model) => model.timed_chat(request, emit).await,
        }
    }
}

struct Loaded {
    path: PathBuf,
    model: Backend,
    model_limit: usize,
    info: api::ModelInfo,
    settings: api::Thinking,
    used_tokens: usize,
}

const REPLY_TOKENS: usize = 2048;

// Leave room for the last exchange, a follow-up and a full reply. Once a
// chat approaches its normal window, prepare for the next turn in advance.
fn idle_window(current: usize, used: usize, limit: usize, grow: bool) -> Option<ChatWindow> {
    let initial = ChatWindow::initial(limit);
    let ceiling = limit.min(ChatWindow::MAXIMUM);
    let required = used + REPLY_TOKENS + 512;
    if !grow {
        let target = required.max(initial.minimum).next_power_of_two();
        return (target < current && target <= ceiling).then_some(ChatWindow {
            minimum: target,
            target,
        });
    }
    let desired = required.max(used + REPLY_TOKENS + used / 4);
    let target = desired.next_power_of_two().max(initial.target).min(ceiling);
    // Avoid rebuilding for a single cache block unless that reaches the target.
    let minimum = (current + (current / 4).max(1024))
        .next_multiple_of(256)
        .min(target);
    (target > current).then_some(ChatWindow { minimum, target })
}

impl Loaded {
    fn emit_loaded(&self, emit: &impl Fn(Value)) {
        emit(json!({"type":"loaded","modelMemory":self.model.memory(),
                    "modelID":self.info.id,"generation":self.info.generation,
                    "toolCalling":self.info.tools}));
    }

    async fn reply(
        &mut self,
        settings: &Value,
        limit: Option<usize>,
        emit: &(impl Fn(Value) + Sync),
    ) -> Result<Reply> {
        let mut request = settings.clone();
        request["limit"] = json!(limit.unwrap_or_else(|| self.default_limit()));
        emit(json!({"type":"generating"}));
        let (result, timing) = self.model.timed_chat(request, emit).await?;
        let content = result["content"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .context("The model returned no text. Try a shorter question or another model.")?;
        let usage = Usage {
            input_tokens: result["input_tokens"]
                .as_u64()
                .context("Missing input count")?,
            cached_input_tokens: result["cached_input_tokens"].as_u64(),
            output_tokens: result["output_tokens"]
                .as_u64()
                .context("Missing output count")?,
        };
        self.used_tokens = (usage.input_tokens + usage.output_tokens) as usize;
        Ok(Reply {
            text: content.to_owned(),
            truncated: result["truncated"] == true,
            timing,
            usage,
        })
    }
}

const CONTEXT_ERROR: &str =
    "This conversation exceeds the available context. Shorten your message or start a new chat.";

#[derive(Default)]
pub struct Session {
    loaded: Option<Loaded>,
    catalog: ChatCatalog,
    checkpoints: checkpoints::Inventory,
    hub: Arc<api::Hub>,
    namespace: [u8; 16],
    generation: u64,
}

fn validate_file(path: &Path) -> Result<Option<mlx::Bundle>> {
    if path.is_dir() || path.extension().is_some_and(|e| e == "safetensors") {
        return mlx::inspect(path).map(Some);
    }
    ensure!(
        path.is_absolute()
            && path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("gguf")),
        "Choose a local GGUF file or Safetensors model folder."
    );
    ensure!(
        path.is_file(),
        "This model is missing. Choose another file or download it in Local Models."
    );
    Ok(None)
}

impl LoadPlan {
    async fn load(
        self,
        path: &Path,
        architecture: &str,
        model_limit: usize,
        previous: Option<Arc<Model>>,
        progress: impl Fn(f32),
    ) -> Result<Arc<Model>> {
        let (window, fit, quantized) = match self {
            Self::Fit(window) => {
                ensure!(window.target <= model_limit, CONTEXT_ERROR);
                match window
                    .load(path, architecture, false, previous, &progress)
                    .await
                {
                    // Admit the minimum with bounded paging, then fit more context
                    // against the remaining RAM and Metal after loading the weights.
                    Err(error) if error.is::<LocalMemoryWarning>() => {
                        (window, ContextFit::Pageable, false)
                    }
                    other => return other,
                }
            }
            #[cfg(feature = "eval-host")]
            Self::Exact {
                context,
                fit,
                quantized,
            } => {
                ensure!(context <= model_limit, CONTEXT_ERROR);
                (ChatWindow::fixed(context, model_limit), fit, quantized)
            }
        };
        Model::load_with_context_fit(
            path,
            window.target,
            window.minimum,
            fit,
            Some(architecture),
            quantized,
            false,
            progress,
        )
        .await
    }
}

impl Session {
    async fn load(
        &mut self,
        directory: &Path,
        id: &str,
        expansion: Option<LoadPlan>,
        emit: &impl Fn(Value),
    ) -> Result<&mut Loaded> {
        ensure!(
            directory.is_absolute(),
            "Choose an absolute model directory."
        );
        let selected = Path::new(id);
        let (path, pin) = if selected.is_absolute() {
            (selected.to_owned(), None)
        } else if let Some(checkpoint) = self.checkpoints.find(id) {
            (checkpoint.installed_path(directory)?, None)
        } else {
            let pin = self.catalog.find(id)?;
            ensure!(
                pin.installed(directory),
                "This model is missing or incomplete. Download it in Local Models."
            );
            (directory.join(&pin.file), Some(pin))
        };
        let bundle = validate_file(&path)?;
        #[cfg(feature = "eval-host")]
        ensure!(
            bundle.is_none() || !matches!(expansion, Some(LoadPlan::Exact { .. })),
            "Fixed eval settings require a GGUF model."
        );
        let path = bundle.as_ref().map_or(path, |b| b.path.clone());
        if expansion.is_some()
            || self
                .loaded
                .as_ref()
                .is_none_or(|loaded| loaded.path != path)
        {
            self.hub.publish(None);
            emit(json!({"type":"loading","fraction":0}));
            // A matching live prefix may fit inside a larger context with the same
            // weights. Otherwise release the old model before a fresh fit.
            let previous = match (expansion, self.loaded.take()) {
                (Some(LoadPlan::Fit(_)), Some(previous)) if previous.path == path => {
                    match previous.model {
                        Backend::Gguf(m) => Some(m),
                        _ => None,
                    }
                }
                _ => None,
            };
            let settings = api::Thinking::new(pin)?;
            let (architecture, model_limit, model) = if let Some(bundle) = bundle {
                let model = mlx::Model::load(&bundle).await?;
                (
                    bundle.architecture,
                    bundle.context as usize,
                    Backend::Mlx(Box::new(model)),
                )
            } else {
                let (architecture, model_limit) = if let Some(pin) = pin {
                    (pin.architecture.clone(), pin.context)
                } else {
                    let (architecture, context) = gguf_metadata(&path).await?;
                    (architecture, context as usize)
                };
                let plan =
                    expansion.unwrap_or_else(|| LoadPlan::Fit(ChatWindow::initial(model_limit)));
                let progress = |fraction: f32| emit(json!({"type":"loading","fraction":fraction}));
                let model = plan
                    .load(&path, &architecture, model_limit, previous, progress)
                    .await?;
                (architecture, model_limit, Backend::Gguf(model))
            };
            self.generation += 1;
            let info = api::ModelInfo::new(self, id, &path, architecture, model_limit, &model);
            self.hub.publish(Some(info.clone()));
            self.loaded = Some(Loaded {
                path,
                model,
                model_limit,
                used_tokens: 0,
                info,
                settings,
            });
        }
        let loaded = self.loaded.as_mut().unwrap();
        loaded.emit_loaded(emit);
        Ok(loaded)
    }

    async fn resize(&mut self, grow: bool, emit: &impl Fn(Value)) {
        let Some(loaded) = self.loaded.as_ref() else {
            return;
        };
        let Backend::Gguf(model) = &loaded.model else {
            return;
        };
        let previous = model.context_size;
        let Some(window) = idle_window(previous, loaded.used_tokens, loaded.model_limit, grow)
        else {
            return;
        };
        let mut loaded = self.loaded.take().unwrap();
        let Backend::Gguf(model) = loaded.model else {
            unreachable!()
        };
        match model.resize_idle_chat(window.minimum, window.target).await {
            Ok(Some(model)) => {
                let context = model.context_size;
                loaded.model = Backend::Gguf(model);
                if context != previous {
                    self.hub.resize(&mut loaded.info, context);
                    loaded.emit_loaded(emit);
                }
                self.loaded = Some(loaded);
            }
            // A failed shrink can leave the weights without a usable context.
            // A later send reloads from the saved history as usual.
            Ok(None) | Err(_) => {
                self.hub.publish(None);
                emit(json!({"type":"unloaded"}));
            }
        }
    }

    /// Use the same verified catalog for discovery, downloads and inference.
    pub fn with_catalog(catalog: ChatCatalog) -> Self {
        Self {
            catalog,
            ..Self::default()
        }
    }

    /// Fit the selected weights and context before timing a generation.
    pub async fn prepare(
        &mut self,
        directory: &Path,
        model: &str,
        emit: &impl Fn(Value),
    ) -> Result<ModelMemory> {
        Ok(self
            .load(directory, model, None, emit)
            .await?
            .model
            .memory())
    }

    pub fn unload(&mut self) {
        self.hub.publish(None);
        self.loaded = None;
    }

    /// Retains the model and prompt cache across calls. Callers own the
    /// transcript and append a turn only after a successful reply.
    pub async fn chat(
        &mut self,
        directory: &Path,
        model: &str,
        messages: &[Message],
        options: ChatOptions<'_>,
        emit: &(impl Fn(Value) + Sync),
    ) -> Result<Reply> {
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
                && messages.iter().map(|m| m.content.len()).sum::<usize>()
                    + options.system.map_or(0, str::len)
                    <= 2_000_000,
            "This conversation is too large. Start a new chat."
        );
        ensure!(
            options.max_tokens.is_none_or(|n| (1..=32768).contains(&n)),
            "Choose an output limit from 1 to 32768 tokens."
        );
        let mut settings =
            if Path::new(model).is_absolute() || self.checkpoints.find(model).is_some() {
                ensure!(
                    options.effort.is_none(),
                    "This local model has no configured thinking levels."
                );
                json!({"disable_thinking":true})
            } else {
                self.catalog.find(model)?.thinking(options.effort)?
            };
        let mut dialogue = Vec::with_capacity(messages.len() + 1);
        if let Some(system) = options.system {
            ensure!(!system.trim().is_empty(), "Empty system message.");
            dialogue.push(json!({"role":"system","content":literal_text(system)}));
        }
        dialogue.extend(
            messages.iter().map(
                |message| json!({"role":message.role,"content":literal_text(&message.content)}),
            ),
        );
        settings["messages"] = Value::Array(dialogue);
        settings["reuse_prompt"] = json!(!options.fresh_prompt);

        let loaded = self.load(directory, model, None, emit).await?;
        let error = match loaded.reply(&settings, options.max_tokens, emit).await {
            Ok(reply) => return Ok(reply),
            Err(error) => error,
        };
        // Only a measured overflow is guaranteed to precede any output.
        // Retry once, without truncating history or changing models.
        let Some(overflow) = error.downcast_ref::<ContextOverflow>() else {
            return Err(error);
        };
        ensure!(matches!(loaded.model, Backend::Gguf(_)), CONTEXT_ERROR);
        let window = ChatWindow::expanded(overflow.required_tokens, loaded.model_limit)
            .context(CONTEXT_ERROR)?;
        self.load(directory, model, Some(LoadPlan::Fit(window)), emit)
            .await?
            .reply(&settings, options.max_tokens, emit)
            .await
    }

    async fn run(&mut self, request: Request, emit: &(impl Fn(Value) + Sync)) -> Result<()> {
        match request {
            Request::Download { directory, model } => {
                ensure!(
                    directory.is_absolute(),
                    "Choose an absolute model directory."
                );
                if let Some(pin) = self.checkpoints.find(&model) {
                    return pin.download(&directory, emit).await;
                }
                self.catalog
                    .find(&model)?
                    .download_with_verification(&directory, Verification::SizeOnly, emit)
                    .await?;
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
                let (_, context) = pin
                    .install_with_verification(&directory, Verification::SizeOnly, emit)
                    .await?;
                emit(json!({"type":"imported","file":{
                    "path":directory.join(pin.filename()),"name":pin.name,
                    "size":pin.size,"context":context,"repository":pin.repository
                }}));
            }
            Request::Inspect { model } => {
                if let Some(bundle) = validate_file(&model)? {
                    let name = bundle
                        .path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .context("Invalid model folder name.")?;
                    emit(json!({"type":"imported","file":{
                        "path":bundle.path,"name":name,"size":bundle.size,"context":bundle.context
                    }}));
                    return Ok(());
                }
                let (_, context) = gguf_metadata(&model).await?;
                let name = model
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .context("Invalid GGUF file name.")?;
                emit(json!({"type":"imported","file":{
                    "path":model,"name":name,"size":model.metadata()?.len(),"context":context
                }}));
            }
            Request::Load { directory, model } => {
                self.load(&directory, &model, None, emit).await?;
            }
            #[cfg(feature = "eval-host")]
            Request::EvalLoad {
                directory,
                model,
                context,
                fixed_config,
            } => {
                ensure!((1..=ChatWindow::MAXIMUM).contains(&context), CONTEXT_ERROR);
                let plan = if let Some(config) = fixed_config {
                    ensure!(context >= 512, "Fixed evals require at least 512 tokens.");
                    LoadPlan::Exact {
                        context,
                        fit: match config.microbatch_tokens {
                            128 => ContextFit::Exact128,
                            512 => ContextFit::Exact512,
                            _ => anyhow::bail!("Choose a microbatch of 128 or 512 tokens."),
                        },
                        quantized: matches!(config.kv_cache, EvalCache::Q8_0),
                    }
                } else {
                    LoadPlan::Fit(ChatWindow::fixed(context, ChatWindow::MAXIMUM))
                };
                self.load(&directory, &model, Some(plan), emit).await?;
            }
            Request::Unload {} => {
                self.unload();
                emit(json!({"type":"unloaded"}));
            }
            Request::Resize { grow } => self.resize(grow, emit).await,
            Request::Serve { ticket } => self.serve(ticket, emit).await?,
            Request::Chat {
                directory,
                model,
                messages,
                effort,
            } => {
                let options = ChatOptions {
                    effort: effort.as_deref(),
                    ..Default::default()
                };
                let reply = self
                    .chat(&directory, &model, &messages, options, emit)
                    .await?;
                let mut event = json!(reply);
                event["type"] = json!("complete");
                emit(event);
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
pub extern "C" fn hancho_bundled_catalog_version() -> u64 {
    BUNDLED_VERSION
}

/// Returns the new version, or zero without altering the loaded model or pins.
///
/// # Safety
/// The caller exclusively owns this session, as for hancho_request, and
/// provides a readable buffer for the duration of this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_apply_catalog(
    session: *mut Session,
    input: *const u8,
    len: usize,
) -> u64 {
    if session.is_null() || input.is_null() || !(65..=MAX_BYTES).contains(&len) {
        return 0;
    }
    let bytes = unsafe { slice::from_raw_parts(input, len) };
    let session = unsafe { &mut *session };
    let Ok((version, checkpoints)) = session
        .catalog
        .apply_with(bytes, checkpoints::Inventory::decode)
    else {
        return 0;
    };
    session.checkpoints = checkpoints;
    version
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_create(api: &api::LocalApi) -> *mut Session {
    Box::into_raw(Box::new(Session {
        hub: api.hub.clone(),
        namespace: api.namespace,
        ..Session::default()
    }))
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
            let run = session.run(request, &send);
            // Cover GGUF metadata, initial loading and any later context resize.
            #[cfg(feature = "eval-host")]
            let run = fritz_gguf::storage::with_nfs_eval_reads(run);
            let mut poll = tokio::time::interval(Duration::from_millis(40));
            tokio::select! {
                biased;
                _ = async { while !cancelled(context) { poll.tick().await; } } => Ok(()),
                result = run => result,
            }
        })
    })();
    if let Err(error) = result {
        // Keep the measured candidate even after the native session releases
        // its weights. Swift never has to interpret a formatted error string.
        let failure = error
            .downcast_ref::<LocalMemoryWarning>()
            .and_then(|warning| warning.failure);
        callbacks.send(json!({
            "type":"error", "message":error.to_string(), "memoryFailure":failure
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn published_chat_checks_identify_the_tested_catalog_files() {
        let schema: Value = serde_json::from_str(include_str!(
            "../../website/public/evals/chat-checks.schema.json"
        ))
        .unwrap();
        let index: Value =
            serde_json::from_str(include_str!("../../website/public/evals/chat-runs.json"))
                .unwrap();
        let validator = jsonschema::validator_for(&schema).unwrap();
        let models: Vec<Value> = serde_json::from_slice(CHAT_MODELS.to_bytes()).unwrap();
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("website/public/evals");
        for entry in index["runs"].as_array().unwrap() {
            let rechecks = entry["rechecks"].as_array().into_iter().flatten();
            for id in std::iter::once(&entry["id"]).chain(rechecks) {
                let id = id.as_str().unwrap();
                let path = directory.join(format!("{id}.json"));
                let report: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
                if let Err(error) = validator.validate(&report) {
                    panic!("{id} {}: {error}", error.instance_path());
                }
                assert_eq!(report["run"]["id"], id);
                check_chat_pins(&report, &models);
            }
        }
    }

    fn check_chat_pins(report: &Value, models: &[Value]) {
        let mut tested = std::collections::HashSet::new();
        for row in report["results"].as_array().unwrap() {
            let id = row["model_id"].as_str().unwrap();
            assert!(tested.insert(id), "duplicate result for {id}");
            if report["run"]["catalog_version"] != BUNDLED_VERSION {
                // The report describes a historical snapshot. A later release
                // can add older imports to its picker, or retire a download.
                continue;
            }
            if row["load_method"] == "file" {
                assert!(!models.iter().any(|m| m["id"] == id), "{id}");
                continue;
            }
            let pin = models.iter().find(|m| m["id"] == id).unwrap();
            for key in ["display_name", "repository", "quantization"] {
                assert_eq!(pin[key], row[key], "{id}");
            }
            assert_eq!(pin["archived"].as_bool().unwrap_or(false), row["archived"]);
            let files = pin["shards"]
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_else(|| std::slice::from_ref(pin));
            let measured = row["files"].as_array().unwrap();
            assert_eq!(files.len(), measured.len(), "{id}");
            for (file, actual) in files.iter().zip(measured) {
                assert_eq!(file["file"], actual["filename"], "{id}");
                assert_eq!(file["sha256"], actual["sha256"], "{id}");
                assert_eq!(file["size"], actual["size_bytes"], "{id}");
            }
        }
        // The original sweep covered every bundled pin. A new run can be partial.
        if report["run"]["id"] == "20261230-hancho-mac-01"
            && report["run"]["catalog_version"] == BUNDLED_VERSION
        {
            for pin in models {
                let id = pin["id"].as_str().unwrap();
                assert!(tested.contains(id), "missing built-in variant {id}");
            }
        }
    }

    #[test]
    fn rejected_catalog_preserves_session_pins() {
        let mut session = Session::default();
        let data = CHAT_MODELS.to_bytes();
        let models: Vec<Value> = serde_json::from_slice(data).unwrap();
        let id = models[0]["id"].as_str().unwrap();
        assert!(session.catalog.find(id).is_ok());
        assert_eq!(hancho_bundled_catalog_version(), BUNDLED_VERSION);
        for invalid in [&data[..0], &data[..64], data] {
            assert_eq!(
                unsafe { hancho_apply_catalog(&mut session, invalid.as_ptr(), invalid.len()) },
                0
            );
        }
        assert!(session.catalog.find(id).is_ok());
        assert!(session.checkpoints.find("mlx-qwen3-0.6b-4bit").is_some());
        assert!(
            session
                .checkpoints
                .find("safetensors-qwen3-1.7b-bf16")
                .is_some()
        );
        assert!(session.loaded.is_none());
    }

    #[test]
    fn context_growth_respects_the_prompt_model_and_runtime_limits() {
        let small = ChatWindow::initial(1024);
        assert_eq!((small.minimum, small.target), (1024, 1024));
        let initial = ChatWindow::initial(1_048_576);
        assert_eq!((initial.minimum, initial.target), (4096, 32_768));
        let larger = ChatWindow::expanded(35_001, 1_048_576).unwrap();
        assert_eq!((larger.minimum, larger.target), (35_001, 65_536));
        assert_eq!(ChatWindow::expanded(35_001, 48_000).unwrap().target, 48_000);
        assert!(ChatWindow::expanded(1025, 1024).is_none());
        assert!(ChatWindow::expanded(ChatWindow::MAXIMUM + 1, 1_048_576).is_none());
    }

    #[test]
    fn idle_changes_protect_the_last_turn_reply_and_model_limits() {
        let resize = |current, used, grow| idle_window(current, used, 1_048_576, grow);
        assert_eq!(resize(32768, 100, false).unwrap().target, 4096);
        assert_eq!(resize(32768, 11000, false).unwrap().target, 16384);
        assert!(resize(32768, 31000, false).is_none());
        assert!(resize(4096, 0, false).is_none());
        assert!(idle_window(1024, 10, 1024, true).is_none());
        let growth = resize(4096, 100, true).unwrap();
        assert_eq!((growth.minimum, growth.target), (5120, 32768));
        assert_eq!(resize(32768, 25000, true).unwrap().target, 65536);
        assert_eq!(
            idle_window(32768, 25000, 48000, true).unwrap().target,
            48000
        );
        assert!(resize(262144, 250000, true).is_none());
        assert!(resize(32768, 100, true).is_none());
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
            "pageable",
            "quantized",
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
    fn loading_cannot_override_automatic_fitting() {
        let load = json!({
            "operation": "load", "directory": "/models", "model": "/models/chat.gguf"
        });
        serde_json::from_value::<Request>(load.clone()).unwrap();
        let mut extended = load.clone();
        extended["context"] = json!(131_072);
        assert!(serde_json::from_value::<Request>(extended.clone()).is_err());
        extended["operation"] = json!("eval_load");
        assert_eq!(
            serde_json::from_value::<Request>(extended.clone()).is_ok(),
            cfg!(feature = "eval-host")
        );
        extended["fixed_config"] = json!({"kv_cache":"q8_0","microbatch_tokens":128});
        assert_eq!(
            serde_json::from_value::<Request>(extended.clone()).is_ok(),
            cfg!(feature = "eval-host")
        );
        for invalid in [
            json!({"kv_cache":"standard"}),
            json!({"kv_cache":"q4_0","microbatch_tokens":128}),
            json!({"kv_cache":"standard","microbatch_tokens":512,"overcommit":true}),
        ] {
            let mut extra = extended.clone();
            extra["fixed_config"] = invalid;
            assert!(serde_json::from_value::<Request>(extra).is_err());
        }
        extended["overcommit"] = json!(true);
        assert!(serde_json::from_value::<Request>(extended).is_err());
        for key in ["overcommit", "pageable", "quantized", "fixed_config"] {
            let mut extra = load.clone();
            extra[key] = json!(true);
            assert!(serde_json::from_value::<Request>(extra).is_err());
        }
    }

    #[cfg(feature = "eval-host")]
    #[tokio::test]
    async fn eval_load_rejects_invalid_windows_before_opening_a_file() {
        for context in [0, ChatWindow::MAXIMUM + 1] {
            let load = Request::EvalLoad {
                directory: "/models".into(),
                model: "/models/missing.gguf".into(),
                context,
                fixed_config: None,
            };
            let error = Session::default().run(load, &|_| {}).await.unwrap_err();
            assert_eq!(error.to_string(), CONTEXT_ERROR);
        }
        for (context, batch, reason) in [(511, 128, "at least 512"), (8192, 256, "128 or 512")] {
            let load = serde_json::from_value(json!({
                "operation": "eval_load", "directory": "/models", "model": "/models/missing.gguf",
                "context": context, "fixed_config": {"kv_cache":"standard", "microbatch_tokens":batch}
            })).unwrap();
            let error = Session::default().run(load, &|_| {}).await.unwrap_err();
            assert!(error.to_string().contains(reason));
        }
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
            assert!(
                session.catalog.find(id).is_err(),
                "unexpected local pin {id}"
            );
            let chat = Request::Chat {
                directory: directory.clone(),
                model: id.into(),
                effort: None,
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
