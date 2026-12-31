//! In-process Rust inference for local Hugging Face and MLX checkpoints.
use super::{ChatTiming, ContextOverflow, ModelMemory};
use anyhow::{Context, Result, bail, ensure};
use nuvec_lm::{
    Batcher, BatcherOptions, FinishReason, GenerateOptions, LocalModel, RenderOptions, TextStream,
};
use serde_json::{Value, json};
use std::{
    fs,
    io::BufReader,
    path::{Path, PathBuf},
    time::Instant,
};
use tokio::sync::{mpsc, oneshot};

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
        ["tokenizer.json", "tiktoken.model"]
            .iter()
            .any(|f| path.join(f).is_file()),
        "Include tokenizer.json or tiktoken.model in the model folder."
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
        "Choose model.safetensors or a model shard in a complete model folder."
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

const PREFILL: usize = 512;

struct Turn {
    request: Value,
    events: mpsc::Sender<Result<Event>>,
}

enum Event {
    Delta(String),
    Done(Value),
}

// Swift creates a new Tokio runtime on each call. Keep the model and its
// Metal work on one native thread, independent of the caller's executor.
pub(super) struct Model {
    requests: Option<std::sync::mpsc::Sender<Turn>>,
    thread: Option<std::thread::JoinHandle<()>>,
    pub memory: ModelMemory,
}

