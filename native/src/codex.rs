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
const MODIFIED: &str =
    "The Codex connection was edited outside Hancho. Disconnect and reconnect to keep those edits.";
const WRITE: &str = "Couldn’t update Codex settings. Check that your Codex folder is writable.";
const INVALID: &str = "Couldn’t read config.toml. Check your Codex configuration and try again.";

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Connection {
    directory: PathBuf,
    command: PathBuf,
    port: u16,
    provider: String,
    previous_provider: Option<String>,
    previous_model: Option<String>,
    created_config: bool,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Action {
    Connect,
    Check,
    Disconnect,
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
        let base = format!("http://127.0.0.1:{}/v1/codex", self.port);
        json!({
            "name": title(&self.provider), "base_url": base,
            "model_catalog_url": format!("{base}/catalog"),
            "wire_api": "responses", "supports_websockets": false,
            "request_max_retries": 0, "stream_max_retries": 0,
            "auth": {
                "command": self.command,
                "args": ["--codex-key", client.to_string()],
                "timeout_ms": 10000, "refresh_interval_ms": 300000
            }
        })
    }

    fn matches(&self, item: &Item, client: u64) -> bool {
        let Ok(table) = item.clone().into_table() else {
            return false;
        };
        toml_edit::de::from_document::<Value>(DocumentMut::from(table))
            .is_ok_and(|settings| settings == self.settings(client))
    }

    fn insert(&self, doc: &mut DocumentMut, client: u64) -> Result<()> {
        let table = toml_edit::ser::to_document(&self.settings(client))
            .context(WRITE)?
            .into_table();
        let providers = doc.entry("model_providers").or_insert_with(|| {
            let mut t = Table::new();
            t.set_implicit(true);
            Item::Table(t)
        });
        providers
            .as_table_like_mut()
            .context(INVALID)?
            .insert(&self.provider, Item::Table(table));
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
            "model_provider = \"{}\"\nmodel = \"{CURRENT}\"\n\
             model_reasoning_effort = \"none\"\nmodel_reasoning_summary = \"none\"\n\
             web_search = \"disabled\"\n",
            self.provider
        )
    }

    // Interactive Codex writes TUI and workspace preferences to the active
    // profile. Match just our settings, but never accept a provider override.
    // Return the unrelated contents to keep on disconnect.
    fn profile_remainder(&self, text: &str) -> Option<String> {
        let mut doc = text.parse::<DocumentMut>().ok()?;
        if doc
            .get("model_providers")
            .and_then(|m| m.get(&self.provider))
            .is_some()
        {
            return None;
        }
        let profile = self.profile();
        let expected = profile.parse::<DocumentMut>().ok()?;
        for (key, value) in expected.iter() {
            if doc.get(key)?.as_str() != value.as_str() {
                return None;
            }
            doc.remove(key);
        }
        let rest = text
            .strip_prefix(&profile)
            .map_or_else(|| doc.to_string(), str::to_owned);
        // Codex creates this exact marker on first launch with no user edits.
        if rest.trim() == "[tui]\nscreen_reader_detection_done = true" {
            return Some(String::new());
        }
        Some(rest)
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

fn selected(doc: &DocumentMut, key: &str) -> Option<String> {
    doc.get(key)?.as_str().map(str::to_owned)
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
            && selected(doc, "model_provider").as_deref() != Some(&name)
            && profile_path(directory, &name)
                .symlink_metadata()
                .is_err_and(|e| e.kind() == ErrorKind::NotFound)
        {
            return Ok(name);
        }
    }
    anyhow::bail!("Couldn’t find an unused Codex provider and profile name.")
}

