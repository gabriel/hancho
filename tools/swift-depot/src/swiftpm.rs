//! Keep the SwiftPM workspace format and native resolver boundary in one place.
//! The locked Git pins are sufficient to seed source checkouts. Only SwiftPM
//! gets to evaluate manifests and supply verified binary artifact records.
use crate::pins::{self, Pin};
use crate::store::{key, run};
use anyhow::{Context, Result, ensure};
use clap::Subcommand;
use serde_json::{Value, json};
use std::env;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

#[derive(Subcommand)]
pub enum Input {
    /// Restore an Xcode project's shared Package.resolved.
    Xcode {
        project: PathBuf,
        #[arg(long)]
        scheme: String,
    },
    /// Restore a standalone Package.swift with a sibling Package.resolved.
    Package { directory: PathBuf },
}

pub struct Graph {
    pub id: String,
    pub pins: Vec<Pin>,
    manifest: (PathBuf, Vec<u8>),
    resolved: (PathBuf, Vec<u8>),
}

impl Input {
    pub fn graph(&self) -> Result<Graph> {
        let (manifest, lockfile, scheme, version) = match self {
            Self::Xcode { project, scheme } => (
                project.join("project.pbxproj"),
                project.join("project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
                scheme.as_str(),
                Command::new("xcodebuild").arg("-version").output()?,
            ),
            Self::Package { directory } => (
                directory.join("Package.swift"),
                directory.join("Package.resolved"),
                "",
                Command::new("swift").arg("--version").output()?,
            ),
        };
        ensure!(
            version.status.success(),
            "could not determine the Swift toolchain"
        );
        let root = lockfile.parent().unwrap();
        let user = PathBuf::from(env::var_os("HOME").context("missing HOME")?);
        ensure!(
            env::var_os("SWIFTPM_MIRROR_CONFIG").is_none()
                && !root.join("configuration/mirrors.json").try_exists()?
                && !root
                    .join(".swiftpm/configuration/mirrors.json")
                    .try_exists()?
                && !user
                    .join(".swiftpm/configuration/mirrors.json")
                    .try_exists()?,
            "SwiftPM mirrors require native resolution"
        );
        let resolved =
            fs::read(&lockfile).with_context(|| format!("reading {}", lockfile.display()))?;
        let bytes =
            fs::read(&manifest).with_context(|| format!("reading {}", manifest.display()))?;
        let pins = pins::parse(&resolved)?;
        let id = key(&[
            b"graph",
            &bytes,
            &resolved,
            scheme.as_bytes(),
            &version.stdout,
            env::consts::ARCH.as_bytes(),
            env::var_os("TOOLCHAINS")
                .unwrap_or_default()
                .as_encoded_bytes(),
        ]);
        Ok(Graph {
            id,
            pins,
            manifest: (manifest, bytes),
            resolved: (lockfile, resolved),
        })
    }

    pub fn resolve(&self, packages: &Path) -> Result<()> {
        match self {
            Self::Xcode { project, scheme } => {
                let derived = tempfile::tempdir_in(packages.parent().unwrap())?;
                let mut xcode = Command::new("xcodebuild");
                xcode
                    .arg("-project")
                    .arg(project)
                    .arg("-scheme")
                    .arg(scheme)
                    .arg("-derivedDataPath")
                    .arg(derived.path())
                    .arg("-clonedSourcePackagesDirPath")
                    .arg(packages)
                    .args([
                        "-onlyUsePackageVersionsFromResolvedFile",
                        "-skipPackageUpdates",
                    ]);
                if env::var("GITHUB_ACTIONS").as_deref() == Ok("true") {
                    xcode.args(["-packageAuthorizationProvider", "netrc"]);
                }
                run(xcode.arg("-resolvePackageDependencies"))
            }
            Self::Package { directory } => run(Command::new("swift")
                .args(["package", "--package-path"])
                .arg(directory)
                .arg("--scratch-path")
                .arg(packages)
                .args(["--force-resolved-versions", "resolve"])),
        }
    }
}

impl Graph {
    pub fn unchanged(&self) -> Result<()> {
        for (file, expected) in [&self.manifest, &self.resolved] {
            ensure!(
                fs::read(file)? == *expected,
                "{} changed during restore",
                file.display()
            );
        }
        Ok(())
    }

    fn state(&self, artifacts: &[Value]) -> Value {
        let dependencies: Vec<_> = self.pins.iter().map(Pin::dependency).collect();
        json!({
            "version": 7,
            "object": { "dependencies": dependencies, "artifacts": artifacts, "prebuilts": [] }
        })
    }

    pub fn write_state(&self, staging: &Path, destination: &Path, records: &[Value]) -> Result<()> {
        let mut artifacts = records.to_vec();
        for record in &mut artifacts {
            let path = Path::new(record["path"].as_str().context("missing artifact path")?);
            ensure!(
                path.starts_with("artifacts")
                    && path.components().all(|c| matches!(c, Component::Normal(_))),
                "invalid cached artifact path"
            );
            ensure!(
                staging
                    .join(path)
                    .canonicalize()?
                    .starts_with(staging.join("artifacts")),
                "artifact outside private workspace"
            );
            record["path"] = json!(destination.join(path));
        }
        fs::write(
            staging.join("workspace-state.json"),
            serde_json::to_vec(&self.state(&artifacts))?,
        )?;
        Ok(())
    }

    pub fn read_state(&self, workspace: &Path) -> Result<Vec<Value>> {
        let mut actual: Value =
            serde_json::from_slice(&fs::read(workspace.join("workspace-state.json"))?)?;
        let mut artifacts = std::mem::take(
            actual
                .pointer_mut("/object/artifacts")
                .and_then(Value::as_array_mut)
                .context("invalid SwiftPM artifacts")?,
        );
        ensure!(
            actual == self.state(&[]),
            "SwiftPM workspace does not match the locked Git pins or supported v7 layout"
        );
        for record in &mut artifacts {
            let path = Path::new(record["path"].as_str().context("missing artifact path")?);
            let checksum = record["source"]["checksum"].as_str().unwrap_or_default();
            ensure!(
                record["source"]["type"] == "remote"
                    && checksum.len() == 64
                    && checksum.bytes().all(|b| b.is_ascii_hexdigit())
                    && path
                        .canonicalize()?
                        .starts_with(workspace.join("artifacts")),
                "expected a verified remote SwiftPM artifact"
            );
            record["path"] = json!(path.strip_prefix(workspace)?);
        }
        Ok(artifacts)
    }
}
