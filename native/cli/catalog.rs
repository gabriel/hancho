//! The CLI can reuse a newer signed app catalog, but never opens the chat
//! database, reads Keychain or refreshes the catalog in the background.
use crate::output::Output;
use anyhow::{Context, Result, bail, ensure};
use base64::prelude::*;
use fritz_gguf::catalog::{BUNDLED_VERSION, CHAT_MODELS, ChatCatalog, MAX_BYTES};
use model_catalog::updates::{self, Feed};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::{
    env, fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

#[derive(Clone, Serialize, Deserialize)]
pub struct Artifact {
    pub file: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Serialize, Deserialize)]
pub struct Model {
    pub id: String,
    pub name: String,
    pub repository: String,
    pub family: String,
    pub context: usize,
    pub architecture: String,
    #[serde(flatten)]
    pub weights: Artifact,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shards: Vec<Artifact>,
    #[serde(flatten)]
    pub info: Map<String, Value>,
}

impl Model {
    pub fn files(&self) -> &[Artifact] {
        if self.shards.is_empty() {
            std::slice::from_ref(&self.weights)
        } else {
            &self.shards
        }
    }

    pub fn installed(&self, dir: &Path) -> bool {
        self.files().iter().all(|part| {
            dir.join(&part.file)
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && m.len() == part.size)
        })
    }

    pub fn resident_bytes(&self) -> u64 {
        let disk = self
            .info
            .get("disk_backed_weight_bytes")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        self.weights.size.saturating_sub(disk)
    }

    pub fn estimated_ram(&self) -> u64 {
        let cache = self
            .info
            .get("kv_cache_estimate")
            .and_then(|kv| kv["standard_bytes"].as_u64())
            .unwrap_or(0);
        self.resident_bytes().saturating_add(cache)
    }

    pub fn label(&self) -> &str {
        self.info
            .get("display_name")
            .and_then(Value::as_str)
            .unwrap_or(&self.name)
    }

    pub fn quant(&self) -> &str {
        self.info
            .get("quantization")
            .and_then(Value::as_str)
            .unwrap_or("-")
    }

    pub fn score(&self) -> Option<f64> {
        self.info.get("model_specs")?["catalog_score"]["points"].as_f64()
    }
}

pub struct Catalog {
    pub models: Vec<Model>,
    pub pins: ChatCatalog,
    version: u64,
}

impl Catalog {
    pub fn open(out: Output) -> Result<Self> {
        let path = cache_path()?;
        match read_cache(&path, out) {
            Ok(Some(catalog)) => return Ok(catalog),
            Ok(None) => {}
            Err(error) => out.warn(format_args!(
                "Cannot read the saved catalog ({error}). Using the bundled catalog."
            )),
        }
        Self::bundled()
    }

    fn bundled() -> Result<Self> {
        Ok(Self {
            models: serde_json::from_slice(CHAT_MODELS.to_bytes())?,
            pins: ChatCatalog::default(),
            version: BUNDLED_VERSION,
        })
    }

    fn signed(bytes: &[u8]) -> Result<Option<Self>> {
        let mut update = match updates::verify(bytes, Feed::Hancho, BUNDLED_VERSION) {
            Ok(update) => update,
            // A later app release may already include this update.
            Err("Stale catalog version") => return Ok(None),
            Err(reason) => bail!("{reason}"),
        };
        let models = serde_json::from_value(update.data["models"].take())?;
        let mut pins = ChatCatalog::default();
        let version = pins.apply(bytes)?;
        ensure!(update.version == version, "Inconsistent catalog versions.");
        Ok(Some(Self {
            models,
            pins,
            version,
        }))
    }

    pub fn find(&self, id: &str) -> Result<&Model> {
        self.models
            .iter()
            .find(|m| m.id == id)
            .context("Unknown model ID. Use 'hancho search' or 'hancho list' to find the exact ID.")
    }

