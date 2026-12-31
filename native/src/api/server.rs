use super::{
    Error, Hub, Protocol,
    input::{Generation, Show},
    responses::Responses,
    wire::{Event, Reply},
};
use futures_util::stream;
use http_body_util::{BodyExt, Full, Limited, StreamBody, combinators::UnsyncBoxBody};
use hyper::{
    Method, Request, Response, StatusCode,
    body::{Body as _, Bytes, Frame, Incoming},
    header::{AUTHORIZATION, CONTENT_TYPE, HOST, ORIGIN},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde_json::{Value, json};
use std::{
    convert::Infallible,
    ffi::c_void,
    io,
    net::Ipv4Addr,
    os::fd::AsRawFd,
    os::unix::fs::FileTypeExt,
    path::PathBuf,
    sync::Arc,
    thread,
    time::{Duration, Instant},
};
use time::OffsetDateTime;
use tokio::{
    net::{TcpListener, UnixListener},
    runtime::Builder,
    sync::Semaphore,
    time::timeout,
};
use tokio_util::sync::CancellationToken;

type Body = UnsyncBoxBody<Bytes, Infallible>;
type HttpResponse = Response<Body>;
pub(super) const MAX_BODY: usize = 1_048_576;
const READ_LIMIT: Duration = Duration::from_secs(10);

pub(super) struct Signal {
    pub context: *mut c_void,
    pub wake: extern "C" fn(*mut c_void),
}

// The server is joined before the host releases the callback's context.
unsafe impl Send for Signal {}

impl Signal {
    fn send(&self) {
        (self.wake)(self.context)
    }
}

pub(super) struct Server {
    stop: CancellationToken,
    thread: Option<thread::JoinHandle<()>>,
}

#[derive(Clone, Copy)]
enum Endpoint {
    Loopback(u16),
    Fritz,
}

struct SocketPath {
    path: PathBuf,
    _lock: std::fs::File,
}

impl Drop for SocketPath {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

enum Listener {
    Loopback(TcpListener, u16),
    Fritz(UnixListener, SocketPath, extern "C" fn(i32) -> bool),
}

trait Stream: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send {}
impl Stream for tokio::net::TcpStream {}
impl Stream for tokio::net::UnixStream {}

impl Listener {
    async fn accept(&self) -> io::Result<Option<(Box<dyn Stream>, Endpoint)>> {
        match self {
            Self::Loopback(listener, port) => {
                let (socket, _) = listener.accept().await?;
                let _ = socket.set_nodelay(true);
                Ok(Some((Box::new(socket), Endpoint::Loopback(*port))))
            }
            Self::Fritz(listener, _path, verify) => {
                let (socket, _) = listener.accept().await?;
                if !verify(socket.as_raw_fd()) {
                    return Ok(None);
                }
                // Complete accept before Fritz asks the kernel for our peer
                // token. No metadata is sent until Fritz requests it.
                socket.writable().await?;
                socket.try_write(&[1])?;
                Ok(Some((Box::new(socket), Endpoint::Fritz)))
            }
        }
    }
}

impl Server {
    pub fn start(hub: Arc<Hub>, port: u16, signal: Option<Signal>) -> io::Result<(Self, u16)> {
        let socket = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, port))?;
        socket.set_nonblocking(true)?;
        let port = socket.local_addr()?.port();
        let server = Self::listen(hub, signal, || {
            Ok(Listener::Loopback(TcpListener::from_std(socket)?, port))
        })?;
        Ok((server, port))
    }

    pub fn fritz(
        hub: Arc<Hub>,
        path: PathBuf,
        signal: Signal,
        verify: extern "C" fn(i32) -> bool,
    ) -> io::Result<Self> {
        Self::listen(hub, Some(signal), || {
            // A crashed app can leave a socket behind. Only its next owner
            // may remove it, and only while holding the per-edition lock.
            let lock = std::fs::File::options()
                .create(true)
                .truncate(false)
                .write(true)
                .open(path.with_extension("lock"))?;
            lock.try_lock()?;
            if std::fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_socket()) {
                std::fs::remove_file(&path)?;
            }
            let listener = UnixListener::bind(&path)?;
            Ok(Listener::Fritz(
                listener,
                SocketPath { path, _lock: lock },
                verify,
            ))
        })
    }

    fn listen(
        hub: Arc<Hub>,
        signal: Option<Signal>,
        bind: impl FnOnce() -> io::Result<Listener>,
    ) -> io::Result<Self> {
        let runtime = Builder::new_current_thread()
            .enable_all()
            .max_blocking_threads(2)
            .build()?;
        let listener = {
            let _enter = runtime.enter();
            bind()?
        };
        let stop = CancellationToken::new();
        let shutdown = stop.clone();
        let thread = thread::Builder::new().name("Hancho HTTP".into()).spawn(move || {
            runtime.block_on(async move {
                let connections = Arc::new(Semaphore::new(32));
                loop {
                    tokio::select! {
                        biased;
                        _ = shutdown.cancelled() => break,
                        // In the CLI the session consumes notifications directly.
                        _ = hub.changed.notified(), if signal.is_some() => signal.as_ref().unwrap().send(),
                        socket = listener.accept() => {
                            let Ok(accepted) = socket else {
                                tokio::time::sleep(Duration::from_millis(100)).await;
                                continue;
                            };
                            let Some((socket, endpoint)) = accepted else { continue; };
                            let Ok(permit) = connections.clone().try_acquire_owned() else { continue; };
                            let hub = hub.clone();
                            tokio::spawn(async move {
                                let _permit = permit;
                                let service = service_fn(move |request| respond(hub.clone(), endpoint, request));
                                let connection = http1::Builder::new()
                                    .keep_alive(false)
                                    .max_headers(64)
                                    .max_header_size(16 * 1024)
                                    .max_buf_size(32 * 1024)
                                    .timer(TokioTimer::new())
                                    .header_read_timeout(READ_LIMIT)
                                    .serve_connection(TokioIo::new(socket), service);
                                // A final cap also covers a stalled socket after inference finished.
                                let _ = timeout(super::GENERATION_LIMIT + Duration::from_secs(60), connection).await;
                            });
                        }
                    }
                }
            });
            // Dropping this runtime closes all remaining HTTP connections.
        })?;
        Ok(Self {
            stop,
            thread: Some(thread),
        })
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.cancel();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn full(mime: &'static str, bytes: impl Into<Bytes>) -> HttpResponse {
    Response::builder()
        .header(CONTENT_TYPE, mime)
        .body(Full::new(bytes.into()).boxed_unsync())
        .unwrap()
}

fn json(value: Value) -> HttpResponse {
    full("application/json", value.to_string())
}

async fn respond(
    hub: Arc<Hub>,
    endpoint: Endpoint,
    request: Request<Incoming>,
) -> Result<HttpResponse, Infallible> {
    let path = request.uri().path();
    let protocol = if path.starts_with("/v1/") {
        Protocol::OpenAI
    } else if path == "/api/generate" {
        Protocol::Generate
    } else {
        Protocol::Chat
    };
    let mut response = match route(hub, endpoint, request, protocol).await {
        Ok(response) => response,
        Err(error) => {
            let mut response = json(error.json(protocol));
            *response.status_mut() = error.status;
            if error.status == StatusCode::SERVICE_UNAVAILABLE {
                response
                    .headers_mut()
                    .insert("retry-after", "1".parse().unwrap());
            } else if error.status == StatusCode::UNAUTHORIZED {
                response
                    .headers_mut()
                    .insert("www-authenticate", "Bearer".parse().unwrap());
            }
            response
        }
    };
    response
        .headers_mut()
        .insert("cache-control", "no-store".parse().unwrap());
    response
        .headers_mut()
        .insert("server", "Hancho".parse().unwrap());
    Ok(response)
}

async fn route(
    hub: Arc<Hub>,
    endpoint: Endpoint,
    request: Request<Incoming>,
    protocol: Protocol,
) -> Result<HttpResponse, Error> {
    let (parts, body) = request.into_parts();
    let headers = &parts.headers;
    let host = match endpoint {
        Endpoint::Loopback(port) => format!("127.0.0.1:{port}"),
        Endpoint::Fritz => "hancho".to_owned(),
    };
    if headers.contains_key(ORIGIN)
        || headers.get_all(HOST).iter().count() != 1
        || headers[HOST] != host
        || parts.uri.authority().is_some()
    {
        return Err(Error::new(
            StatusCode::FORBIDDEN,
            "forbidden",
            "Use the loopback URL from Hancho in a native client.",
        ));
    }
    let path = parts.uri.path();
    let (client, secret) = match endpoint {
        Endpoint::Fritz => match (&parts.method, path) {
            (&Method::GET, "/v1/models") => {
                return Ok(json(json!({"model":hub.model().map(|m| json!({
                    "id":m.id, "context":m.context, "supportsTools":m.tools
                }))})));
            }
            (&Method::POST, "/v1/chat/completions") => (super::FRITZ, None),
            _ => return Err(Error::missing()),
        },
        Endpoint::Loopback(_) => {
            let secret = headers
                .get(AUTHORIZATION)
                .filter(|_| headers.get_all(AUTHORIZATION).iter().count() == 1)
                .and_then(|auth| auth.to_str().ok())
                .and_then(|text| text.split_once(' '))
                .filter(|(scheme, _)| scheme.eq_ignore_ascii_case("Bearer"))
                .map(|(_, secret)| secret.as_bytes())
                .ok_or_else(Error::unauthorized)?;
            let client = hub.authenticate(secret).ok_or_else(Error::unauthorized)?;
            (client, Some(secret))
        }
    };
    let model = hub.model();
    match (&parts.method, path) {
        (&Method::HEAD, "/") => Ok(full("text/plain", "")),
        (&Method::GET, "/api/version") => Ok(json(
            json!({"version":concat!(env!("CARGO_PKG_VERSION"), "-hancho")}),
        )),
        (&Method::GET, "/v1/models") => Ok(json(json!({
            "object":"list","data":model.iter().map(|m| m.openai()).collect::<Vec<_>>()
        }))),
        (&Method::GET, "/v1/codex/models" | "/v1/codex/catalog") => Ok(json(json!({
            "models":model.iter().filter(|m| m.tools)
                .map(|m| m.codex(path == "/v1/codex/catalog")).collect::<Vec<_>>()
        }))),
        (&Method::GET, path) if path.starts_with("/v1/models/") => {
            let model = model
                .filter(|m| path.strip_prefix("/v1/models/") == Some(&m.id))
                .ok_or_else(Error::missing)?;
            Ok(json(model.openai()))
        }
        (&Method::GET, "/api/tags" | "/api/ps") => Ok(json(json!({
            "models":model.iter().map(|m| m.ollama(path == "/api/ps")).collect::<Vec<_>>()
        }))),
        (
            &Method::POST,
            "/v1/chat/completions"
            | "/v1/responses"
            | "/v1/codex/responses"
            | "/api/chat"
            | "/api/generate"
            | "/api/show",
        ) => {
            let mime = headers
                .get(CONTENT_TYPE)
                .and_then(|s| s.to_str().ok())
                .and_then(|s| s.split(';').next())
                .map(str::trim);
            if !mime.is_some_and(|m| m.eq_ignore_ascii_case("application/json")) {
                return Err(Error::new(
                    StatusCode::UNSUPPORTED_MEDIA_TYPE,
                    "content_type",
                    "Send application/json.",
                ));
            }
            let too_large = || {
                Error::new(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "request_too_large",
                    "Send at most 1 MiB of JSON.",
                )
            };
            if body.size_hint().lower() > MAX_BODY as u64 {
                return Err(too_large());
            }
            let bytes = timeout(READ_LIMIT, Limited::new(body, MAX_BODY).collect())
                .await
                .map_err(|_| {
                    Error::new(
                        StatusCode::REQUEST_TIMEOUT,
                        "timeout",
                        "Request body timed out.",
                    )
                })?
                .map_err(|_| too_large())?
                .to_bytes();
            if path == "/api/show" {
                if secret.and_then(|secret| hub.authenticate(secret)) != Some(client) {
                    return Err(Error::unauthorized());
                }
                let show: Show =
                    serde_json::from_slice(&bytes).map_err(|_| Error::bad("Supply a model ID."))?;
                if show.verbose {
                    return Err(Error::bad("Verbose GGUF metadata is unavailable."));
                }
                let model = hub
                    .model()
                    .filter(|m| m.id == show.model)
                    .ok_or_else(Error::missing)?;
                return Ok(json(model.show()));
            }
            // Compiling client schemas must not stall discovery, disconnect
            // handling or an unrelated stream on the HTTP event loop.
            let responses_api = path == "/v1/responses";
            let managed = path == "/v1/codex/responses";
            let (mut input, responses) = tokio::task::spawn_blocking(move || {
                if managed {
                    Responses::codex(&bytes).map(|(input, responses)| (input, Some(responses)))
                } else if responses_api {
                    Responses::parse(&bytes).map(|(input, responses)| (input, Some(responses)))
                } else {
                    Generation::parse(protocol, &bytes).map(|input| (input, None))
                }
            })
            .await
            .map_err(|_| Error::bad("Could not validate the request."))??;
            let model = model.ok_or_else(Error::missing)?;
            if managed {
                if !model.tools {
                    return Err(Error::bad("Load a model with tool calling in Hancho."));
                }
                // Resolve the profile alias against the model observed before
                // reading the body. Admission still checks the exact generation.
                if input.model == crate::codex::CURRENT {
                    input.model = model.id;
                }
            }
            generate(hub, client, model.generation, protocol, input, responses).await
        }
        _ => Err(Error::new(
            StatusCode::NOT_FOUND,
            "unknown_endpoint",
            "Use /v1/chat/completions, /v1/responses, /api/chat or /api/generate.",
        )),
    }
}

async fn generate(
    hub: Arc<Hub>,
    client: u64,
    generation: u64,
    protocol: Protocol,
    input: Generation,
    responses: Option<Responses>,
) -> Result<HttpResponse, Error> {
    let started = Instant::now();
    let created = OffsetDateTime::now_utc();
    let mut reply = Reply {
        protocol,
        stream: input.stream,
        usage: input.usage,
        model: input.model.clone(),
        id: format!("chatcmpl-{}", created.unix_timestamp_nanos()),
        created,
        started,
        sent_role: false,
        responses,
    };
    let mut call = hub.submit(client, generation, input)?;
    call.wait().await?;
    // Don't commit 200 or an assistant role until native prefill succeeds.
    let first = call.next().await;
    let mime = reply.mime();
    match first {
        Event::Failed(error) => return Err(error),
        Event::Complete(_) => return Ok(full(mime, reply.encode(first))),
        Event::Delta(_) => {}
    }
    let frames = stream::unfold(Some((reply, call, Some(first))), |state| async move {
        let (mut reply, mut call, first) = state?;
        let event = if let Some(event) = first {
            event
        } else {
            call.next().await
        };
        let finished = !matches!(event, Event::Delta(_));
        let data = Bytes::from(reply.encode(event));
        let next = if finished {
            None
        } else {
            Some((reply, call, None))
        };
        Some((Ok(Frame::data(data)), next))
    });
    Ok(Response::builder()
        .header(CONTENT_TYPE, mime)
        .body(StreamBody::new(frames).boxed_unsync())
        .unwrap())
}
