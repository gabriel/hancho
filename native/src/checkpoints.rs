//! Session-owned directory downloads from the shared, signed chat catalog.
use anyhow::{Result, ensure};
use fritz_gguf::download::{
    Shard, Verification, download_shards_with_verification, shards_present,
};
use serde::Deserialize;
use serde_json::Value;
use std::{
    ffi::{CString, c_char},
    fs,
    path::{Path, PathBuf},
    sync::LazyLock,
};

#[derive(Deserialize)]
pub(super) struct Checkpoint {
    id: String,
    repository: String,
    revision: String,
    files: Vec<File>,
    #[cfg(test)]
    context: Option<usize>,
}

#[derive(Deserialize)]
struct File {
    file: String,
    size: u64,
    sha256: String,
}

#[derive(Deserialize)]
pub(super) struct Inventory {
    checkpoints: Vec<Checkpoint>,
}

impl Default for Inventory {
    fn default() -> Self {
        Self {
            checkpoints: serde_json::from_str(model_catalog::CHECKPOINTS)
                .expect("shared checkpoint inventory"),
        }
    }
}

impl Inventory {
    pub(super) fn decode(data: &Value) -> Result<Self> {
        Ok(Self::deserialize(data)?)
    }

    pub(super) fn find(&self, id: &str) -> Option<&Checkpoint> {
        self.checkpoints.iter().find(|pin| pin.id == id)
    }
}

impl Checkpoint {
    fn shards(&self) -> Vec<Shard> {
        self.files
            .iter()
            .map(|part| Shard {
                file: part.file.clone(),
                source_file: part.file.clone(),
                size: part.size,
                sha256: part.sha256.clone(),
            })
            .collect()
    }

    pub(super) fn installed_path(&self, directory: &Path) -> Result<PathBuf> {
        let path = directory.join(&self.id);
        ensure!(
            path.symlink_metadata().is_ok_and(|m| m.is_dir())
                && shards_present(&path, &self.shards()),
            "This model is missing or incomplete. Download it in Local Models."
        );
        Ok(path)
    }

