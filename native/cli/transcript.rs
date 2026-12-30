//! Optional, private CLI transcripts. Never open Hancho's chat database.
use anyhow::{Context, Result, ensure};
use hancho::{Message, Role};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};

const MAX_FILE: usize = 8 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Transcript {
    version: u8,
    pub model: String,
    pub system: Option<String>,
    pub messages: Vec<Message>,
}

pub struct Save {
    path: PathBuf,
    last: Option<Vec<u8>>,
}

fn read(path: &Path) -> Result<Option<Vec<u8>>> {
    let metadata = match path.symlink_metadata() {
        Ok(meta) => meta,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    ensure!(
        metadata.is_file(),
        "Choose a regular session file. Links are not supported."
    );
    let mut bytes = Vec::new();
    File::open(path)?
        .take(MAX_FILE as u64 + 1)
        .read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= MAX_FILE, "Session file exceeds 8 MiB.");
    Ok(Some(bytes))
}

impl Transcript {
    pub fn open(
        model: String,
        system: Option<String>,
        path: Option<PathBuf>,
    ) -> Result<(Self, Option<Save>)> {
        let empty = Self {
            version: 1,
            model,
            system,
            messages: Vec::new(),
        };
        let Some(path) = path else {
            return Ok((empty, None));
        };
        let path = std::path::absolute(path)?;
        let last = read(&path)?;
        let transcript = if let Some(bytes) = &last {
            let chat: Self =
                serde_json::from_slice(bytes).context("Expected a Hancho CLI session file.")?;
            ensure!(
                chat.version == 1
                    && chat.messages.len().is_multiple_of(2)
                    && chat.messages.iter().enumerate().all(|(i, m)| {
                        (m.role == Role::User) == i.is_multiple_of(2)
                            && !m.content.trim().is_empty()
                    }),
                "Invalid or incomplete Hancho session."
            );
            ensure!(
                chat.model == empty.model,
                "This session belongs to a different model."
            );
            ensure!(
                empty.system.is_none() || empty.system == chat.system,
                "The session already has different system instructions."
            );
            chat
        } else {
            ensure!(
                path.parent().is_some_and(Path::is_dir),
                "The session directory does not exist."
            );
            empty
        };
        Ok((transcript, Some(Save { path, last })))
    }

    pub fn save(&self, target: &mut Option<Save>) -> Result<()> {
        let Some(Save { path, last }) = target else {
            return Ok(());
        };
        let bytes = serde_json::to_vec_pretty(self)?;
        ensure!(bytes.len() <= MAX_FILE, "Session would exceed 8 MiB.");
        let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        file.write_all(&bytes)?;
        if last.is_some() {
            let lock = fs::File::open(&*path)?;
            lock.try_lock().context("Session is in use.")?;
            ensure!(
                read(path)? == *last,
                "Session changed on disk. Reopen it before continuing."
            );
            file.persist(&*path)
                .context("Could not replace session file.")?;
        } else {
            file.persist_noclobber(&*path)
                .context("Could not create session file.")?;
        }
        *last = Some(bytes);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn saved_sessions_are_private_model_bound_and_never_clobber_edits() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("chat.json");
        let open = |id: &str| Transcript::open(id.into(), None, Some(path.clone()));
        let (chat, mut file) = open("one").unwrap();
        assert!(!path.exists());
        chat.save(&mut file).unwrap();
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o077, 0);
        assert!(open("two").is_err());
        fs::write(&path, "unrelated").unwrap();
        assert!(chat.save(&mut file).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "unrelated");
        assert!(open("one").is_err());
        fs::remove_file(&path).unwrap();
        symlink("missing", &path).unwrap();
        assert!(open("one").is_err());
    }
}
