//! Extract just the display fields used by the guide from the embedded GGUF catalog.
use fritz_gguf::catalog::CHAT_MODELS;
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
struct GuideModel {
    #[serde(rename(deserialize = "size"))]
    bytes: u64,
    #[serde(rename(deserialize = "memory_gb"))]
    memory: u32,
    name: String,
    #[serde(rename(deserialize = "context"))]
    tokens: u32,
}

fn main() -> anyhow::Result<()> {
    let mut models: Vec<GuideModel> = serde_json::from_slice(CHAT_MODELS.to_bytes())?;
    models.sort_by_key(|model| (model.memory, model.bytes));
    println!("{}", serde_json::to_string_pretty(&models)?);
    Ok(())
}