    pub(super) async fn download(
        &self,
        directory: &Path,
        emit: &(impl Fn(Value) + Sync),
    ) -> Result<()> {
        let path = directory.join(&self.id);
        fs::create_dir_all(&path)?;
        ensure!(
            path.symlink_metadata()?.is_dir(),
            "Choose a model folder without a symbolic link at the download destination."
        );
        // The downloader publishes the first weight last, after staging
        // every companion, and resumes interrupted files on the next try.
        download_shards_with_verification(
            &path,
            &self.repository,
            &self.revision,
            &self.shards(),
            Verification::SizeOnly,
            emit,
        )
        .await
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_checkpoints() -> *const c_char {
    static ROWS: LazyLock<CString> =
        LazyLock::new(|| CString::new(model_catalog::CHECKPOINTS).unwrap());
    ROWS.as_ptr()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChatOptions, Message, Request, Role, Session};
    use serde_json::json;

    #[test]
    fn pins_are_complete_and_disjoint_from_gguf() {
        let mut ids = std::collections::HashSet::new();
        let catalog = fritz_gguf::catalog::ChatCatalog::default();
        for pin in &Inventory::default().checkpoints {
            assert!(ids.insert(&pin.id) && catalog.find(&pin.id).is_err());
            assert!(
                pin.id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-.".contains(&b))
            );
            assert!(pin.id.starts_with("mlx-") || pin.id.starts_with("safetensors-"));
            assert_eq!(hex::decode(&pin.revision).unwrap().len(), 20);
            let mut names = std::collections::HashSet::new();
            for part in &pin.files {
                assert!(names.insert(part.file.as_str()));
                assert_eq!(
                    Path::new(&part.file).file_name().unwrap(),
                    part.file.as_str()
                );
                assert_eq!(hex::decode(&part.sha256).unwrap().len(), 32);
                assert!(part.size > 0);
            }
            assert!(pin.files[0].file.ends_with(".safetensors"));
            for name in ["config.json", "tokenizer.json", "tokenizer_config.json"] {
                assert!(names.contains(name));
            }
            assert!(
                names.contains("model.safetensors")
                    || names.contains("model.safetensors.index.json")
            );
        }
    }

    #[test]
    fn updated_inventory_replaces_the_bundled_downloads() {
        let mut pins: Vec<Value> = serde_json::from_str(model_catalog::CHECKPOINTS).unwrap();
        let mut pin = pins.remove(0);
        let old_id = pin["id"].take();
        pin["id"] = json!("mlx-added-after-release");
        let next = Inventory::decode(&json!({"checkpoints":[pin]})).unwrap();
        assert!(next.find(old_id.as_str().unwrap()).is_none());
        assert!(next.find("mlx-added-after-release").is_some());
        assert!(Inventory::decode(&json!({"models":[]})).is_err());
    }

    #[tokio::test]
    async fn checkpoint_requires_every_file_and_accepts_matching_sizes() {
        use sha2::{Digest, Sha256};
        let root = tempfile::tempdir().unwrap();
        let mut pin: Checkpoint = serde_json::from_value(json!({
            "id":"mlx-test","repository":"owner/test","revision":"a".repeat(40),"files":[]
        }))
        .unwrap();
        let folder = root.path().join(&pin.id);
        fs::create_dir(&folder).unwrap();
        for name in ["model.safetensors", "config.json", "tokenizer.json"] {
            pin.files.push(File {
                file: name.into(),
                size: 3,
                sha256: hex::encode(Sha256::digest(b"abc")),
            });
            assert!(pin.installed_path(root.path()).is_err());
            fs::write(folder.join(name), b"abc").unwrap();
        }
        assert_eq!(pin.installed_path(root.path()).unwrap(), folder);
        pin.download(root.path(), &|event| assert_eq!(event["total"], 9))
            .await
            .unwrap();
        fs::write(folder.join("config.json"), b"bad").unwrap();
        pin.download(root.path(), &|_| {}).await.unwrap();
        fs::write(folder.join("config.json"), b"shorter than expected").unwrap();
        assert!(pin.download(root.path(), &|_| {}).await.is_err());
        fs::write(folder.join("config.json"), b"abc").unwrap();
        let linked = root.path().join("linked");
        fs::create_dir(&linked).unwrap();
        std::os::unix::fs::symlink(&folder, linked.join(&pin.id)).unwrap();
        assert!(pin.installed_path(&linked).is_err());
        assert!(pin.download(&linked, &|_| {}).await.is_err());
    }

    #[tokio::test]
    #[ignore = "Downloads pinned Hugging Face snapshots and generates a short reply with each"]
    async fn download_and_chat() -> Result<()> {
        let mut session = Session::default();
        for pin in &Inventory::default().checkpoints {
            if let Ok(filter) = std::env::var("HANCHO_TEST_PIN")
                && !pin.id.contains(&filter)
            {
                continue;
            }
            let root = tempfile::tempdir()?;
            eprintln!("Downloading {}", pin.id);
            session
                .run(
                    Request::Download {
                        directory: root.path().to_owned(),
                        model: pin.id.clone(),
                    },
                    &|_| {},
                )
                .await?;
            let path = pin.installed_path(root.path())?;
            assert_eq!(
                json!(crate::mlx::inspect(&path)?.context),
                pin.context.unwrap()
            );
            let reply = session
                .chat(
                    root.path(),
                    &pin.id,
                    &[Message {
                        role: Role::User,
                        content: "What is 17 plus 25? Answer briefly.".into(),
                    }],
                    ChatOptions {
                        max_tokens: Some(32),
                        ..Default::default()
                    },
                    &|_| {},
                )
                .await?;
            eprintln!("{}: {}", pin.id, reply.text);
            assert!(!reply.text.trim().is_empty());
            session.unload();
        }
        Ok(())
    }
}
