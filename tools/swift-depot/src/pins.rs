use crate::store::{copy_tree, digest, key, lock, run, verify};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::fs;
use std::path::Path;
use std::process::Command;

#[derive(Deserialize)]
struct Resolved {
    version: u32,
    pins: Vec<Pin>,
}

#[derive(Deserialize)]
pub struct Pin {
    pub identity: String,
    kind: String,
    location: String,
    state: State,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct State {
    revision: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    branch: Option<String>,
}

pub fn parse(bytes: &[u8]) -> Result<Vec<Pin>> {
    let Resolved { version, mut pins } = serde_json::from_slice(bytes)?;
    ensure!(
        matches!(version, 2 | 3),
        "unsupported Package.resolved version {version}"
    );
    let mut seen = BTreeSet::new();
    for pin in &pins {
        let id = &pin.identity;
        ensure!(seen.insert(id), "duplicate Swift package identity {id}");
        ensure!(
            pin.kind == "remoteSourceControl",
            "{id}: only remote Git pins are supported"
        );
        let url = pin
            .location
            .strip_prefix("https://")
            .context("expected an HTTPS Git URL")?;
        ensure!(
            url.contains('/')
                && !url.starts_with('/')
                && url
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"./_-:".contains(&b)),
            "{id}: unsupported Git URL"
        );
        ensure!(
            !id.is_empty()
                && !id.starts_with('.')
                && !id.contains(':')
                && id == &pin.name().to_ascii_lowercase(),
            "{id}: expected the lowercase repository name"
        );
        let revision = &pin.state.revision;
        ensure!(
            revision.len() == 40 && revision.bytes().all(|b| b.is_ascii_hexdigit()),
            "{id}: expected a full pinned Git commit"
        );
        ensure!(
            pin.state.version.is_none() || pin.state.branch.is_none(),
            "{id}: cannot pin both a version and branch"
        );
    }
    pins.sort_by(|a, b| a.identity.cmp(&b.identity));
    Ok(pins)
}

impl Pin {
    pub fn name(&self) -> &str {
        let name = self.location.rsplit('/').next().unwrap();
        name.strip_suffix(".git").unwrap_or(name)
    }

    // SwiftPM's checkout name preserves the case of the URL, e.g. Sparkle.
    pub fn dependency(&self) -> Value {
        json!({
            "basedOn": null,
            "packageRef": { "identity": self.identity, "kind": self.kind,
                            "location": self.location, "name": self.name() },
            "state": { "name": "sourceControlCheckout", "checkoutState": self.state },
            "subpath": self.name()
        })
    }

    fn fetch(&self, dir: &Path) -> Result<()> {
        let revision = self.state.revision.as_str();
        let git = |args: &[&str]| {
            let mut cmd = Command::new("git");
            cmd.current_dir(dir)
                .env("GIT_TERMINAL_PROMPT", "0")
                .env_remove("GIT_DIR")
                .env_remove("GIT_WORK_TREE")
                .env_remove("GIT_INDEX_FILE")
                .env_remove("GIT_OBJECT_DIRECTORY")
                .env_remove("GIT_ALTERNATE_OBJECT_DIRECTORIES")
                .args([
                    "-c",
                    "core.hooksPath=/dev/null",
                    "-c",
                    "fetch.fsckObjects=true",
                ])
                .args(args);
            cmd
        };
        fs::create_dir(dir)?;
        run(&mut git(&["init", "--quiet", "--template="]))?;
        run(&mut git(&["remote", "add", "origin", &self.location]))?;
        run(&mut git(&[
            "fetch",
            "--quiet",
            "--depth=1",
            "--no-tags",
            "--no-write-fetch-head",
            "origin",
            revision,
        ]))?;
        // A reflog embeds local identity and wall time, making refetches
        // of the same commit disagree after a partial cache eviction.
        run(&mut git(&[
            "-c",
            "core.logAllRefUpdates=false",
            "checkout",
            "--quiet",
            "--detach",
            revision,
        ]))?;
        ensure!(
            fs::read_to_string(dir.join(".git/HEAD"))?.trim() == revision,
            "Git did not check out {revision}"
        );
        let files = git(&["ls-files", "--stage", "-z"]).output()?;
        ensure!(files.status.success(), "could not inspect Git checkout");
        ensure!(
            !files
                .stdout
                .split(|&byte| byte == 0)
                .any(|line| line.starts_with(b"160000 ")),
            "submodules require native SwiftPM"
        );
        ensure!(dir.join("Package.swift").is_file(), "missing Package.swift");
        Ok(())
    }

    pub fn install(&self, sources: &Path, checkouts: &Path, offline: bool) -> Result<String> {
        let revision = self.state.revision.as_str();
        let id = key(&[b"source", self.location.as_bytes(), revision.as_bytes()]);
        let entry = sources.join(&id);
        if !entry.try_exists()? {
            ensure!(!offline, "missing source in offline mode");
            let _lock = lock(&sources.join(format!("{id}.lock")))?;
            if !entry.try_exists()? {
                eprintln!(
                    "swift-depot: fetching {} @ {}",
                    self.identity,
                    &revision[..12]
                );
                let temp = tempfile::tempdir_in(sources)?;
                let tree = temp.path().join("tree");
                self.fetch(&tree)?;
                fs::write(temp.path().join("sha256"), digest(&tree)?)?;
                fs::rename(temp.path(), &entry)?;
            }
        }
        let expected = fs::read_to_string(entry.join("sha256"))?;
        let private = checkouts.join(self.name());
        copy_tree(&entry.join("tree"), &private)?;
        verify(&private, &expected)
            .with_context(|| format!("invalid cache entry {}", entry.display()))?;
        Ok(expected)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pin() -> Value {
        json!({
            "kind":"remoteSourceControl", "identity":"foo", "location":"https://example.invalid/Foo.git",
            "state":{"revision":"a".repeat(40), "branch":"main"}
        })
    }

    #[test]
    fn branch_pins_keep_the_revision_and_url_case() {
        let lock = json!({"version":2, "pins":[pin()]});
        let pins = parse(lock.to_string().as_bytes()).unwrap();
        let dependency = pins[0].dependency();
        assert_eq!(dependency["subpath"], "Foo");
        assert_eq!(dependency["state"]["checkoutState"], pin()["state"]);
    }

    #[test]
    fn reject_ambiguous_or_unsupported_inputs_before_fetching() {
        for (field, value) in [
            ("kind", json!("registry")),
            ("identity", json!("../foo")),
            ("location", json!("file:///Foo")),
            ("location", json!("https://secret@example.invalid/Foo")),
            ("state", json!({"revision":"main"})),
            (
                "state",
                json!({"revision":"a".repeat(40), "branch":"main", "version":"1.0.0"}),
            ),
        ] {
            let mut invalid = pin();
            invalid[field] = value;
            let lock = json!({"version":3, "pins":[invalid]});
            assert!(parse(lock.to_string().as_bytes()).is_err(), "{field}");
        }
        for invalid in [
            json!({"version":3, "pins":[pin(),pin()]}),
            json!({"version":1, "pins":[pin()]}),
        ] {
            assert!(parse(invalid.to_string().as_bytes()).is_err());
        }
    }
}
