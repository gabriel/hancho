//! Persistent data is published by rename. Never lend Git alternates, hard
//! links, or writable symlinks into the cache to SwiftPM or a build script.
use anyhow::{Context, Result, ensure};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use walkdir::WalkDir;

pub fn run(command: &mut Command) -> Result<()> {
    let program = command.get_program().to_string_lossy().into_owned();
    let status = command
        .stdout(Stdio::from(std::io::stderr()))
        .status()
        .with_context(|| format!("starting {program}"))?;
    ensure!(status.success(), "{program} failed ({status})");
    Ok(())
}

pub fn lock(path: &Path) -> Result<File> {
    let file = File::options().create(true).append(true).open(path)?;
    file.lock()?;
    Ok(file)
}

pub fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    ensure!(
        from.symlink_metadata()?.is_dir(),
        "expected directory {}",
        from.display()
    );
    ensure!(!to.try_exists()?, "destination exists: {}", to.display());
    // macOS cp -c uses clonefile on APFS and falls back to private copies
    // across volumes. Preserve executable bits and framework symlinks.
    let mut cp = Command::new("/bin/cp");
    #[cfg(target_os = "macos")]
    cp.arg("-c");
    run(cp.arg("-Rp").arg(from).arg(to))
        .with_context(|| format!("copying {} to {}", from.display(), to.display()))
}

fn field(hash: &mut Sha256, data: &[u8]) {
    hash.update((data.len() as u64).to_be_bytes());
    hash.update(data);
}

pub fn key(parts: &[&[u8]]) -> String {
    let mut hash = Sha256::new();
    field(&mut hash, b"swift-depot-cache-v1");
    for part in parts {
        field(&mut hash, part);
    }
    format!("{:x}", hash.finalize())
}

pub fn digest(root: &Path) -> Result<String> {
    ensure!(
        root.symlink_metadata()?.is_dir(),
        "expected directory {}",
        root.display()
    );
    let canonical = root.canonicalize()?;
    let mut hash = Sha256::new();
    for entry in WalkDir::new(root).min_depth(1).sort_by_file_name() {
        let entry = entry?;
        let relative = entry.path().strip_prefix(root)?;
        // Git rewrites the index stat cache after a clone. Include the actual
        // files, HEAD, objects and config, independent of index timestamps.
        // Xcode also creates empty .swiftpm/xcode directories. Every
        // descendant is still hashed by its full relative path.
        if entry.file_type().is_dir()
            || (relative == Path::new(".git/index") && entry.file_type().is_file())
        {
            continue;
        }
        field(&mut hash, relative.as_os_str().as_encoded_bytes());
        let metadata = entry.metadata()?;
        if metadata.is_symlink() {
            hash.update(b"L");
            let target = fs::read_link(entry.path())?;
            ensure!(
                target.is_relative() && entry.path().canonicalize()?.starts_with(&canonical),
                "link escapes package: {}",
                entry.path().display()
            );
            field(&mut hash, target.as_os_str().as_encoded_bytes());
        } else {
            ensure!(
                metadata.is_file(),
                "unsupported file {}",
                entry.path().display()
            );
            hash.update(b"F");
            hash.update((metadata.permissions().mode() & 0o111).to_be_bytes());
            hash.update(metadata.len().to_be_bytes());
            std::io::copy(&mut File::open(entry.path())?, &mut hash)?;
        }
    }
    Ok(format!("{:x}", hash.finalize()))
}

pub fn verify(tree: &Path, expected: &str) -> Result<()> {
    let actual = digest(tree).with_context(|| format!("verifying {}", tree.display()))?;
    ensure!(actual == expected, "content changed in {}", tree.display());
    Ok(())
}
