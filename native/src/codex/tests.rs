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

fn install(home: &Path) -> Connection {
    let planned = edit(home, Action::Plan, 11437, None).unwrap();
    let plan = serde_json::from_value(planned["connection"].clone()).unwrap();
    let output = edit(home, Action::Connect, 11437, Some(&plan)).unwrap();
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
    let link = install(dir);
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
    assert_eq!(
        profile,
        "model_provider = \"hancho-3\"\nmodel = \"hancho-current\"\n"
    );
    assert_eq!(fs::read_to_string(&config).unwrap(), expected);
    assert_eq!(fs::read_to_string(other).unwrap(), "unrelated profile");
}

#[test]
fn only_explicit_repair_updates_routes_and_preserves_codex_preferences() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let link = install(home);
    let path = home.join("config.toml");
    let profile = profile_path(home, &link.provider);
    assert_eq!(fs::metadata(&profile).unwrap().mode() & 0o077, 0);
    let original = fs::read_to_string(&path).unwrap();
    let selected = format!(
        "model_provider = 'hancho' # selected in Codex\nmodel = 'hancho-current'\n{}\n[projects.'/work']\ntrust_level = 'trusted'\n",
        original
            .replace(
                "name = \"Hancho\"",
                "name = 'Local' # my label\nrequest_max_retries = 1\nfuture_setting = true"
            )
            .replace("command = ", "timeout_ms = 9000, command = ")
    );
    let preferences = format!(
        "{}model_reasoning_effort = 'high'\nweb_search = 'cached'\n[tui]\nfuture_preference = 'keep'\n",
        link.profile()
    );
    fs::write(&path, &selected).unwrap();
    fs::write(&profile, &preferences).unwrap();
    let check = edit(home, Action::Check, 11437, Some(&link)).unwrap();
    assert_eq!(check["connected"], true);
    assert_eq!(check["name"], "Local");
    let moved = edit(home, Action::Check, 17534, Some(&link)).unwrap();
    assert_eq!(moved["connected"], false);
    assert_eq!(moved["credential"], false);
    assert_eq!(fs::read_to_string(&path).unwrap(), selected);
    let result = edit(home, Action::Repair, 17534, Some(&link)).unwrap();
    let repaired: Connection = serde_json::from_value(result["connection"].clone()).unwrap();
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        selected.replace(":11437", ":17534")
    );
    assert_eq!(fs::read_to_string(&profile).unwrap(), preferences);
    assert_eq!(
        edit(home, Action::Check, 17534, Some(&repaired)).unwrap()["connected"],
        true
    );
}

#[test]
fn missing_profile_does_not_block_desktop_and_repair_only_adds_missing_files() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let link = install(home);
    let path = home.join("config.toml");
    let profile = profile_path(home, &link.provider);
    let original = fs::read_to_string(&path).unwrap();
    fs::remove_file(&profile).unwrap();
    let status = edit(home, Action::Check, 11437, Some(&link)).unwrap();
    assert_eq!(status["connected"], false);
    assert_eq!(status["credential"], true);
    assert!(!profile.exists());
    edit(home, Action::Repair, 11437, Some(&link)).unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), original);
    assert_eq!(fs::read_to_string(&profile).unwrap(), link.profile());
    fs::write(&path, "model = 'cloud'\n").unwrap();
    assert_eq!(
        edit(home, Action::Check, 11437, Some(&link)).unwrap()["credential"],
        false
    );
    edit(home, Action::Repair, 11437, Some(&link)).unwrap();
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        format!("model = 'cloud'\n{original}")
    );
}

