//! User-level Codex configuration, separate from the inference protocol.
//! The caller supplies a Keychain client ID. No credentials enter this module.
use crate::Emit;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    ffi::c_void,
    fs::{self, DirBuilder},
    io::{ErrorKind, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    slice,
};
use tempfile::NamedTempFile;
use toml_edit::{DocumentMut, Item, Table};

pub(crate) const CURRENT: &str = "hancho-current";
const MODIFIED: &str = "This Codex provider or profile has been repurposed. Disconnect and connect again to add a separate entry.";
const WRITE: &str = "Couldn’t update Codex settings. Check that your Codex folder is writable.";
const INVALID: &str = "Couldn’t read config.toml. Check your Codex configuration and try again.";

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Connection {
    directory: PathBuf,
    command: PathBuf,
    port: u16,
    provider: String,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Action {
    Plan,
    Connect,
    Check,
    Repair,
}

#[derive(Deserialize)]
struct Request {
    action: Action,
    client: u64,
    directory: PathBuf,
    command: PathBuf,
    port: u16,
    connection: Option<Connection>,
}

fn title(provider: &str) -> String {
    match provider.strip_prefix("hancho-") {
        Some(index) => format!("Hancho {index}"),
        None => "Hancho".to_owned(),
    }
}

impl Connection {
    fn settings(&self, client: u64) -> Value {
        let base = self.base();
        json!({
            "name": title(&self.provider), "base_url": base,
            "model_catalog_url": format!("{base}/catalog"),
            "wire_api": "responses",
            "auth": {
                "command": self.command,
                "args": ["--codex-key", client.to_string()]
            }
        })
    }

    fn base(&self) -> String {
        format!("http://127.0.0.1:{}/v1/codex", self.port)
    }

    // Only the two destinations and the credential source bind a key to a
    // provider. Codex owns names, timeouts, retries and other preferences.
    fn accepts_key(&self, entry: &Item, client: u64) -> bool {
        let Some(auth) = entry.get("auth") else {
            return false;
        };
        let Some(args) = auth.get("args").and_then(Item::as_array) else {
            return false;
        };
        let base = self.base();
        entry.get("base_url").and_then(Item::as_str) == Some(&base)
            && entry.get("model_catalog_url").and_then(Item::as_str)
                == Some(&format!("{base}/catalog"))
            && auth.get("command").and_then(Item::as_str) == self.command.to_str()
            && args
                .iter()
                .map(|v| v.as_str())
                .eq([Some("--codex-key"), Some(client.to_string().as_str())])
            && entry.get("env_key").is_none()
            && entry.get("experimental_bearer_token").is_none()
            && entry
                .get("requires_openai_auth")
                .is_none_or(|v| v.as_bool() == Some(false))
    }

    fn table(&self, client: u64) -> Result<Table> {
        Ok(toml_edit::ser::to_document(&self.settings(client))
            .context(WRITE)?
            .into_table())
    }

    // Only fill gaps in a recognizable registration. Validate the result
    // against the old receipt before changing the port or helper location.
    fn repair_provider(&self, entry: &mut Item, client: u64, new: &Self) -> Result<bool> {
        if self == new && self.accepts_key(entry, client) && entry.get("name").is_some() {
            return Ok(false);
        }
        ensure!(
            entry.get("auth").and_then(|a| a.get("args")).is_some()
                || (entry.get("base_url").is_some() && entry.get("model_catalog_url").is_some()),
            "{MODIFIED}"
        );
        let expected = self.table(client)?;
        let provider = entry.as_table_like_mut().context(MODIFIED)?;
        for key in ["name", "base_url", "model_catalog_url", "auth"] {
            if !provider.contains_key(key) {
                provider.insert(key, expected[key].clone());
            }
        }
        let auth = entry["auth"].as_table_like_mut().context(MODIFIED)?;
        for key in ["command", "args"] {
            if !auth.contains_key(key) {
                auth.insert(key, expected["auth"][key].clone());
            }
        }
        ensure!(self.accepts_key(entry, client), "{MODIFIED}");
        update(&mut entry["base_url"], &new.base())?;
        update(
            &mut entry["model_catalog_url"],
            &format!("{}/catalog", new.base()),
        )?;
        update(
            &mut entry["auth"]["command"],
            new.command.to_str().context(INVALID)?,
        )?;
        Ok(true)
    }

    fn insert(&self, doc: &mut DocumentMut, client: u64) -> Result<()> {
        let providers = doc.entry("model_providers").or_insert_with(|| {
            let mut t = Table::new();
            t.set_implicit(true);
            Item::Table(t)
        });
        providers
            .as_table_like_mut()
            .context(INVALID)?
            .insert(&self.provider, Item::Table(self.table(client)?));
        Ok(())
    }

    // Append an independent section so even a missing final newline, CRLF,
    // comments and the relative order of other providers survive round trips.
    fn section(&self, client: u64) -> Result<String> {
        let mut doc = DocumentMut::new();
        self.insert(&mut doc, client)?;
        Ok(format!("\n{doc}"))
    }

    fn profile(&self) -> String {
        format!(
            "model_provider = \"{}\"\nmodel = \"{CURRENT}\"\n",
            self.provider
        )
    }
}

// Never replace a symlink, a linked dotfile or an unexpected type. Recheck
// each original immediately before publishing an atomic same-directory file.
fn read(path: &Path) -> Result<Option<String>> {
    let meta = match path.symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        other => other.context(INVALID)?,
    };
    ensure!(
        meta.is_file() && meta.nlink() == 1,
        "Hancho needs regular, unlinked Codex configuration files."
    );
    Ok(Some(fs::read_to_string(path).context(INVALID)?))
}