fn restore(doc: &mut DocumentMut, key: &str, ours: &str, previous: Option<&str>) {
    let Some(value) = doc.get_mut(key).and_then(Item::as_value_mut) else {
        return;
    };
    if value.as_str() != Some(ours) {
        return;
    }
    if let Some(previous) = previous {
        let decor = value.decor().clone();
        *value = previous.into();
        *value.decor_mut() = decor;
    } else {
        doc.remove(key);
    }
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
    let home = connection
        .as_ref()
        .map_or(directory.as_path(), |c| c.directory.as_path());
    ensure!(home.is_absolute() && command.is_absolute(), "{INVALID}");
    if action == Action::Connect {
        ensure!(
            port != 0 && directory == home,
            "Codex home changed. Disconnect before connecting to a different home."
        );
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(home)
            .context(WRITE)?;
    }
    let path = home.join("config.toml");
    let old = read(&path)?;
    let mut doc: DocumentMut = old.as_deref().unwrap_or("").parse().context(INVALID)?;
    let name = match &connection {
        Some(c) => c.provider.clone(),
        None if action == Action::Connect => available(home, &doc)?,
        None => anyhow::bail!("{INVALID}"),
    };
    ensure!(
        name == "hancho"
            || name
                .strip_prefix("hancho-")
                .is_some_and(|n| n.parse::<u8>().is_ok()),
        "{INVALID}"
    );
    let profile = profile_path(home, &name);
    let old_profile = read(&profile)?;
    let entry = doc.get("model_providers").and_then(|m| m.get(&name));
    let owned = connection
        .as_ref()
        .zip(entry)
        .is_some_and(|(link, item)| link.matches(item, client));
    let remainder = connection
        .as_ref()
        .zip(old_profile.as_deref())
        .and_then(|(link, text)| link.profile_remainder(text));
    let our_profile = remainder.is_some();
    if action == Action::Check {
        let current = connection
            .is_some_and(|c| c.port == port && c.directory == directory && c.command == command);
        return Ok(json!({"connected": owned && our_profile && current}));
    }
    let mut link = connection.unwrap_or_else(|| Connection {
        provider: name.clone(),
        directory,
        port,
        command: command.clone(),
        previous_provider: selected(&doc, "model_provider"),
        previous_model: selected(&doc, "model"),
        created_config: old.is_none(),
    });
    let prefix = if owned {
        old.as_deref()
            .unwrap_or_default()
            .strip_suffix(&link.section(client)?)
    } else {
        None
    };
    let (updated, new_profile, response) = if action == Action::Disconnect {
        let kept_profile = remainder
            .or_else(|| old_profile.clone())
            .filter(|s| !our_profile || !s.trim().is_empty());
        let retained = (entry.is_some() && !owned) || kept_profile.is_some();
        let selected_provider = selected(&doc, "model_provider").as_ref() == Some(&name);
        let restore_defaults = (owned || entry.is_none())
            && (selected_provider || selected(&doc, "model").as_deref() == Some(CURRENT));
        if owned {
            doc["model_providers"]
                .as_table_like_mut()
                .context(INVALID)?
                .remove(&name);
        }
        if restore_defaults {
            // Codex can make the new provider the default after installation.
            // Restore the previous choice only if ours is still selected.
            restore(
                &mut doc,
                "model_provider",
                &name,
                link.previous_provider.as_deref(),
            );
            restore(&mut doc, "model", CURRENT, link.previous_model.as_deref());
        }
        let contents = if owned || restore_defaults {
            let text = prefix
                .filter(|_| !restore_defaults)
                .map_or_else(|| doc.to_string(), str::to_owned);
            Some(text).filter(|s| !link.created_config || !s.is_empty())
        } else {
            old.clone()
        };
        (contents, kept_profile, json!({"retained":retained}))
    } else {
        ensure!(
            (entry.is_none() || owned) && (old_profile.is_none() || our_profile),
            "{MODIFIED}"
        );
        let unchanged = owned && link.command == command && link.port == port;
        link.command = command;
        link.port = port;
        let contents = if unchanged {
            old.clone()
        } else if let Some(text) =
            prefix.or_else(|| (!owned).then_some(old.as_deref().unwrap_or("")))
            && !doc
                .get("model_providers")
                .is_some_and(Item::is_inline_table)
        {
            Some(format!("{text}{}", link.section(client)?))
        } else {
            // Codex may have reformatted the file or appended a project.
            link.insert(&mut doc, client)?;
            Some(doc.to_string())
        };
        (
            contents,
            old_profile.clone().or_else(|| Some(link.profile())),
            json!({"connection":link}),
        )
    };
    if let Some(config) = &updated {
        config.parse::<DocumentMut>().context(INVALID)?;
    }
    // Publish the provider last. Undo the profile if a concurrent edit or
    // failed write prevents publication. Never undo somebody else's change.
    replace(&profile, old_profile.as_deref(), new_profile.as_deref())?;
    if let Err(error) = replace(&path, old.as_deref(), updated.as_deref()) {
        replace(&profile, new_profile.as_deref(), old_profile.as_deref())?;
        return Err(error);
    }
    Ok(response)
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
