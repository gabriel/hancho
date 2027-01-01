//! Local HTTP clients cannot access the session or specify a model path.
//! The app admits jobs on the same serial queue that owns interactive chat.
mod input;
mod messages;
mod queue;
mod responses;
mod server;
mod tools;
mod wire;

use crate::{Loaded, Session};
use anyhow::{Context, Result, bail, ensure};
use fritz_gguf::{catalog::ChatModel, native::ContextOverflow};
use hyper::StatusCode;
pub(crate) use queue::Hub;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    ffi::c_void,
    path::Path,
    sync::Arc,
    time::{Duration, SystemTime},
};
use time::OffsetDateTime;
use wire::{Completion, Event};

// A near-full 128K prompt can spend more than ten minutes in prefill.
// Only the headless evaluation build gets the longer upper bound.
const GENERATION_LIMIT: Duration = Duration::from_secs(if cfg!(feature = "eval-host") {
    3600
} else {
    600
});

#[derive(Clone, Copy, PartialEq)]
enum Protocol {
    OpenAI,
    Chat,
    Generate,
}

#[derive(Debug)]
struct Error {
    status: StatusCode,
    code: &'static str,
    message: String,
}

impl Error {
    fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
        }
    }

    fn bad(message: &'static str) -> Self {
        Self::new(StatusCode::BAD_REQUEST, "invalid_request", message)
    }

    fn missing() -> Self {
        Self::new(
            StatusCode::NOT_FOUND,
            "model_not_found",
            "Load a model in Hancho and use the exact model ID in Settings → Local API.",
        )
    }

    fn unauthorized() -> Self {
        Self::new(
            StatusCode::UNAUTHORIZED,
            "invalid_api_key",
            "Supply a valid Hancho bearer key.",
        )
    }

    fn busy() -> Self {
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_busy",
            "The model is busy. Try again shortly.",
        )
    }

    fn stopped() -> Self {
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "interrupted",
            "Generation stopped or the published model changed. Check Hancho before retrying.",
        )
    }
}

#[derive(Clone)]
pub(crate) struct ModelInfo {
    pub id: String,
    pub generation: u64,
    format: &'static str,
    architecture: String,
    maximum: usize,
    context: usize,
    pub tools: bool,
    bytes: u64,
    modified: OffsetDateTime,
}

impl ModelInfo {
    pub fn new(
        session: &Session,
        id: &str,
        path: &Path,
        architecture: String,
        maximum: usize,
        model: &crate::Backend,
    ) -> Self {
        let (format, context, tools) = match model {
            crate::Backend::Gguf(m) => ("gguf", m.context_size, m.has_tool_template),
            crate::Backend::Mlx(m) => ("safetensors", m.memory.context_tokens as usize, false),
        };
        let id = if Path::new(id).is_absolute() {
            // A per-installation random namespace makes the same import stable
            // across launches without disclosing its path or a guessable hash.
            let digest = Sha256::new()
                .chain_update(session.namespace)
                .chain_update(id)
                .finalize();
            format!("{format}-{}", hex::encode(&digest[..12]))
        } else {
            id.to_owned()
        };
        let metadata = path.metadata().ok();
        let modified = metadata
            .as_ref()
            .and_then(|m| m.modified().ok())
            .unwrap_or_else(SystemTime::now);
        Self {
            id,
            generation: session.generation,
            architecture,
            maximum,
            format,
            context,
            tools,
            bytes: match model {
                crate::Backend::Mlx(m) => m.memory.weight_bytes,
                _ => metadata.map_or(0, |m| m.len()),
            },
            modified: modified.into(),
        }
    }
}

// Keep both template configurations with the loaded model across catalog updates.
// Qwen4 rejects enable_thinking=false with a positive reasoning_effort. Other
// templates require an explicit off value, so use the catalog's full settings.
pub(crate) struct Thinking {
    default: Value,
    off: Value,
}

impl Thinking {
    pub(crate) fn new(pin: Option<&ChatModel>) -> Result<Self> {
        let off = pin
            .and_then(|p| p.thinking(Some("none")).ok())
            .unwrap_or_else(|| json!({"disable_thinking":true}));
        let default = match pin {
            Some(pin) => pin.thinking(None)?,
            None => off.clone(),
        };
        Ok(Self { default, off })
    }
}

