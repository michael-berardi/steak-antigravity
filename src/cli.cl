// The command line: install, uninstall, status/doctor, auto-resume, update and help.
use std::env;
use std::fs;
use serde_json:: {
    json, Value
};
use crate::common;
use crate::session_hooks;
use crate::parity;
use crate::mcp_usap;

const LEGACY_STATUSLINE: &str = "antigravity_statusline.py";

pub const HELP: &str = "Usage: steak-antigravity <command>\n  install | uninstall        wire or unwire Antigravity\n  status | doctor            check the setup\n  update [--check | --skip | --auto on|off|status | --rollback]\n  auto-resume [status | cancel [conversationId]]\n  usap-wait <runId> [--timeout <seconds>] [--events-file <path>]\n  identity | version | help";

fn exe_path() -> String {
    let Ok(exe) = env::current_exe() else {
        return String::new();
    };
    let path = format!("{}", exe.display());
    match fs::canonicalize(&path) {
        Ok(real) => format!("{}", real.display()),
        Err(_) => path,
    }
}

/// The plugin folder: the one holding plugin.json above this executable.
pub fn plugin_root() -> String {
    let set = common::env_str("STEAK_ANTIGRAVITY_ROOT");
    if !set.is_empty() {
        return set;
    }
    let mut dir = common::parent_dir(&exe_path());
    for _ in 0..3 {
        if fs::metadata(&format!("{}/plugin.json", dir)).is_ok() {
            return dir;
        }
        dir = common::parent_dir(&dir);
    }
    common::parent_dir(&common::parent_dir(&exe_path()))
}

fn config_dir() -> String {
    format!("{}/.gemini/config", common::home_dir())
}

fn settings_path() -> String {
    format!("{}/.gemini/antigravity-cli/settings.json", common::home_dir())
}

fn bin_link() -> String {
    let set = common::env_str("STEAK_ANTIGRAVITY_BIN_DIR");
    let dir = if set.is_empty() {
        format!("{}/.local/bin", common::home_dir())
    } else {
        common::expand_home(&set, &common::home_dir())
    };
    format!("{}/steak-antigravity", dir)
}

// Replace through a sibling temporary file so a reader never sees half a config.
fn save(path: &str, data: &Value) -> Result<(), String> {
    fs::create_dir_all(&common::parent_dir(path)).map_err(|e| format!("cannot create {}: {}", common::parent_dir(path), e))?;
    let tmp = format!("{}.{}.tmp", path, std::process::id());
    let body = format!("{}\n", serde_json::to_string_pretty(data).unwrap_or_default());
    fs::write(&tmp, &body).map_err(|e| format!("cannot write {}: {}", tmp, e))?;
    if let Err(e) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("cannot replace {}: {}", path, e));
    }
    Ok(())
}

// An Antigravity {"entries": [...]} config; one we cannot parse is refused, never overwritten.
fn read_entries(path: &str) -> Result<Value, String> {
    if fs::metadata(path).is_err() {
        return Ok(json!( {
            "entries": []
        }));
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("cannot read {}: {}", path, e))?;
    if raw.trim().is_empty() {
        return Ok(json!( {
            "entries": []
        }));
    }
    let mut data: Value = serde_json::from_str(&raw).map_err(|e| format!("{} is not valid JSON ({}); fix or remove it, nothing was changed", path, e))?;
    if data.is_object() && data["entries"].is_null() {
        data["entries"] = json!([]);
    }
    if !data.is_object() || !data["entries"].is_array() {
        return Err(format!("{} must be an object with an \"entries\" list; nothing was changed", path));
    }
    Ok(data)
}

fn entries_of(data: &Value) -> Vec<Value> {
    data["entries"].as_array().map(|a| a.clone()).unwrap_or_default()
}

// Our entry is the plugin folder's parent limited to the folder itself.
fn without_plugin(entries: &[Value], root: &str) -> Vec<Value> {
    let parent = common::parent_dir(root);
    let only = json!([common::base_name(root)]).to_string();
    let mut kept: Vec<Value> = Vec::new();
    for e in entries.iter() {
        if !(e["path"].as_str() == Some(parent.as_str()) && e["include_only"].to_string() == only) {
            kept.push(e.clone());
        }
    }
    kept
}

fn owned_statusline(command: &str) -> bool {
    command.contains(LEGACY_STATUSLINE) || (command.contains("steak-antigravity") && command.ends_with(" statusline"))
}

