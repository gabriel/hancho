//! One optional MLX-LM process per resident model. Keep its pipes independent
//! of Tokio's reactor because Swift creates a fresh runtime for every turn.
use super::{ChatTiming, ContextOverflow, ModelMemory};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::Instant,
};
use tokio::sync::{Mutex, mpsc as events};

pub struct Bundle {
    pub path: PathBuf,
    pub architecture: String,
    pub context: u32,
    pub size: u64,
}

fn config(path: &Path) -> Result<Value> {
    let file = fs::File::open(path).with_context(|| format!("Missing {}", path.display()))?;
    ensure!(
        file.metadata()?.is_file() && file.metadata()?.len() <= 16 << 20,
        "Model configuration too large."
    );
    Ok(serde_json::from_reader(BufReader::new(file))?)
}

pub fn inspect(selected: &Path) -> Result<Bundle> {
    ensure!(selected.is_absolute(), "Choose a local model folder.");
    let path = if selected.is_dir() {
        selected
    } else {
        ensure!(
            selected.is_file() && selected.extension().is_some_and(|e| e == "safetensors"),
            "Choose a local Safetensors model or MLX folder."
        );
        selected.parent().context("Missing model folder.")?
    };
    // MLX-LM expands the entire weights path as a glob.
    ensure!(
        !path.to_string_lossy().contains(['*', '?', '[']),
        "Move the model to a folder without glob characters (* ? [)."
    );
    let cfg = config(&path.join("config.json"))?;
    ensure!(
        cfg["model_file"].is_null(),
        "Custom model code is unsupported."
    );
    let architecture = cfg["model_type"]
        .as_str()
        .filter(|s| !s.is_empty())
        .context("Missing model_type in config.json.")?
        .to_owned();
    let context = ["max_position_embeddings", "n_positions", "max_seq_len"]
        .iter()
        .find_map(|k| cfg[k].as_u64().or_else(|| cfg["text_config"][k].as_u64()))
        .and_then(|n| u32::try_from(n).ok())
        .filter(|n| *n > 1)
        .context("Missing or invalid context length in config.json.")?;
    ensure!(
        ["tokenizer.json", "tokenizer.model", "vocab.json"]
            .iter()
            .any(|f| path.join(f).is_file()),
        "Include the tokenizer in the model folder."
    );
    let mut weights = std::collections::BTreeSet::new();
    let mut size = 0u64;
    for entry in path.read_dir()? {
        let file = entry?.path();
        if let Some(name) = file.file_name().and_then(|s| s.to_str())
            && name.starts_with("model")
            && name.ends_with(".safetensors")
        {
            let meta = file.metadata()?;
            ensure!(
                meta.is_file() && meta.len() > 8,
                "Invalid Safetensors weights."
            );
            weights.insert(name.to_owned());
            size = size.checked_add(meta.len()).context("Model too large.")?;
        }
    }
    ensure!(
        !weights.is_empty()
            && (selected == path
                || selected
                    .file_name()
                    .and_then(|s| s.to_str())
                    .is_some_and(|s| weights.contains(s))),
        "Choose model.safetensors or a model shard in a complete MLX-LM folder."
    );
    let index = path.join("model.safetensors.index.json");
    if index.exists() || weights.len() > 1 || !weights.contains("model.safetensors") {
        let index = config(&index)?;
        let shards = index["weight_map"]
            .as_object()
            .context("Missing Safetensors weight map.")?
            .values()
            .map(|v| v.as_str().context("Invalid shard name."))
            .collect::<Result<std::collections::BTreeSet<_>>>()?;
        ensure!(
            shards
                .iter()
                .copied()
                .eq(weights.iter().map(String::as_str)),
            "Safetensors shards do not match the index. Check for missing or extra files."
        );
    }
    Ok(Bundle {
        path: path.to_owned(),
        architecture,
        context,
        size,
    })
}

const SETUP: &str = "Install mlx-lm 0.32.2 in ~/.hancho/mlx with uv venv ~/.hancho/mlx && uv pip install --python ~/.hancho/mlx/bin/python mlx-lm==0.32.2, or set HANCHO_MLX_PYTHON to an absolute interpreter path.";