    /// A local path is always explicit. Never fall back from a missing path
    /// to a different model or silently start a network download.
    pub fn resolve(&self, dir: &Path, id: &str) -> Result<String> {
        if let Some(path) = local_path(dir, id)? {
            return Ok(path);
        }
        let model = self.find(id)?;
        ensure!(
            model.installed(dir),
            "Missing or incomplete model. Run 'hancho pull {id}' or check --models-dir."
        );
        Ok(model.id.clone())
    }

    /// A fixed, thinking-off template needs no override for --effort none.
    /// Configurable templates still get their exact catalog settings.
    pub fn effort<'a>(&self, id: &str, requested: Option<&'a str>) -> Result<Option<&'a str>> {
        let Some(level) = requested else {
            return Ok(None);
        };
        if Path::new(id).is_absolute() {
            ensure!(
                level == "none",
                "This local model has no configured thinking levels."
            );
            return Ok(None);
        }
        let pin = self.pins.find(id)?;
        if pin.thinking(requested).is_ok() {
            return Ok(requested);
        }
        if level == "none" && pin.thinking(None)?["disable_thinking"] == true {
            return Ok(None);
        }
        bail!("Unsupported reasoning level. Check 'hancho show {id}' or omit --effort.");
    }
}

pub fn import_hash(id: &str) -> Option<&str> {
    id.strip_prefix("hf-")
        .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

pub fn local_path(dir: &Path, id: &str) -> Result<Option<String>> {
    let path = if import_hash(id).is_some() {
        dir.join(format!("{id}.gguf"))
    } else if Path::new(id)
        .extension()
        .is_some_and(|e| e == "safetensors")
        || (id.contains('/') && Path::new(id).is_dir())
    {
        let bundle = hancho::mlx::inspect(&std::path::absolute(id)?)?;
        return Ok(Some(
            bundle
                .path
                .into_os_string()
                .into_string()
                .map_err(|_| anyhow::anyhow!("Invalid model path."))?,
        ));
    } else if Path::new(id)
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("gguf"))
    {
        std::path::absolute(id)?
    } else {
        return Ok(None);
    };
    ensure!(path.is_file(), "GGUF file not found: {}", path.display());
    Ok(Some(
        path.into_os_string()
            .into_string()
            .map_err(|_| anyhow::anyhow!("Invalid GGUF path."))?,
    ))
}

fn app_value(key: &str) -> Option<String> {
    let exe = env::current_exe().ok()?.canonicalize().ok()?;
    let helpers = exe.parent()?;
    if !helpers.ends_with("Contents/Helpers") {
        return None;
    }
    let info = helpers.parent()?.join("Info.plist");
    let result = Command::new("/usr/bin/plutil")
        .args(["-extract", key, "raw", "-o", "-"])
        .arg(info)
        .env_remove("HANCHO_API_KEY")
        .output()
        .ok()?;
    let id = String::from_utf8(result.stdout).ok()?.trim().to_string();
    (result.status.success() && id.starts_with("dev.fritz.Hancho") && !id.contains('/'))
        .then_some(id)
}

pub fn model_preference() -> Option<PathBuf> {
    let bundle = app_value("CFBundleIdentifier").unwrap_or_else(|| "dev.fritz.Hancho".into());
    let result = Command::new("/usr/bin/defaults")
        .args(["read", &bundle, "modelsDirectory"])
        .env_remove("HANCHO_API_KEY")
        .output()
        .ok()?;
    let mut name = String::from_utf8(result.stdout).ok()?;
    if name.ends_with('\n') {
        name.pop();
    }
    let dir = PathBuf::from(name);
    (result.status.success() && dir.is_absolute()).then_some(dir)
}

fn cache_path() -> Result<PathBuf> {
    let data = match env::var_os("HANCHO_DATA_DIR") {
        Some(path) => PathBuf::from(path),
        None => env::home_dir()
            .context("Set HANCHO_DATA_DIR to choose a catalog cache directory.")?
            .join("Library/Application Support/Hancho"),
    };
    let id = app_value("HanchoDataIdentifier").unwrap_or_else(|| "dev.fritz.Hancho".into());
    Ok(data.join(format!("{id}-model-catalog-v2.signed")))
}