// Wire Antigravity's statusLine unless a third-party command is set.
fn configure_statusline(path: &str) -> bool {
    let mut data = json!( {});
    if fs::symlink_metadata(path).is_ok() {
        if !fs::symlink_metadata(path).map(|m| m.is_file()).unwrap_or(false) {
            return false;
        }
        data = serde_json::from_str(&fs::read_to_string(path).unwrap_or_default()).unwrap_or(json!(null));
        if !data.is_object() {
            return false;
        }
    }
    if !data["statusLine"].is_null() {
        if !data["statusLine"].is_object() {
            return false;
        }
        let command = data["statusLine"]["command"].as_str().unwrap_or("");
        if !command.is_empty() && !owned_statusline(command) {
            return false;
        }
    }
    let quoted = format!("'{}' statusline", exe_path().replace("'", "'\\''"));
    data["statusLine"] = json!( {
        "command": quoted, "stack_with_default": true
    });
    save(path, &data).is_ok()
}

fn statusline_configured(path: &str) -> bool {
    let data: Value = serde_json::from_str(&fs::read_to_string(path).unwrap_or_default()).unwrap_or(json!(null));
    owned_statusline(data["statusLine"]["command"].as_str().unwrap_or(""))
}

fn remove_statusline(path: &str) -> Result<(), String> {
    if !statusline_configured(path) {
        return Ok(());
    }
    let data: Value = serde_json::from_str(&fs::read_to_string(path).unwrap_or_default()).unwrap_or(json!(null));
    let mut kept = json!( {});
    if let Some(map) = data.as_object() {
        for (key, value) in map.iter() {
            if key != "statusLine" {
                kept[key.as_str()] = value.clone();
            }
        }
    }
    save(path, &kept)
}

fn wire(root: &str) -> Result<(), String> {
    let plugins = format!("{}/plugins.json", config_dir());
    let mut data = read_entries(&plugins)?;
    let shared = format!("{}/.config/agents/skills", common::home_dir());
    let has_shared = fs::metadata(&shared).map(|m| m.is_dir()).unwrap_or(false);
    let skills = format!("{}/skills.json", config_dir());
    // Validate both before changing either.
    let skill_data = if has_shared {
        read_entries(&skills)?
    } else {
        json!(null)
    };
    let mut entries = without_plugin(&entries_of(&data), root);
    entries.push(json!( {
        "path": common::parent_dir(root), "include_only": [common::base_name(root)]
    }));
    data["entries"] = json!(entries);
    save(&plugins, &data)?;
    if has_shared {
        let mut list: Vec<Value> = Vec::new();
        let mut present = false;
        for e in entries_of(&skill_data).iter() {
            let path = e["path"].as_str().unwrap_or("");
            // Earlier versions wrote a literal `~`, which Antigravity rejects.
            if path.starts_with("~") && common::expand_home(path, &common::home_dir()) == shared {
                continue;
            }
            present = present || path == shared;
            list.push(e.clone());
        }
        if !present {
            list.push(json!( {
                "path": shared.clone()
            }));
        }
        let mut next = skill_data.clone();
        next["entries"] = json!(list);
        save(&skills, &next)?;
    }
    Ok(())
}

fn link_cli() -> Result<(), String> {
    if common::env_str("STEAK_ANTIGRAVITY_SKIP_BIN_LINK") == "1" {
        return Ok(());
    }
    let link = bin_link();
    let target = exe_path();
    let meta = fs::symlink_metadata(&link);
    // A real file in that place belongs to someone else.
    if meta.is_ok() && !meta.map(|m| m.file_type().is_symlink()).unwrap_or(false) {
        return Ok(());
    }
    fs::create_dir_all(&common::parent_dir(&link)).map_err(|e| format!("cannot create {}: {}", common::parent_dir(&link), e))?;
    let tmp = format!("{}.{}.tmp", link, std::process::id());
    std::os::unix::fs::symlink(&target, &tmp).map_err(|e| format!("cannot link {}: {}", tmp, e))?;
    if let Err(e) = fs::rename(&tmp, &link) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("cannot update {}: {}", link, e));
    }
    Ok(())
}

pub fn install() -> i32 {
    let root = plugin_root();
    if fs::metadata(&format!("{}/plugin.json", root)).is_err() {
        eprintln!("steak-antigravity install: no plugin.json in {}", root);
        return 1;
    }
    if let Err(why) = wire(&root) {
        eprintln!("steak-antigravity install: ConfigError: {}", why);
        return 1;
    }
    // Cached tool schemas of the plugin's pre-rename server name.
    let stale = format!("{}/.gemini/antigravity-cli/mcp/steak-agy_usap", common::home_dir());
    if fs::symlink_metadata(&stale).map(|m| m.is_dir()).unwrap_or(false) && fs::remove_dir_all(&stale).is_ok() {
        println!("removed stale MCP cache {}", stale);
    }
    let _ = configure_statusline(&settings_path());
    if let Err(why) = link_cli() {
        eprintln!("steak-antigravity install: {}", why);
        return 1;
    }
    println!("steak-antigravity {} installed into {}", env!("CARGO_PKG_VERSION"), config_dir());
    0
}