impl input::Generation {
    fn native_request(&mut self, settings: &Thinking, default_limit: usize) -> Value {
        let mut request = if self.disable_thinking || self.tools.constrained() {
            settings.off.clone()
        } else {
            settings.default.clone()
        };
        request["limit"] = json!(self.limit.unwrap_or(default_limit));
        request["messages"] = Value::Array(std::mem::take(&mut self.messages));
        request["reuse_prompt"] = json!(false);
        self.tools.apply(&mut request);
        if let Some(output) = &self.output_schema {
            request["response_schema"] = output.schema.clone();
        }
        request
    }
}

/// A foreground host for a single model. Dropping the listener joins the
/// HTTP thread and closes its connections before releasing the session.
pub struct LocalServer {
    _listener: server::Server,
    session: Session,
    pub port: u16,
    pub model: String,
}

impl LocalServer {
    pub async fn run(self) {
        let hub = &self.session.hub;
        loop {
            if let Some(ticket) = hub.reserve() {
                // Errors are already reported to the affected client. Always
                // release the slot, including on disconnect or bad input.
                let _ = self.session.serve(ticket.id, &|_| {}).await;
                hub.finish(ticket.id);
            } else {
                hub.changed.notified().await;
            }
        }
    }
}

impl Session {
    pub async fn listen(
        mut self,
        directory: &Path,
        model: &str,
        port: u16,
        secret: &str,
        emit: &impl Fn(Value),
    ) -> Result<LocalServer> {
        ensure!(!secret.is_empty(), "Supply a Hancho API key.");
        getrandom::fill(&mut self.namespace).context("Could not create a model namespace")?;
        self.hub.authorize(1, Sha256::digest(secret).into());
        let id = self
            .load(directory, model, None, emit)
            .await?
            .info
            .id
            .clone();
        let (listener, port) =
            server::Server::start(self.hub.clone(), port, None).with_context(|| {
                format!("Could not listen on 127.0.0.1:{port}. Try a different --port.")
            })?;
        Ok(LocalServer {
            _listener: listener,
            session: self,
            port,
            model: id,
        })
    }

    pub(crate) async fn serve(&self, id: u64, emit: &(impl Fn(Value) + Sync)) -> Result<()> {
        let Some(mut job) = self.hub.take(id) else {
            bail!("The API request expired.")
        };
        // This is the only API inference entry point. It deliberately cannot
        // load, refit, expand, choose a path or retry.
        let Some(loaded) = self.loaded.as_ref().filter(|loaded| {
            loaded.info.generation == job.generation && loaded.info.id == job.input.model
        }) else {
            job.send(Event::Failed(Error::stopped()));
            bail!("The published model changed.")
        };
        let request = job
            .input
            .native_request(&loaded.settings, loaded.default_limit());
        // A partial structured reply must never be streamed before validation.
        let buffered = job.input.tools.constrained() || job.input.output_schema.is_some();
        let delta = |event: Value| {
            if job.input.stream
                && !buffered
                && let Some(text) = event["text"].as_str()
            {
                job.send(Event::Delta(text.into()));
            }
        };
        let result = tokio::select! {
            biased;
            _ = job.ticket.cancel.cancelled() => bail!("The API request stopped."),
            _ = tokio::time::sleep(GENERATION_LIMIT) => {
                job.send(Event::Failed(Error::stopped()));
                bail!("The API request timed out.")
            }
            result = loaded.model.timed_chat(request, &delta) => result,
        };
        let (mut response, timing) = match result {
            Ok(value) => value,
            Err(error) => {
                let public = if let Some(overflow) = error.downcast_ref::<ContextOverflow>() {
                    Error::new(
                        StatusCode::BAD_REQUEST,
                        "context_length_exceeded",
                        format!(
                            "The prompt and output require {} tokens. The loaded context has {}. Shorten the prompt or lower the output limit.",
                            overflow.required_tokens, loaded.info.context
                        ),
                    )
                } else {
                    Error::new(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "inference_error",
                        "The loaded model could not process this dialogue. Check its chat template in Hancho.",
                    )
                };
                job.send(Event::Failed(public));
                bail!("Local API generation failed.")
            }
        };
        // Swift only receives counters. API prompts, calls and results never enter the chat UI.
        emit(json!({"type":"complete","timing":timing,"usage":{
            "inputTokens":response["input_tokens"],"cachedInputTokens":response["cached_input_tokens"],"outputTokens":response["output_tokens"]
        }}));
        let done = job
            .input
            .output_schema
            .as_ref()
            .map_or(Ok(()), |output| output.check(&response))
            .and_then(|()| job.input.tools.normalize(&mut response))
            .and_then(|()| Completion::from_native(&response, &job.input.tools));
        match done {
            Ok(done) => {
                if job.input.stream && buffered && !done.text.is_empty() {
                    job.send(Event::Delta(done.text.clone()));
                }
                job.send(Event::Complete(done));
            }
            Err(error) => job.send(Event::Failed(error)),
        }
        Ok(())
    }
}