fn replace(path: &Path, old: Option<&str>, new: Option<&str>) -> Result<()> {
    if old == new {
        return Ok(());
    }
    let mut tmp = NamedTempFile::new_in(path.parent().context(WRITE)?).context(WRITE)?;
    if let Some(contents) = new {
        tmp.write_all(contents.as_bytes()).context(WRITE)?;
        if old.is_some() {
            let mode = path.metadata().context(WRITE)?.permissions().mode();
            ensure!(mode & 0o200 != 0, "{WRITE}");
            tmp.as_file()
                .set_permissions(fs::Permissions::from_mode(mode & 0o777))
                .context(WRITE)?;
        }
        tmp.as_file().sync_all().context(WRITE)?;
    }
    ensure!(
        read(path)?.as_deref() == old,
        "Codex settings changed while connecting. Try again."
    );
    if new.is_none() {
        fs::remove_file(path).context(WRITE)?;
    } else if old.is_none() {
        tmp.persist_noclobber(path).context(WRITE)?;
    } else {
        tmp.persist(path).context(WRITE)?;
    }
    Ok(())
}

fn profile_path(directory: &Path, name: &str) -> PathBuf {
    directory.join(format!("{name}.config.toml"))
}

fn available(directory: &Path, doc: &DocumentMut) -> Result<String> {
    let providers = doc.get("model_providers").and_then(Item::as_table_like);
    for n in 1..=100 {
        let name = if n == 1 {
            "hancho".to_owned()
        } else {
            format!("hancho-{n}")
        };
        let display_name = title(&name);
        let taken = providers.is_some_and(|p| {
            p.iter().any(|(id, entry)| {
                id == name
                    || entry
                        .get("name")
                        .and_then(Item::as_str)
                        .is_some_and(|s| s.eq_ignore_ascii_case(&display_name))
            })
        });
        if !taken
            && doc.get("profiles").and_then(|m| m.get(&name)).is_none()
            && doc.get("model_provider").and_then(Item::as_str) != Some(&name)
            && profile_path(directory, &name)
                .symlink_metadata()
                .is_err_and(|e| e.kind() == ErrorKind::NotFound)
        {
            return Ok(name);
        }
    }
    anyhow::bail!("Couldn’t find an unused Codex provider and profile name.")
}

// Change one known routing field, keeping comments and surrounding preferences.
fn update(field: &mut Item, new: &str) -> Result<()> {
    let value = field.as_value_mut().context(INVALID)?;
    if value.as_str() != Some(new) {
        let decor = value.decor().clone();
        *value = new.into();
        *value.decor_mut() = decor;
    }
    Ok(())
}

