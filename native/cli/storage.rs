use crate::{
    catalog::{Artifact, Catalog, import_hash},
    output::{Output, Progress, size, terminal},
};
use anyhow::{Context, Result, bail, ensure};
use fritz_gguf::{download::hash_prefix, storage};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{self, IsTerminal, Write},
    os::unix::fs::MetadataExt,
    path::Path,
};
use xattr::FileExt;

/// Only catalog filenames and content-addressed imports can be managed.
/// Arbitrary paths are accepted for inference and inspection only.
fn managed(catalog: &Catalog, dir: &Path, id: &str) -> Result<Vec<Artifact>> {
    if let Some(hash) = import_hash(id) {
        let file = format!("{id}.gguf");
        let size = dir
            .join(&file)
            .symlink_metadata()
            .context("Missing Hugging Face import.")?
            .len();
        return Ok(vec![Artifact {
            file,
            size,
            sha256: hash.into(),
        }]);
    }
    Ok(catalog.find(id)?.files().to_vec())
}

fn regular(path: &Path, part: &Artifact) -> Result<()> {
    let meta = path
        .symlink_metadata()
        .with_context(|| format!("Missing model file: {}", path.display()))?;
    ensure!(
        meta.is_file(),
        "Expected a regular file at {}. Links are not supported.",
        path.display()
    );
    ensure!(
        meta.len() == part.size,
        "Wrong size for {}. Expected {} bytes, found {}.",
        part.file,
        part.size,
        meta.len()
    );
    Ok(())
}

const VERIFIED: &str = "dev.fritz.Hancho.verified-sha256";

fn stamp(handle: &File, part: &Artifact) -> Result<Value> {
    let meta = handle.metadata()?;
    ensure!(meta.len() == part.size, "Wrong size for {}", part.file);
    Ok(json!({
        "size": meta.len(),
        "mtime_ns": meta.mtime() * 1_000_000_000 + meta.mtime_nsec(),
        "sha256": part.sha256.to_ascii_lowercase(),
    }))
}

fn cached(handle: &File) -> Option<Value> {
    serde_json::from_slice(&handle.get_xattr(VERIFIED).ok()??).ok()
}

async fn check(dir: &Path, parts: &[Artifact], reuse: bool) -> Result<()> {
    for part in parts {
        let path = dir.join(&part.file);
        regular(&path, part)?;
        let handle = storage::use_file(&path)?;
        let expected = stamp(&handle, part)?;
        if reuse && cached(&handle).as_ref() == Some(&expected) {
            continue;
        }
        let mut hash = Sha256::new();
        hash_prefix(&handle, part.size, &mut hash).await?;
        if !hex::encode(hash.finalize()).eq_ignore_ascii_case(&part.sha256) {
            let _ = handle.remove_xattr(VERIFIED);
            bail!(
                "{} failed SHA-256 verification. Check the file before retrying.",
                part.file
            );
        }
        ensure!(
            stamp(&handle, part)? == expected,
            "{} changed during verification",
            part.file
        );
        let _ = handle.set_xattr(VERIFIED, expected.to_string().as_bytes());
    }
    Ok(())
}

pub async fn pull(catalog: &Catalog, dir: &Path, id: &str, out: Output) -> Result<()> {
    let model = catalog.find(id)?;
    let path = dir.join(&model.weights.file);
    let progress = Progress::new(out);
    for part in model.files() {
        let target = dir.join(&part.file);
        if target.symlink_metadata().is_ok() {
            regular(&target, part)?;
        }
    }
    if model.installed(dir) {
        progress.event(&json!({"type":"progress","status":"checking","total":model.weights.size}));
        check(dir, model.files(), true).await?;
    } else {
        catalog
            .pins
            .find(id)?
            .download(dir, &|event| progress.event(&event))
            .await?;
    }
    drop(progress);
    ensure!(
        model.installed(dir),
        "Incomplete download. Retry 'hancho pull {id}'."
    );
    out.result(
        &json!({"id":id,"path":path,"size":model.weights.size,"installed":true}),
        format_args!(
            "Ready: {id} ({})\n{}",
            size(model.weights.size),
            path.display()
        ),
    )
}

pub async fn verify(catalog: &Catalog, dir: &Path, id: &str, out: Output) -> Result<()> {
    let parts = managed(catalog, dir, id)?;
    check(dir, &parts, false).await?;
    out.result(
        &json!({"id":id,"files":parts,"verified":true}),
        format_args!("Verified {id} (SHA-256)."),
    )
}