impl Loaded {
    pub(crate) fn default_limit(&self) -> usize {
        (self.info.context / 2).clamp(1, crate::REPLY_TOKENS)
    }
}

// The main actor owns this handle. The listener and session each hold
// independent references to the synchronized queue, never to one another.
pub struct LocalApi {
    fritz: Option<server::Server>,
    pub(crate) hub: Arc<Hub>,
    pub(crate) namespace: [u8; 16],
    server: Option<server::Server>,
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_create(namespace: &[u8; 16]) -> *mut LocalApi {
    Box::into_raw(Box::new(LocalApi {
        hub: Arc::default(),
        namespace: *namespace,
        server: None,
        fritz: None,
    }))
}

/// # Safety
/// The main actor must own this live handle and release it exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_api_destroy(api: *mut LocalApi) {
    unsafe { drop(Box::from_raw(api)) }
}

/// # Safety
/// The host must keep the thread-safe wake context alive until stop or destroy returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_api_start(
    api: &mut LocalApi,
    port: u16,
    context: *mut c_void,
    wake: extern "C" fn(*mut c_void),
) -> u16 {
    if api.server.is_some() {
        return 0;
    }
    let notify = server::Signal { context, wake };
    let Ok((server, bound)) = server::Server::start(api.hub.clone(), port, Some(notify)) else {
        return 0;
    };
    api.server = Some(server);
    bound
}

// Key-backed clients always have a non-zero ID.
const FRITZ: u64 = 0;

/// # Safety
/// The host keeps the callback context alive until disconnect or destroy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_fritz_start(
    api: &mut LocalApi,
    debug: bool,
    context: *mut c_void,
    wake: extern "C" fn(*mut c_void),
    verify: extern "C" fn(i32) -> bool,
) -> bool {
    if api.fritz.is_some() {
        return true;
    }
    let name = if debug {
        "dev.fritz.Hancho.debug.sock"
    } else {
        "dev.fritz.Hancho.sock"
    };
    let path = std::env::temp_dir().join(name);
    let signal = server::Signal { context, wake };
    api.fritz = server::Server::fritz(api.hub.clone(), path, signal, verify).ok();
    api.fritz.is_some()
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_fritz_stop(api: &mut LocalApi) {
    api.fritz = None;
    api.hub.revoke(Some(FRITZ));
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_stop(api: &mut LocalApi) {
    api.server = None;
    api.hub.revoke(None);
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_authorize(api: &LocalApi, id: u64, digest: &[u8; 32]) {
    api.hub.authorize(id, *digest);
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_revoke(api: &LocalApi, id: u64) {
    api.hub.revoke(Some(id));
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_depth(api: &LocalApi) -> usize {
    api.hub.depth()
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_reserve(api: &LocalApi, client: &mut u64) -> u64 {
    let Some(ticket) = api.hub.reserve() else {
        return 0;
    };
    *client = ticket.client;
    ticket.id
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_interrupt(api: &LocalApi) {
    api.hub.interrupt();
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_api_finish(api: &LocalApi, ticket: u64) {
    api.hub.finish(ticket);
}

#[cfg(test)]
mod tests;
