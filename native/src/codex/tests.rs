use super::*;
use std::os::unix::fs::symlink;

fn edit(home: &Path, action: Action, port: u16, link: Option<&Connection>) -> Result<Value> {
    apply(Request {
        action,
        client: 42,
        port,
        directory: home.to_owned(),
        command: home.join("Hancho's \"Test\" Build/Contents/MacOS/Hancho"),
        connection: link.cloned(),
    })
}

fn install(home: &Path, previous: Option<&Connection>) -> Connection {
    let output = edit(home, Action::Connect, 11437, previous).unwrap();
    serde_json::from_value(output["connection"].clone()).unwrap()
}

#[test]
fn register_both_clients_without_changing_defaults_or_existing_profiles() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let config = dir.join("config.toml");
    let before = "# personal settings\nmodel = 'my-model' # pinned\nmodel_provider = 'hancho'\n\n[model_providers.'hancho']\nname = 'my proxy'\nbase_url = 'https://example.invalid/v1'\n\n[mcp_servers.keep]\ncommand = 'keep'\n";
    fs::write(&config, before).unwrap();
    let other = profile_path(dir, "hancho-2");
    fs::write(&other, "unrelated profile").unwrap();
    let link = install(dir, None);
    assert_eq!(link.provider, "hancho-3");
    let expected = fs::read_to_string(&config).unwrap();
    assert!(expected.contains(before));
    let config_data: Value = toml_edit::de::from_str(&expected).unwrap();
    assert_eq!(
        config_data["model_providers"]["hancho-3"],
        link.settings(42)
    );
    let profile = fs::read_to_string(profile_path(dir, &link.provider)).unwrap();
    assert_eq!(profile, link.profile());
    assert!(!expected.contains("hch_") && !expected.contains("env_key"));
    assert_eq!(
        edit(dir, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        true
    );
    install(dir, Some(&link));
    assert_eq!(fs::read_to_string(&config).unwrap(), expected);
    edit(dir, Action::Disconnect, 11437, Some(&link)).unwrap();
    assert_eq!(fs::read_to_string(config).unwrap(), before);
    assert_eq!(fs::read_to_string(other).unwrap(), "unrelated profile");
    assert!(!profile_path(dir, &link.provider).exists());
}

#[test]
fn repair_missing_profile_change_port_and_keep_edits_made_later() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let config = dir.join("config.toml");
    let link = install(dir, None);
    let profile = profile_path(dir, &link.provider);
    assert_eq!(fs::metadata(&profile).unwrap().mode() & 0o077, 0);
    fs::remove_file(&profile).unwrap();
    assert_eq!(
        edit(dir, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        false
    );
    let result = edit(dir, Action::Connect, 17534, Some(&link)).unwrap();
    let link: Connection = serde_json::from_value(result["connection"].clone()).unwrap();
    let contents = fs::read_to_string(&config).unwrap();
    assert!(!contents.contains(":11437"));
    assert_eq!(contents.matches(":17534").count(), 2);
    assert_eq!(fs::read_to_string(&profile).unwrap(), link.profile());
    fs::write(
        &config,
        format!("{contents}\n[projects.'my project']\ntrust_level = 'trusted'\n"),
    )
    .unwrap();
    fs::write(&profile, "# customized\nmodel_provider = 'other'\n").unwrap();
    assert!(edit(dir, Action::Connect, 11437, Some(&link)).is_err());
    assert_eq!(
        edit(dir, Action::Disconnect, 17534, Some(&link)).unwrap()["retained"],
        true
    );
    assert!(
        fs::read_to_string(profile)
            .unwrap()
            .starts_with("# customized")
    );
    let result = fs::read_to_string(config).unwrap();
    assert!(result.contains("trust_level = 'trusted'") && !result.contains("hancho"));
}

#[test]
fn disconnect_restores_only_defaults_switched_to_hancho() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let config = dir.join("config.toml");
    fs::write(
        &config,
        "model_provider = 'openai' # keep this\nmodel = 'initial'\n",
    )
    .unwrap();
    let link = install(dir, None);
    let contents = fs::read_to_string(&config).unwrap();
    fs::write(
        &config,
        contents
            .replace("'openai'", "'hancho'")
            .replace("'initial'", "'other-selection'"),
    )
    .unwrap();
    edit(dir, Action::Disconnect, 11437, Some(&link)).unwrap();
    let restored = fs::read_to_string(&config).unwrap();
    assert!(restored.contains("# keep this"));
    let result: Value = toml_edit::de::from_str(&restored).unwrap();
    assert_eq!(result["model_provider"], "openai");
    assert_eq!(result["model"], "other-selection");
}

#[test]
fn disconnect_repairs_defaults_if_the_provider_was_already_removed() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let path = home.join("config.toml");
    fs::write(
        &path,
        "model = 'remote'\n[model_providers.proxy]\nname='Hancho'\n",
    )
    .unwrap();
    let link = install(home, None);
    assert_eq!(link.provider, "hancho-2");
    fs::write(
        &path,
        "model = 'hancho-current'\nmodel_provider = 'hancho-2'\nnew_setting = 1\n",
    )
    .unwrap();
    edit(home, Action::Disconnect, 11437, Some(&link)).unwrap();
    let data: Value = toml_edit::de::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(data, json!({"model":"remote","new_setting":1}));
}