struct Worker {
    child: Child,
    requests: mpsc::Sender<Value>,
    replies: events::Receiver<Value>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Worker {
    async fn start(path: &Path, context: u32, bytes: u64) -> Result<Self> {
        let python = env::var_os("HANCHO_MLX_PYTHON")
            .map(PathBuf::from)
            .or_else(|| std::env::home_dir().map(|p| p.join(".hancho/mlx/bin/python")))
            .filter(|p| p.is_absolute())
            .context(SETUP)?;
        let mut child = Command::new(python)
            .args(["-I", "-u", "-c", include_str!("mlx.py")])
            .arg(path)
            .arg(context.to_string())
            .arg(bytes.to_string())
            .env("HF_HUB_OFFLINE", "1")
            .env_remove("HANCHO_API_KEY")
            .env_remove("HANCHO_API_KEY_FILE")
            .env_remove("HF_TOKEN")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context(SETUP)?;
        let mut input = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        let (requests, rx) = mpsc::channel();
        let (tx, replies) = events::channel(32);
        let mut worker = Self {
            child,
            requests,
            replies,
        };
        std::thread::Builder::new().spawn(move || {
            for request in rx {
                if writeln!(input, "{request}").is_err() {
                    break;
                }
            }
        })?;
        std::thread::Builder::new().spawn(move || {
            for line in BufReader::new(output).lines().map_while(Result::ok) {
                let Ok(event) = serde_json::from_str(&line) else {
                    break;
                };
                if tx.blocking_send(event).is_err() {
                    break;
                }
            }
        })?;
        ensure!(
            worker.next().await?["ready"] == true,
            "MLX-LM did not load the model."
        );
        Ok(worker)
    }

    async fn next(&mut self) -> Result<Value> {
        let event = self
            .replies
            .recv()
            .await
            .context("MLX-LM stopped. Check model compatibility and available memory.")?;
        if let Some(error) = event["error"].as_str() {
            if error.contains("No module named") {
                bail!("{error}. {SETUP}");
            }
            bail!("MLX-LM: {error}");
        }
        Ok(event)
    }
}

pub(super) struct Model {
    worker: Mutex<Option<Worker>>,
    path: PathBuf,
    pub memory: ModelMemory,
}

impl Model {
    pub async fn load(bundle: &Bundle) -> Result<Self> {
        let context_tokens = bundle.context.min(super::ChatWindow::MAXIMUM as u32);
        let worker = Worker::start(&bundle.path, context_tokens, bundle.size).await?;
        Ok(Self {
            worker: Mutex::new(Some(worker)),
            path: bundle.path.clone(),
            memory: ModelMemory {
                weight_bytes: bundle.size,
                context_tokens,
                ..Default::default()
            },
        })
    }

