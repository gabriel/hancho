//! A client for Hancho's existing loopback API. Keep the bearer key off
//! command lines and never send prompts through proxies or redirects.
use crate::{
    Connection,
    output::{Output, size, terminal},
};
use anyhow::{Context, Result, bail, ensure};
use fritz_gguf::chat::ChatTiming;
use hancho::{ChatOptions, Message, Reply, Usage};
use reqwest::{Response, header::CONTENT_TYPE};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

pub struct Client {
    http: reqwest::Client,
    host: String,
    secret: String,
}

impl Client {
    pub fn new(connection: Connection) -> Result<Self> {
        ensure!(
            connection.port != 0,
            "Use the port reported by 'hancho serve'."
        );
        Ok(Self {
            http: reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(Duration::from_secs(3))
                .timeout(Duration::from_secs(660))
                .build()?,
            host: format!("http://127.0.0.1:{}", connection.port),
            secret: connection.secret()?,
        })
    }

    async fn request(&self, path: &str, body: Option<Value>) -> Result<Response> {
        let url = format!("{}{path}", self.host);
        let builder = if let Some(body) = body {
            let bytes = serde_json::to_vec(&body)?;
            ensure!(
                bytes.len() <= 1_048_576,
                "Prompt exceeds the Local API’s 1 MiB request limit."
            );
            self.http
                .post(url)
                .header(CONTENT_TYPE, "application/json")
                .body(bytes)
        } else {
            self.http.get(url)
        };
        let builder = if path == "/api/chat" {
            builder
        } else {
            builder.timeout(Duration::from_secs(10))
        };
        let response = builder.bearer_auth(&self.secret).send().await
            .with_context(|| format!("Cannot reach {}. Enable Hancho’s Local API or run 'hancho serve' and check --port.", self.host))?;
        let status = response.status();
        if status.is_success() {
            return Ok(response);
        }
        if status.as_u16() == 401 {
            bail!("The Local API rejected this key. Check HANCHO_API_KEY or --key-file.");
        }
        if let Ok(body) = document(response).await
            && let Some(message) = body["error"].as_str()
        {
            bail!("Local API ({status}): {}", terminal(message));
        }
        bail!("Local API returned {status}.");
    }

    async fn resident(&self) -> Result<Option<Value>> {
        let mut data = document(self.request("/api/ps", None).await?).await?;
        let models = data["models"]
            .as_array_mut()
            .context("Expected a model list from Hancho.")?;
        ensure!(
            models.len() <= 1,
            "Expected a single resident Hancho model."
        );
        let model = models.pop();
        ensure!(
            model
                .as_ref()
                .is_none_or(|m| m["model"].as_str().is_some_and(|id| !id.is_empty())),
            "Missing running model ID."
        );
        Ok(model)
    }

    pub async fn require_model(&self, expected: Option<&str>) -> Result<String> {
        let resident = self
            .resident()
            .await?
            .context("No running model. Load a model in Hancho first.")?;
        let id = resident["model"]
            .as_str()
            .context("Missing running model ID.")?;
        ensure!(
            expected.is_none_or(|e| e == id),
            "The requested model is not running. Check 'hancho status'."
        );
        Ok(id.to_owned())
    }

    pub async fn status(&self, out: Output) -> Result<()> {
        let Some(mut model) = self.resident().await? else {
            if out.quiet && !out.json {
                return Ok(());
            }
            return out.result(
                &json!({"url":self.host,"model":null}),
                "Local API is running. No model loaded.",
            );
        };
        let show = document(
            self.request("/api/show", Some(json!({"model":model["model"]})))
                .await?,
        )
        .await?;
        model["capabilities"] = show["capabilities"].clone();
        let id = model["model"]
            .as_str()
            .context("Missing running model ID.")?;
        let context = model["context_length"]
            .as_u64()
            .context("Missing loaded context.")?;
        let bytes = model["size"].as_u64().context("Missing model size.")?;
        let tools = model["capabilities"]
            .as_array()
            .is_some_and(|a| a.iter().any(|s| s == "tools"));
        let text = if out.quiet {
            id.to_owned()
        } else {
            format!(
                "{id}  {}  {context} tokens  tools: {tools}\n{}",
                size(bytes),
                self.host
            )
        };
        out.result(&json!({"url":self.host,"model":model}), terminal(&text))
    }

    pub async fn reply(
        &self,
        id: &str,
        messages: &[Message],
        options: ChatOptions<'_>,
        stream: bool,
        delta: impl Fn(&str) -> Result<()>,
    ) -> Result<Reply> {
        let mut dialogue = Vec::with_capacity(messages.len() + 1);
        if let Some(system) = options.system {
            dialogue.push(json!({"role":"system","content":system}));
        }
        dialogue.extend(messages.iter().map(|m| json!(m)));
        let mut body = json!({"model":id,"messages":dialogue,"stream":stream});
        if let Some(limit) = options.max_tokens {
            body["options"] = json!({"num_predict":limit});
        }
        if let Some(effort) = options.effort {
            ensure!(
                effort == "none",
                "The Local API accepts only '--effort none'. Use 'hancho run' for other levels."
            );
            body["think"] = json!(false);
        }
        let start = Instant::now();
        let mut response = self.request("/api/chat", Some(body)).await?;
        let mut pending = Vec::new();
        let mut total = 0;
        let mut text = String::new();
        let mut first_text = None;
        while let Some(chunk) = response
            .chunk()
            .await
            .context("Interrupted response from Hancho.")?
        {
            total += chunk.len();
            ensure!(total <= 16 * 1024 * 1024, "Local API reply is too large.");
            // Frames can split a UTF-8 character or contain several records.
            for part in chunk.split_inclusive(|b| *b == b'\n') {
                pending.extend_from_slice(part);
                if !pending.ends_with(b"\n") {
                    continue;
                }
                let row: Value =
                    serde_json::from_slice(&pending).context("Invalid Local API stream.")?;
                pending.clear();
                if let Some(message) = row["error"].as_str() {
                    bail!("Local API: {}", terminal(message));
                }
                ensure!(row["model"] == id, "The running model changed.");
                let content = row["message"]["content"]
                    .as_str()
                    .context("Missing assistant message.")?;
                if !content.is_empty() {
                    first_text.get_or_insert_with(|| start.elapsed().as_secs_f64());
                    text.push_str(content);
                    if stream {
                        delta(content)?;
                    }
                }
                if row["done"] == true {
                    ensure!(!text.trim().is_empty(), "The model returned no text.");
                    let reason = row["done_reason"]
                        .as_str()
                        .context("Missing finish reason.")?;
                    ensure!(
                        matches!(reason, "length" | "stop"),
                        "Interrupted response from Hancho."
                    );
                    return Ok(Reply {
                        text,
                        truncated: reason == "length",
                        timing: ChatTiming {
                            elapsed: start.elapsed().as_secs_f64(),
                            first_text: first_text.filter(|_| stream),
                        },
                        usage: Usage {
                            input_tokens: row["prompt_eval_count"]
                                .as_u64()
                                .context("Missing input count.")?,
                            output_tokens: row["eval_count"]
                                .as_u64()
                                .context("Missing output count.")?,
                            cached_input_tokens: None,
                        },
                    });
                }
            }
        }
        bail!("Local API closed before completing the reply.");
    }
}

async fn document(mut response: Response) -> Result<Value> {
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        ensure!(
            bytes.len() + chunk.len() <= 1_048_576,
            "Local API response is too large."
        );
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).context("Invalid JSON from the Local API.")
}
