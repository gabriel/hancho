//! App-bundled snapshot pins. Signed GGUF feed replacements do not alter
//! these repositories, filenames or checksums.
use anyhow::{Result, ensure};
use fritz_gguf::download::{Shard, download_shards, shards_present};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    ffi::{CString, c_char},
    fs,
    path::{Path, PathBuf},
    sync::LazyLock,
};

#[derive(Deserialize, Serialize)]
pub(super) struct Checkpoint {
    id: String,
    repository: String,
    revision: String,
    #[serde(skip_serializing)]
    files: Vec<File>,
    #[serde(flatten)]
    details: serde_json::Map<String, Value>,
}

#[derive(Deserialize)]
struct File {
    file: String,
    size: u64,
    sha256: String,
}

static CHECKPOINTS: LazyLock<Vec<Checkpoint>> = LazyLock::new(|| {
    serde_json::from_str(include_str!("checkpoints.json")).expect("bundled checkpoint inventory")
});

pub(super) fn find(id: &str) -> Option<&'static Checkpoint> {
    CHECKPOINTS.iter().find(|pin| pin.id == id)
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

    fn row(&self) -> Value {
        let mut row = json!(self);
        row["file"] = json!(self.id);
        row["size"] = json!(self.files.iter().map(|part| part.size).sum::<u64>());
        row["shards"] = Value::Array(
            self.files
                .iter()
                .map(|part| json!({"file":format!("{}/{}",self.id,part.file),"size":part.size}))
                .collect(),
        );
        row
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
        // The downloader publishes the first weight last, after verifying
        // every companion, and resumes interrupted files on the next try.
        download_shards(
            &path,
            &self.repository,
            &self.revision,
            &self.shards(),
            emit,
        )
        .await
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn hancho_checkpoints() -> *const c_char {
    static ROWS: LazyLock<CString> = LazyLock::new(|| {
        let rows: Vec<_> = CHECKPOINTS.iter().map(Checkpoint::row).collect();
        CString::new(json!(rows).to_string()).unwrap()
    });
    ROWS.as_ptr()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChatOptions, Message, Request, Role, Session};

    #[test]
    fn pins_are_complete_and_disjoint_from_gguf() {
        let mut ids = std::collections::HashSet::new();
        let catalog = fritz_gguf::catalog::ChatCatalog::default();
        for pin in CHECKPOINTS.iter() {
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

    #[tokio::test]
    async fn checkpoint_requires_every_file_and_rechecks_existing_bytes() {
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
        assert_eq!(pin.row()["size"], 9);
        pin.download(root.path(), &|event| assert_eq!(event["total"], 9))
            .await
            .unwrap();
        fs::write(folder.join("config.json"), b"bad").unwrap();
        assert!(
            pin.download(root.path(), &|_| {})
                .await
                .unwrap_err()
                .to_string()
                .contains("checksum")
        );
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
        for pin in CHECKPOINTS.iter() {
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
                pin.details["context"]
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