pub fn remove(catalog: &Catalog, dir: &Path, id: &str, yes: bool, out: Output) -> Result<()> {
    let parts = managed(catalog, dir, id)?;
    for part in &parts {
        regular(&dir.join(&part.file), part)?;
    }
    if !yes {
        ensure!(
            !out.json && io::stdin().is_terminal() && io::stderr().is_terminal(),
            "Removal needs confirmation. Pass --yes to delete the model files."
        );
        let total: u64 = parts.iter().map(|p| p.size).sum();
        eprint!(
            "Permanently delete {id} ({}) from {}? [y/N] ",
            size(total),
            terminal(&dir.display().to_string())
        );
        io::stderr().flush()?;
        let mut answer = String::new();
        io::stdin().read_line(&mut answer)?;
        if !matches!(answer.trim().to_lowercase().as_str(), "y" | "yes") {
            bail!("Cancelled.");
        }
    }
    delete(dir, &parts)?;
    out.result(
        &json!({"id":id,"removed":true}),
        format_args!("Removed {id}."),
    )
}

fn delete(dir: &Path, parts: &[Artifact]) -> Result<()> {
    // Coordinate with fritz-gguf downloads, storage moves and resident models.
    // Obtain every lock before unlinking even the entry shard.
    let _directory = storage::lock(&dir.join(".fritz-storage-use.lock"), true)?;
    let mut handles = Vec::new();
    for part in parts {
        let path = dir.join(&part.file);
        regular(&path, part)?;
        let handle = File::open(&path)?;
        handle
            .try_lock()
            .with_context(|| format!("{} is in use. Unload the model first.", part.file))?;
        handles.push((path, handle));
    }
    for (path, handle) in &handles {
        let file = handle.metadata()?;
        let current = path.symlink_metadata()?;
        ensure!(
            current.is_file() && file.dev() == current.dev() && file.ino() == current.ino(),
            "Model files changed. Check the model folder and try again."
        );
        fs::remove_file(path).with_context(|| format!("Could not remove {}", path.display()))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn part(file: &str) -> Artifact {
        Artifact {
            file: file.into(),
            size: 3,
            sha256: hex::encode(Sha256::digest(b"abc")),
        }
    }

    #[tokio::test]
    async fn pull_reuses_verification_attribute_but_explicit_verify_always_reads() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let parts = [part("a.gguf")];
        let path = dir.join("a.gguf");
        fs::write(&path, b"xyz").unwrap();
        let handle = File::open(&path).unwrap();
        let record = stamp(&handle, &parts[0]).unwrap();
        handle
            .set_xattr(VERIFIED, record.to_string().as_bytes())
            .unwrap();
        check(dir, &parts, true).await.unwrap();
        assert!(check(dir, &parts, false).await.is_err());
        assert!(cached(&handle).is_none());
    }

    #[tokio::test]
    async fn hashes_all_shards_and_rejects_symlinks() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let parts = [part("a.gguf"), part("b.gguf")];
        fs::write(dir.join("a.gguf"), b"abc").unwrap();
        fs::write(dir.join("b.gguf"), b"abc").unwrap();
        check(dir, &parts, true).await.unwrap();
        fs::write(dir.join("b.gguf"), b"xyz").unwrap();
        assert!(check(dir, &parts, true).await.is_err());
        fs::remove_file(dir.join("b.gguf")).unwrap();
        std::os::unix::fs::symlink("a.gguf", dir.join("b.gguf")).unwrap();
        assert!(check(dir, &parts, true).await.is_err());
        assert!(delete(dir, &parts).is_err());
        assert!(dir.join("a.gguf").exists());
    }

    #[test]
    fn removing_a_split_model_checks_all_locks_before_removing_anything() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let parts = [part("a.gguf"), part("b.gguf")];
        for part in &parts {
            fs::write(dir.join(&part.file), b"abc").unwrap();
        }
        let loaded = storage::use_file(&dir.join("b.gguf")).unwrap();
        assert!(delete(dir, &parts).is_err());
        assert!(dir.join("a.gguf").exists());
        drop(loaded);
        delete(dir, &parts).unwrap();
        assert!(parts.iter().all(|p| !dir.join(&p.file).exists()));
    }
}