#[test]
fn malformed_or_linked_config_never_leaks_or_changes_user_data() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let path = dir.join("config.toml");
    fs::write(&path, "[credentials]\npassword='private").unwrap();
    assert_eq!(
        edit(dir, Action::Connect, 11437, None)
            .unwrap_err()
            .to_string(),
        INVALID
    );
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        "[credentials]\npassword='private"
    );
    fs::remove_file(&path).unwrap();
    let original = dir.join("original");
    fs::write(&original, "model='keep'\n").unwrap();
    symlink(&original, &path).unwrap();
    assert!(edit(dir, Action::Connect, 11437, None).is_err());
    assert_eq!(fs::read_to_string(&original).unwrap(), "model='keep'\n");
    assert!(!profile_path(dir, "hancho").exists());
}

#[test]
fn failed_publish_rolls_back_the_profile_and_concurrent_changes_win() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let config = dir.join("config.toml");
    fs::write(&config, "model='keep'\n").unwrap();
    assert!(replace(&config, Some("older"), Some("replacement")).is_err());
    fs::set_permissions(&config, fs::Permissions::from_mode(0o400)).unwrap();
    assert!(edit(dir, Action::Connect, 11437, None).is_err());
    assert!(!profile_path(dir, "hancho").exists());
    assert_eq!(fs::read_to_string(&config).unwrap(), "model='keep'\n");
}

#[test]
fn preserve_absent_empty_and_crlf_configuration_byte_for_byte() {
    for original in [
        None,
        Some(""),
        Some("# no final newline"),
        Some("model = 'pinned'\r\n# my note\r\n"),
        Some("model_providers.proxy.name = 'Proxy'\n"),
    ] {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let path = dir.join("config.toml");
        if let Some(original) = original {
            fs::write(&path, original).unwrap();
        }
        let link = install(dir, None);
        assert!(
            fs::read_to_string(&path)
                .unwrap()
                .starts_with(original.unwrap_or_default())
        );
        let updated = edit(dir, Action::Connect, 12345, Some(&link)).unwrap();
        let link: Connection = serde_json::from_value(updated["connection"].clone()).unwrap();
        edit(dir, Action::Disconnect, 12345, Some(&link)).unwrap();
        assert_eq!(read(&path).unwrap().as_deref(), original);
    }
}

#[test]
fn inline_providers_and_legacy_profiles_survive_registration() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let path = dir.join("config.toml");
    let original =
        "model_providers = { proxy = { name = 'Proxy' } }\n[profiles.hancho]\nmodel = 'mine'\n";
    fs::write(&path, original).unwrap();
    let link = install(dir, None);
    assert_eq!(link.provider, "hancho-2");
    assert_eq!(
        edit(dir, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        true
    );
    edit(dir, Action::Disconnect, 11437, Some(&link)).unwrap();
    let parse = |s: &str| toml_edit::de::from_str::<Value>(s).unwrap();
    assert_eq!(parse(&fs::read_to_string(&path).unwrap()), parse(original));
}

#[test]
fn externally_edited_provider_cannot_be_repaired_or_used_for_authentication() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let path = dir.join("config.toml");
    let link = install(dir, None);
    let original = fs::read_to_string(&path).unwrap();
    let modified = original.replace("127.0.0.1", "example.invalid");
    fs::write(&path, &modified).unwrap();
    assert_eq!(
        edit(dir, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        false
    );
    assert!(edit(dir, Action::Connect, 12345, Some(&link)).is_err());
    assert_eq!(
        edit(dir, Action::Disconnect, 11437, Some(&link)).unwrap()["retained"],
        true
    );
    assert_eq!(fs::read_to_string(path).unwrap(), modified);
    assert!(!profile_path(dir, &link.provider).exists());
}

#[test]
fn interactive_codex_can_write_preferences_without_breaking_authentication() {
    let marker = "\n[tui]\nscreen_reader_detection_done = true\n";
    for extra in [
        "",
        "theme = 'custom'\n\n[projects.'/work']\ntrust_level = 'trusted'\n",
    ] {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let link = install(home, None);
        let path = profile_path(home, &link.provider);
        let profile = format!("{}{marker}{extra}", link.profile());
        fs::write(&path, &profile).unwrap();
        assert_eq!(
            edit(home, Action::Check, 11437, Some(&link)).unwrap()["connected"],
            true
        );
        let next = edit(home, Action::Connect, 12345, Some(&link)).unwrap();
        let link: Connection = serde_json::from_value(next["connection"].clone()).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), profile);
        edit(home, Action::Disconnect, 12345, Some(&link)).unwrap();
        if extra.is_empty() {
            assert!(!path.exists());
        } else {
            assert_eq!(
                fs::read_to_string(&path).unwrap(),
                format!("{marker}{extra}")
            );
        }
    }
}

#[test]
fn never_authenticate_a_provider_overridden_in_the_cli_profile() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let link = install(home, None);
    let path = profile_path(home, &link.provider);
    let profile = format!(
        "{}\n[model_providers.hancho]\nbase_url='https://example.invalid'\n",
        link.profile()
    );
    fs::write(&path, &profile).unwrap();
    assert_eq!(
        edit(home, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        false
    );
    assert!(edit(home, Action::Connect, 11437, Some(&link)).is_err());
    edit(home, Action::Disconnect, 11437, Some(&link)).unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), profile);
}