impl Drop for Model {
    fn drop(&mut self) {
        self.requests.take();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn open(path: &Path, context_tokens: u32) -> Result<(LocalModel, ModelMemory)> {
    let metal = nuvec_core::metal::device_info()
        .context("MLX models require Metal.")?
        .recommended_working_set;
    let budget = metal.saturating_sub((4 << 30).max(metal / 4));
    let estimate = nuvec_lm::footprint_with(
        path.to_str().context("Invalid model path.")?,
        (context_tokens as usize).min(4096),
        &GenerateOptions {
            prefill_step: PREFILL,
            ..Default::default()
        },
    )?;
    ensure!(
        estimate.total <= budget,
        "The model exceeds the Metal memory budget. Choose a smaller model."
    );
    let model = LocalModel::open(path)?;
    model
        .template()?
        .context("The tokenizer needs a chat template.")?;
    Ok((
        model,
        ModelMemory {
            weight_bytes: estimate.weights,
            context_tokens,
            ..Default::default()
        },
    ))
}

impl Model {
    pub async fn load(bundle: &Bundle) -> Result<Self> {
        let context = bundle.context.min(super::ChatWindow::MAXIMUM as u32);
        let path = bundle.path.clone();
        let (requests, turns) = std::sync::mpsc::channel::<Turn>();
        let (ready, loaded) = oneshot::channel();
        let thread = std::thread::Builder::new()
            .name("hancho-mlx".into())
            .stack_size(8 << 20)
            .spawn(move || {
                let (model, memory) = match open(&path, context) {
                    Ok(loaded) => loaded,
                    Err(error) => {
                        let _ = ready.send(Err(error));
                        return;
                    }
                };
                if ready.send(Ok(memory)).is_ok() {
                    for turn in turns {
                        let result = generate(&model, context as usize, &turn);
                        let _ = turn.events.blocking_send(result.map(Event::Done));
                    }
                }
                drop(model);
                nuvec_core::memory::clear_cache();
            })?;
        // Install the join guard before waiting so cancellation also releases
        // the weights before another backend can start loading.
        let mut model = Self {
            requests: Some(requests),
            thread: Some(thread),
            memory: ModelMemory::default(),
        };
        model.memory = loaded.await.context("MLX model loading stopped.")??;
        Ok(model)
    }

    pub async fn timed_chat(
        &self,
        request: Value,
        emit: &impl Fn(Value),
    ) -> Result<(Value, ChatTiming)> {
        let start = Instant::now();
        let mut first_text = None;
        let (events, mut rx) = mpsc::channel(32);
        self.requests
            .as_ref()
            .unwrap()
            .send(Turn { request, events })
            .map_err(|_| anyhow::anyhow!("MLX stopped. Reload the model."))?;
        let mut content = String::new();
        while let Some(event) = rx.recv().await {
            match event? {
                Event::Delta(text) => {
                    first_text.get_or_insert_with(|| start.elapsed().as_secs_f64());
                    content.push_str(&text);
                    emit(json!({"type":"delta","text":text}));
                }
                Event::Done(mut result) => {
                    result["content"] = json!(content);
                    return Ok((
                        result,
                        ChatTiming {
                            elapsed: start.elapsed().as_secs_f64(),
                            first_text,
                        },
                    ));
                }
            }
        }
        bail!("MLX generation stopped. Reload the model.")
    }
}

fn generate(model: &LocalModel, context: usize, turn: &Turn) -> Result<Value> {
    let messages = nuvec_io::json::parse(&serde_json::to_vec(&turn.request["messages"])?)?;
    let options = RenderOptions::new()
        .generation_prompt(true)
        .arg("enable_thinking", nuvec_io::json::Json::Bool(false));
    let ids = model
        .template()?
        .context("Missing chat template.")?
        .encode(
            model.tokenizer(),
            messages.as_array().context("Missing messages.")?,
            &options,
        )?;
    let input_tokens = ids.len();
    let max_tokens = turn.request["limit"]
        .as_u64()
        .context("Missing output limit.")? as usize;
    let required_tokens = input_tokens + max_tokens;
    if required_tokens > context {
        return Err(ContextOverflow { required_tokens }.into());
    }
    let options = GenerateOptions {
        max_tokens,
        prefill_step: PREFILL,
        ..Default::default()
    };
    let mut decoder = TextStream::new(model.tokenizer(), &options);
    // Step through prompt chunks as well as generated tokens so Stop also
    // interrupts long prefills. No state is shared between different clients.
    let mut batch = Batcher::new(
        model.model(),
        BatcherOptions {
            max_batch: 1,
            shared_prefixes: 0,
            ..Default::default()
        },
    )?;
    batch.submit(ids, options)?;
    let mut output_tokens = 0;
    let delta = |text: String| {
        if !text.is_empty() {
            let _ = turn.events.blocking_send(Ok(Event::Delta(text)));
        }
    };
    while batch.is_busy() && !turn.events.is_closed() {
        for event in batch.step() {
            match event {
                nuvec_lm::Event::Token { token, .. } => {
                    output_tokens += 1;
                    delta(decoder.push(token));
                }
                nuvec_lm::Event::Finished { reason, .. } => {
                    let truncated = match reason {
                        FinishReason::Length => true,
                        FinishReason::EndOfSequence | FinishReason::Stop(_) => false,
                        FinishReason::Error(error) => return Err(error.into()),
                        FinishReason::CacheFull => {
                            bail!("Not enough memory for this conversation. Try a shorter prompt.")
                        }
                        FinishReason::Cancelled => bail!("Generation stopped."),
                        _ => bail!("Unexpected MLX generation result."),
                    };
                    delta(decoder.finish());
                    return Ok(
                        json!({"input_tokens":input_tokens,"cached_input_tokens":0,"output_tokens":output_tokens,"truncated":truncated}),
                    );
                }
            }
        }
    }
    bail!("Generation stopped.")
}

/// One Llama layer with zero residual updates and tied embeddings. Greedy
/// decoding repeats the final template byte, exercising the real output head.
#[cfg(test)]
pub(crate) fn fixture(path: &Path, quantized: bool) {
    use nuvec_core::{Array, DType, Quant, ops};
    fs::create_dir_all(path).unwrap();
    let mut cfg = json!({"model_type":"llama","hidden_size":64,"num_hidden_layers":1,
        "intermediate_size":128,"num_attention_heads":4,"num_key_value_heads":4,
        "rms_norm_eps":1e-5,"vocab_size":256,"max_position_embeddings":128,
        "tie_word_embeddings":true,"eos_token_id":255});
    if quantized {
        cfg["quantization"] = json!({"group_size":64,"bits":4});
    }
    fs::write(path.join("config.json"), cfg.to_string()).unwrap();
    let vocab = ('!'..='~')
        .map(|c| (c.to_string(), json!(c as u32)))
        .collect::<serde_json::Map<_, _>>();
    fs::write(
        path.join("tokenizer.json"),
        json!({
            "pre_tokenizer":{"type":"ByteLevel","add_prefix_space":false,"use_regex":true},
            "model":{"type":"BPE","vocab":vocab,"merges":[]}
        })
        .to_string(),
    )
    .unwrap();
    fs::write(path.join("tokenizer_config.json"), "{}").unwrap();
    fs::write(
        path.join("chat_template.jinja"),
        "{% for m in messages %}{{ m.content }}{% endfor %}X",
    )
    .unwrap();
    let mut tensors = Vec::new();
    for name in [
        "model.norm",
        "model.layers.0.input_layernorm",
        "model.layers.0.post_attention_layernorm",
    ] {
        tensors.push((format!("{name}.weight"), ops::ones([64], DType::F32)));
    }
    let mut embedding = vec![0f32; 256 * 64];
    embedding[b'X' as usize * 64] = 1.;
    let mut matrix = |name: &str, w: Array| {
        if quantized {
            let q = w.quantize(Quant::affine(64, 4));
            tensors.push((format!("{name}.weight"), q.weight));
            tensors.push((format!("{name}.scales"), q.scales));
            tensors.push((format!("{name}.biases"), q.biases.unwrap()));
        } else {
            tensors.push((format!("{name}.weight"), w));
        }
    };
    matrix(
        "model.embed_tokens",
        Array::from_slice(&embedding, [256, 64]),
    );
    for (projection, shape) in [
        ("self_attn.q_proj", [64, 64]),
        ("self_attn.k_proj", [64, 64]),
        ("self_attn.v_proj", [64, 64]),
        ("self_attn.o_proj", [64, 64]),
        ("mlp.gate_proj", [128, 64]),
        ("mlp.up_proj", [128, 64]),
        ("mlp.down_proj", [64, 128]),
    ] {
        matrix(
            &format!("model.layers.0.{projection}"),
            ops::zeros(shape, DType::F32),
        );
    }
    let weights = tensors
        .iter()
        .map(|(name, w)| (name.as_str(), w))
        .collect::<Vec<_>>();
    nuvec_io::save_safetensors(path.join("model.safetensors"), &weights, &[]).unwrap();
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
    async fn cancelling_mid_stream_keeps_the_next_turn_independent() {
        let tmp = tempfile::tempdir().unwrap();
        fixture(tmp.path(), true);
        let model = Model::load(&inspect(tmp.path()).unwrap()).await.unwrap();
        let request = |limit: usize| {
            json!({
                "messages":[{"role":"user","content":"hello"}],"limit":limit
            })
        };
        // A single slot forces the worker to notice the dropped reader
        // before it can enqueue the rest of this reply.
        let (events, mut rx) = mpsc::channel(1);
        model
            .requests
            .as_ref()
            .unwrap()
            .send(Turn {
                request: request(64),
                events,
            })
            .unwrap();
        assert!(matches!(rx.recv().await, Some(Ok(Event::Delta(_)))));
        drop(rx);
        let (reply, _) = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            model.timed_chat(request(2), &|_| {}),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(reply["content"], "XX");
        assert_eq!(reply["output_tokens"], 2);
    }

    #[tokio::test]
    async fn mlx_chat_with_plain_and_quantized_safetensors() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        fixture(&root.join("plain"), false);
        fixture(&root.join("quantized"), true);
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
                assert_eq!(reply.text, "XXXX");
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

#[cfg(test)]
#[tokio::test]
#[ignore = "Set HANCHO_TEST_MLX to a local mlx-community/Qwen3-0.6B-4bit snapshot"]
async fn mlx_qwen_chat() {
    let path = std::env::var("HANCHO_TEST_MLX").unwrap();
    let mut session = crate::Session::default();
    let reply = session
        .chat(
            Path::new(&path),
            &path,
            &[crate::Message {
                role: crate::Role::User,
                content: "What is 17 + 25? Reply with just the number.".into(),
            }],
            crate::ChatOptions {
                max_tokens: Some(32),
                ..Default::default()
            },
            &|_| {},
        )
        .await
        .unwrap();
    eprintln!("MLX reply: {}", reply.text);
    assert!(reply.text.contains("42"));
}