fn read_cache(path: &Path, out: Output) -> Result<Option<Catalog>> {
    match path.symlink_metadata() {
        Ok(meta) => ensure!(meta.is_file(), "Expected a regular catalog file."),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let mut bytes = Vec::new();
    fs::File::open(path)?
        .take(MAX_BYTES as u64 + 1)
        .read_to_end(&mut bytes)?;
    // A damaged cache has no authenticated version. A later update can
    // replace it, but never overwrite an unreadable path or a symlink.
    match Catalog::signed(&bytes) {
        Ok(catalog) => Ok(catalog),
        Err(error) => {
            out.warn(format_args!("Ignoring an invalid saved catalog ({error})."));
            Ok(None)
        }
    }
}

pub async fn update(out: Output) -> Result<()> {
    let path = cache_path()?;
    let mut response = reqwest::Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(30))
        .build()?
        .get("https://hancho.app/catalog/v2.sqlite")
        .send()
        .await
        .context("Could not reach the Hancho model catalog.")?;
    ensure!(
        response.status() == reqwest::StatusCode::OK,
        "Catalog returned HTTP {}.",
        response.status()
    );
    let header = response
        .headers()
        .get("x-catalog-signature")
        .context("Missing catalog signature.")?;
    let mut bytes = BASE64_STANDARD
        .decode(header.as_bytes())
        .context("Invalid catalog signature.")?;
    ensure!(bytes.len() == 64, "Invalid catalog signature.");
    while let Some(chunk) = response.chunk().await? {
        ensure!(
            bytes.len() + chunk.len() <= MAX_BYTES,
            "Model catalog exceeds the size limit."
        );
        bytes.extend_from_slice(&chunk);
    }
    let next = Catalog::signed(&bytes)?;
    let previous = read_cache(&path, out)?.map_or(BUNDLED_VERSION, |c| c.version);
    let version = next.map_or(BUNDLED_VERSION, |c| c.version);
    ensure!(
        version >= previous,
        "A newer signed catalog is already installed."
    );
    if version > previous {
        let parent = path.parent().context("Missing catalog directory.")?;
        fs::create_dir_all(parent)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        file.write_all(&bytes)?;
        file.persist(path)
            .context("Could not save the model catalog.")?;
    }
    let action = if version > previous {
        "Updated to"
    } else {
        "Already using"
    };
    out.result(
        &json!({"version":version,"updated":version>previous}),
        format_args!("{action} catalog {version}."),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_corrupt_cache_is_recoverable_but_linked_files_are_protected() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cache");
        let out = Output {
            quiet: true,
            json: false,
        };
        assert!(read_cache(&path, out).unwrap().is_none());
        fs::write(&path, "damaged").unwrap();
        assert!(read_cache(&path, out).unwrap().is_none());
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(read_cache(&link, out).is_err());
        fs::remove_file(&path).unwrap();
        assert!(read_cache(&link, out).is_err());
    }

    #[test]
    fn inventory_matches_runtime_and_rejects_unsigned_data() {
        let catalog = Catalog::bundled().unwrap();
        assert!(!catalog.models.is_empty());
        for model in &catalog.models {
            let pin = catalog.pins.find(&model.id).unwrap();
            assert_eq!(pin.file, model.weights.file);
            assert_eq!(
                model.files().iter().map(|p| p.size).sum::<u64>(),
                model.weights.size
            );
        }
        assert!(Catalog::signed(CHAT_MODELS.to_bytes()).is_err());
    }

    #[test]
    fn reasoning_levels_preserve_model_specific_settings() {
        let catalog = Catalog::bundled().unwrap();
        assert_eq!(
            catalog.effort("qwen3-0.6b-q4_k_m", Some("none")).unwrap(),
            None
        );
        assert_eq!(
            catalog
                .effort("inkling-2-mini-ud-iq3_xxs", Some("none"))
                .unwrap(),
            Some("none")
        );
        assert!(catalog.effort("qwen3-0.6b-q4_k_m", Some("high")).is_err());
        assert!(catalog.effort("/models/chat.gguf", Some("high")).is_err());
    }
}