    pub async fn timed_chat(
        &self,
        request: Value,
        emit: &impl Fn(Value),
    ) -> Result<(Value, ChatTiming)> {
        // Cancellation drops the live child with the future. Never let a
        // cancelled turn's unread deltas leak into the following request.
        let mut slot = self.worker.lock().await;
        let mut worker = match slot.take() {
            Some(worker) => worker,
            None => {
                Worker::start(
                    &self.path,
                    self.memory.context_tokens,
                    self.memory.weight_bytes,
                )
                .await?
            }
        };
        let start = Instant::now();
        let mut first_text = None;
        let mut content = String::new();
        worker.requests.send(request).context("MLX-LM stopped.")?;
        loop {
            let mut event = worker.next().await?;
            if let Some(text) = event["text"].as_str() {
                first_text.get_or_insert_with(|| start.elapsed().as_secs_f64());
                content.push_str(text);
                emit(json!({"type":"delta","text":text}));
            } else {
                *slot = Some(worker);
                if let Some(required) = event["required"].as_u64() {
                    return Err(ContextOverflow {
                        required_tokens: required as usize,
                    }
                    .into());
                }
                event["content"] = json!(content);
                return Ok((
                    event,
                    ChatTiming {
                        elapsed: start.elapsed().as_secs_f64(),
                        first_text,
                    },
                ));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChatOptions, Message, Request, Role, Session};

    #[tokio::test]
    async fn inspect_shards_as_one_model_and_reject_incomplete_bundles() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path();
        fs::write(
            path.join("config.json"),
            r#"{"model_type":"llama","max_position_embeddings":4096}"#,
        )
        .unwrap();
        let first = path.join("model-00001-of-00002.safetensors");
        let last = path.join("model-00002-of-00002.safetensors");
        fs::write(&first, [0; 20]).unwrap();
        fs::write(path.join("model.safetensors.index.json"),r#"{"weight_map":{"a":"model-00001-of-00002.safetensors","b":"model-00002-of-00002.safetensors"}}"#).unwrap();
        assert!(inspect(path).is_err());
        fs::write(path.join("tokenizer.json"), "{}").unwrap();
        assert!(inspect(&first).is_err());
        fs::write(&last, [0; 30]).unwrap();
        assert_eq!(inspect(path).unwrap().size, 50);
        let mut session = Session::default();
        session
            .run(Request::Inspect { model: last }, &|event| {
                assert_eq!(event["type"], "imported");
                assert_eq!(event["file"]["path"], json!(path));
                assert_eq!(event["file"]["context"], 4096);
            })
            .await
            .unwrap();
        fs::write(path.join("adapter.safetensors"), [0; 10]).unwrap();
        assert!(inspect(&path.join("adapter.safetensors")).is_err());
        fs::write(
            path.join("config.json"),
            r#"{"model_type":"llama","max_position_embeddings":4096,"model_file":"custom.py"}"#,
        )
        .unwrap();
        assert!(inspect(path).is_err());
    }

    #[tokio::test]
    #[ignore = "Set HANCHO_MLX_PYTHON to a Python environment with mlx-lm 0.32.2"]
    async fn mlx_chat_with_plain_and_quantized_safetensors() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        assert!(
            Command::new(env::var_os("HANCHO_MLX_PYTHON").unwrap())
                .args(["-I", "Tests/Clients/tiny_mlx.py"])
                .arg(root)
                .status()
                .unwrap()
                .success()
        );
        let mut session = Session::default();
        for file in ["plain/model.safetensors", "quantized"] {
            let path = root.join(file);
            let id = path.to_str().unwrap();
            let memory = session
                .prepare(root, id, &|event| {
                    if event["type"] == "loaded" {
                        assert!(
                            event["modelID"]
                                .as_str()
                                .unwrap()
                                .starts_with("safetensors-")
                        );
                        assert_eq!(event["toolCalling"], false);
                    }
                })
                .await
                .unwrap();
            assert_eq!(memory.context_tokens, 128);
            let mut messages = vec![Message {
                role: Role::User,
                content: "hello".into(),
            }];
            let generation = session.generation;
            for _ in 0..2 {
                let stream = std::sync::Mutex::new(String::new());
                let reply = session
                    .chat(
                        root,
                        id,
                        &messages,
                        ChatOptions {
                            max_tokens: Some(4),
                            ..Default::default()
                        },
                        &|event| {
                            if let Some(text) = event["text"].as_str() {
                                stream.lock().unwrap().push_str(text);
                            }
                        },
                    )
                    .await
                    .unwrap();
                assert_eq!(reply.text, stream.into_inner().unwrap());
                assert_eq!(reply.usage.output_tokens, 4);
                assert!(reply.truncated);
                messages.push(Message {
                    role: Role::Assistant,
                    content: reply.text,
                });
                messages.push(Message {
                    role: Role::User,
                    content: "hello".into(),
                });
            }
            assert!(
                session
                    .chat(
                        root,
                        id,
                        &messages,
                        ChatOptions {
                            max_tokens: Some(128),
                            ..Default::default()
                        },
                        &|_| {}
                    )
                    .await
                    .is_err()
            );
            assert_eq!(session.generation, generation);
            session.unload();
            assert!(session.loaded.is_none());
        }
    }
}