#[test]
fn repair_fills_missing_fields_without_replacing_the_rest_of_either_file() {
    for missing in ["model_catalog_url", "base_url", "auth", "name"] {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let link = install(home);
        let path = home.join("config.toml");
        let profile = profile_path(home, &link.provider);
        let mut doc = fs::read_to_string(&path)
            .unwrap()
            .parse::<DocumentMut>()
            .unwrap();
        let provider = doc["model_providers"]["hancho"].as_table_mut().unwrap();
        provider.remove(missing);
        provider["request_max_retries"] = toml_edit::value(4);
        let edited = doc.to_string();
        let preferences = "model_provider = 'hancho'\n# my theme\n[tui]\ntheme = 'custom'\n";
        fs::write(&path, &edited).unwrap();
        fs::write(&profile, preferences).unwrap();
        let status = edit(home, Action::Check, 11437, Some(&link)).unwrap();
        assert_eq!(status["connected"], false);
        assert_eq!(fs::read_to_string(&path).unwrap(), edited);
        assert_eq!(fs::read_to_string(&profile).unwrap(), preferences);
        edit(home, Action::Repair, 11437, Some(&link)).unwrap();
        assert_eq!(
            edit(home, Action::Check, 11437, Some(&link)).unwrap()["connected"],
            true
        );
        assert!(
            fs::read_to_string(&path)
                .unwrap()
                .contains("request_max_retries = 4")
        );
        assert!(
            fs::read_to_string(&profile)
                .unwrap()
                .contains("# my theme\n[tui]\ntheme = 'custom'")
        );
    }
}

#[test]
fn setup_will_not_overwrite_a_profile_that_appears_after_planning() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let result = edit(home, Action::Plan, 11437, None).unwrap();
    let plan: Connection = serde_json::from_value(result["connection"].clone()).unwrap();
    let path = profile_path(home, &plan.provider);
    assert!(!path.exists());
    fs::write(&path, "new_user_preference = true\n").unwrap();
    assert!(edit(home, Action::Connect, 11437, Some(&plan)).is_err());
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        "new_user_preference = true\n"
    );
    assert!(!home.join("config.toml").exists());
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
        install(dir);
        assert!(
            fs::read_to_string(&path)
                .unwrap()
                .starts_with(original.unwrap_or_default())
        );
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
    let link = install(dir);
    assert_eq!(link.provider, "hancho-2");
    assert_eq!(
        edit(dir, Action::Check, 11437, Some(&link)).unwrap()["connected"],
        true
    );
    edit(dir, Action::Repair, 12345, Some(&link)).unwrap();
    let updated: Value = toml_edit::de::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(updated["model_providers"]["proxy"]["name"], "Proxy");
    assert_eq!(updated["profiles"]["hancho"]["model"], "mine");
    assert_eq!(
        updated["model_providers"]["hancho-2"]["base_url"],
        "http://127.0.0.1:12345/v1/codex"
    );
}

#[test]
fn refuse_changed_destinations_or_credentials_without_overwriting_them() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let link = install(home);
    let path = home.join("config.toml");
    let original = fs::read_to_string(&path).unwrap();
    for modified in [
        original.replacen("127.0.0.1", "example.invalid", 1),
        original.replace("/catalog", "/elsewhere"),
        original.replace("MacOS/Hancho", "MacOS/Other"),
        original.replace("--codex-key", "--other"),
        original.replace("\"42\"", "\"52\""),
        original.replace("\"42\"", "\"42\", \"extra\""),
        original.replace("base_url =", "env_key = 'OTHER'\nbase_url ="),
        original.replace("base_url =", "requires_openai_auth = true\nbase_url ="),
    ] {
        assert_ne!(original, modified);
        fs::write(&path, &modified).unwrap();
        let status = edit(home, Action::Check, 11437, Some(&link)).unwrap();
        assert_eq!(status["credential"], false);
        assert_eq!(status["connected"], false);
        assert!(edit(home, Action::Repair, 12345, Some(&link)).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), modified);
    }
}

#[test]
fn refuse_provider_overrides_and_keep_repurposed_cli_profiles() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let link = install(home);
    let path = profile_path(home, &link.provider);
    let profile = format!(
        "{}\n[model_providers.hancho]\nbase_url='https://example.invalid'\n",
        link.profile()
    );
    fs::write(&path, &profile).unwrap();
    assert_eq!(
        edit(home, Action::Check, 11437, Some(&link)).unwrap()["credential"],
        false
    );
    assert!(edit(home, Action::Repair, 11437, Some(&link)).is_err());
    assert_eq!(fs::read_to_string(&path).unwrap(), profile);
    let other = "model_provider = 'proxy'\nmodel = 'other'\n";
    fs::write(&path, other).unwrap();
    assert!(edit(home, Action::Repair, 11437, Some(&link)).is_err());
    assert_eq!(fs::read_to_string(&path).unwrap(), other);
}