fn apply(request: Request) -> Result<Value> {
    let Request {
        action,
        client,
        directory,
        command,
        port,
        connection,
    } = request;
    ensure!(
        directory.is_absolute() && command.is_absolute() && port != 0,
        "{INVALID}"
    );
    if let Some(link) = &connection {
        ensure!(
            link.directory == directory,
            "Codex home changed. Disconnect before connecting to a different home."
        );
    }
    let path = directory.join("config.toml");
    let old = read(&path)?;
    let mut doc: DocumentMut = old.as_deref().unwrap_or("").parse().context(INVALID)?;
    let name = match action {
        Action::Plan | Action::Connect => available(&directory, &doc)?,
        _ => connection.as_ref().context(INVALID)?.provider.clone(),
    };
    ensure!(
        name == "hancho"
            || name
                .strip_prefix("hancho-")
                .is_some_and(|n| n.parse::<u8>().is_ok()),
        "{INVALID}"
    );
    let profile = profile_path(&directory, &name);
    let link = Connection {
        provider: name.clone(),
        directory,
        command,
        port,
    };
    if action == Action::Plan {
        // Reserve the credential in Keychain before publishing either file.
        return Ok(json!({"connection": link}));
    }
    let old_profile = read(&profile)?;
    let mut new_profile = old_profile.clone().unwrap_or_else(|| link.profile());
    let entry = doc.get("model_providers").and_then(|m| m.get(&name));
    let has_provider = entry.is_some();
    let mut provider_changed = false;
    if action == Action::Connect {
        ensure!(
            connection.as_ref().is_none_or(|planned| planned == &link)
                && entry.is_none()
                && old_profile.is_none(),
            "Codex settings changed while connecting. Try again."
        );
    } else {
        let previous = connection.as_ref().context(INVALID)?;
        let mut cli = old_profile
            .as_deref()
            .unwrap_or("")
            .parse::<DocumentMut>()
            .context(INVALID)?;
        // A profile can override the provider. A missing CLI profile, on
        // the other hand, must not interfere with desktop authentication.
        let overrides = cli
            .get("model_providers")
            .and_then(|p| p.get(&name))
            .is_some();
        let provider = cli.get("model_provider").and_then(Item::as_str) == Some(&name);
        let model = cli.get("model").and_then(Item::as_str) == Some(CURRENT);
        if action == Action::Check {
            let credential = !overrides
                && previous == &link
                && entry.is_some_and(|item| previous.accepts_key(item, client));
            let title = entry.and_then(|e| e.get("name")).and_then(Item::as_str);
            return Ok(json!({
                "credential":credential,
                "connected":credential && provider && model && title.is_some(),
                "name":title
            }));
        }
        ensure!(!overrides, "{MODIFIED}");
        if old_profile.is_some() && !(provider && model) {
            if provider && !cli.contains_key("model") {
                cli["model"] = toml_edit::value(CURRENT);
            } else if model && !cli.contains_key("model_provider") {
                cli["model_provider"] = toml_edit::value(&name);
            } else {
                anyhow::bail!("{MODIFIED}");
            }
            new_profile = cli.to_string();
        }
        if has_provider {
            provider_changed =
                previous.repair_provider(&mut doc["model_providers"][&name], client, &link)?;
        }
    }
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&link.directory)
        .context(WRITE)?;
    let updated = if provider_changed {
        doc.to_string()
    } else if has_provider {
        old.clone().context(INVALID)?
    } else if doc
        .get("model_providers")
        .is_some_and(Item::is_inline_table)
    {
        link.insert(&mut doc, client)?;
        doc.to_string()
    } else {
        format!("{}{}", old.as_deref().unwrap_or(""), link.section(client)?)
    };
    updated.parse::<DocumentMut>().context(INVALID)?;
    // Publish the provider last. Undo only our own writes on failure.
    replace(&profile, old_profile.as_deref(), Some(&new_profile))?;
    if let Err(error) = replace(&path, old.as_deref(), Some(&updated)) {
        replace(&profile, Some(&new_profile), old_profile.as_deref())?;
        return Err(error);
    }
    Ok(json!({"connection":link}))
}

pub(crate) fn configure(input: &[u8]) -> Result<Value> {
    apply(serde_json::from_slice(input).context(INVALID)?)
}

/// # Safety
/// The input slice and synchronous callback context must be valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hancho_codex_config(
    input: *const u8,
    len: usize,
    context: *mut c_void,
    emit: Emit,
) {
    let input = unsafe { slice::from_raw_parts(input, len) };
    let response = std::panic::catch_unwind(|| configure(input));
    // A TOML parser's source error can contain unrelated credentials.
    let result = match response {
        Ok(Ok(value)) => value,
        Ok(Err(err)) => json!({"error":err.to_string()}),
        Err(_) => json!({"error":WRITE}),
    };
    let bytes = result.to_string();
    emit(context, bytes.as_ptr(), bytes.len());
}

#[cfg(test)]
mod tests;