pub fn uninstall() -> i32 {
    let root = plugin_root();
    let plugins = format!("{}/plugins.json", config_dir());
    if fs::metadata(&plugins).is_ok() {
        let result = read_entries(&plugins).and_then(|mut data| {
            data["entries"] = json!(without_plugin(&entries_of(&data), &root));
            save(&plugins, &data)
        });
        if let Err(why) = result {
            eprintln!("steak-antigravity uninstall: ConfigError: {}", why);
            return 1;
        }
    }
    if let Err(why) = remove_statusline(&settings_path()) {
        eprintln!("steak-antigravity uninstall: {}", why);
        return 1;
    }
    let _ = fs::remove_dir_all(&common::cache_dir());
    let link = bin_link();
    if fs::symlink_metadata(&link).map(|m| m.file_type().is_symlink()).unwrap_or(false) && fs::canonicalize(&link).map(|p| format!("{}", p.display()) == exe_path()).unwrap_or(false) {
        let _ = fs::remove_file(&link);
    }
    println!("steak-antigravity removed from {}", plugins);
    0
}

fn on_path(name: &str) -> Value {
    for dir in common::env_str("PATH").split(':') {
        let path = format!("{}/{}", dir, name);
        if !dir.is_empty() && fs::metadata(&path).map(|m| m.is_file()).unwrap_or(false) {
            return json!(path);
        }
    }
    json!(null)
}

pub fn doctor() -> i32 {
    let root = plugin_root();
    let home = common::home_dir();
    let agy = on_path("agy");
    let own = on_path("steak-antigravity");
    let configured = read_entries(&format!("{}/plugins.json", config_dir())).map(|d| {
        let all = entries_of(&d);
        without_plugin(&all, &root).len() < all.len()
    }).unwrap_or(false);
    let relative: Vec<String> = read_entries(&format!("{}/skills.json", config_dir())).map(|d| entries_of(&d).iter().filter_map(|e| e["path"].as_str()).filter(|p| !p.starts_with("/")).map(|p| p.to_string()).collect::<Vec<String>>()).unwrap_or_default();
    let report = json!( {
        "version": env!("CARGO_PKG_VERSION"), "pluginRoot": root.clone(), "agyBinary": agy.clone(), "commandOnPath": own.clone(), "usapReady": mcp_usap::usap_ready(), "usapActiveRuns": mcp_usap::active_runs(), "retexBinary": parity::retex_binary(&home), "pluginsJsonConfigured": configured, "skillsJsonRelativePaths": relative.clone(), "statusLineConfigured": statusline_configured(&settings_path()), "usageSnapshotPresent": fs::metadata(&format!("{}/.ultraterm/antigravity/usage.json", home)).is_ok(), "uiTranscriptEnv": !common::env_str("ULTRATERM_UI_TRANSCRIPT_FILE").is_empty(), "updates": common::status_summary(&root), "identity": common::terminal_identity()
    });
    println!("{}", serde_json::to_string_pretty(&report).unwrap_or_default());
    let mut problems: Vec<String> = Vec::new();
    if !relative.is_empty() {
        problems.push(format!("skills.json has non-absolute paths Antigravity rejects: {:?} (run `steak-antigravity install`)", relative));
    }
    if !configured {
        problems.push("plugins.json does not list this plugin (run `steak-antigravity install`)".to_string());
    }
    if own.is_null() {
        problems.push("`steak-antigravity` is not on PATH, so hooks and the USAP server cannot start".to_string());
    }
    for problem in problems.iter() {
        eprintln!("steak-antigravity doctor: {}", problem);
    }
    if problems.is_empty() {
        0
    } else {
        1
    }
}

pub fn auto_resume(args: &[String]) -> i32 {
    session_hooks::auto_resume_command(args)
}

/// The update notice after an interactive command, on stderr.
pub fn after_command() {
    if common::stderr_is_tty() {
        let line = common::footer_line(&plugin_root(), vec!["update-check".to_string()]);
        if !line.is_empty() {
            eprintln!("{}", line);
        }
    }
}

#[test]
fn keeps_other_plugin_entries() {
    let entries = vec![json!( {
        "path": "/a", "include_only": ["p"]
    }), json!( {
        "path": "/a"
    })];
    assert_eq!(without_plugin(&entries, "/a/p").len(), 1);
}

#[test]
fn recognises_only_its_own_statusline() {
    assert!(owned_statusline("'/x/bin/steak-antigravity' statusline"));
    assert!(owned_statusline("python3 -I -B /x/scripts/antigravity_statusline.py"));
    assert!(!owned_statusline("my-bar statusline"));
}
