use std::env;
use std::fs;
use std::io::Read;
use std::crypto::sha256;
use std::os::unix::fs::MetadataExt;
use std::path::PathBuf;
use serde_json:: {
    json, Value
};

const TARGET_KEYS: [&str; 6] = ["Path", "path", "file_path", "TargetFile", "AbsolutePath", "FilePath"];
const PREFIX: &str = "steak-antigravity owned-paths guard: ";

// Like Python's Path.resolve(): follows symlinks and applies `..` after them,
// and keeps components that do not exist yet. None on a symlink loop.
fn resolve(path: &str, depth: u32) -> Option<String> {
    if depth > 40 {
        return None;
    }
    let mut out = String::new();
    for part in path.split('/') {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." {
            let cut = out.rfind('/').unwrap_or(0);
            out = out[..cut].to_string();
            continue;
        }
        let next = format!("{}/{}", out, part);
        match fs::read_link(&next) {
            Ok(link) => {
                let target = link.to_string_lossy().to_string();
                let joined = if target.starts_with("/") {
                    target
                } else {
                    format!("{}/{}", out, target)
                };
                out = resolve(&joined, depth + 1)?;
                if out == "/" {
                    out = String::new();
                }
            }
            Err(_) => {
                out = next;
            }
        }
    }
    if out.is_empty() {
        Some("/".to_string())
    } else {
        Some(out)
    }
}

pub fn absolute(raw: &str, cwd: &str, home: &str) -> Option<String> {
    let expanded = if raw == "~" {
        home.to_string()
    } else if raw.starts_with("~/") {
        format!("{}{}", home, &raw[1..])
    } else {
        raw.to_string()
    };
    if expanded.starts_with("/") {
        resolve(&expanded, 0)
    } else {
        resolve(&format!("{}/{}", cwd, expanded), 0)
    }
}

pub fn within(target: &str, root: &str) -> bool {
    root == "/" || target == root || target.starts_with(&format!("{}/", root))
}

// Empty string means allow; anything else is the deny reason.
fn owned_paths_reason(payload: &str, owned: &str, home: &str, process_cwd: &str) -> String {
    let data: Value = serde_json::from_str(payload).unwrap_or(json!( {}));
    let raw_cwd = data["cwd"].as_str().unwrap_or("");
    if raw_cwd.trim().is_empty() {
        return format!("{}missing workspace cwd in hook payload (fail closed).", PREFIX);
    }
    let mut target_raw = String::new();
    for key in TARGET_KEYS.iter() {
        let found = data["toolCall"]["args"][*key].as_str().unwrap_or("").trim().to_string();
        if !found.is_empty() {
            target_raw = found;
            break;
        }
    }
    if target_raw.is_empty() {
        return format!("{}could not extract target file path from tool arguments (fail closed).", PREFIX);
    }
    let Some(cwd) = absolute(raw_cwd, process_cwd, "~") else {
        return format!("{}cannot resolve the workspace cwd (fail closed).", PREFIX);
    };
    let Some(target) = absolute(&target_raw, &cwd, home) else {
        return format!("{}cannot resolve the target path (fail closed).", PREFIX);
    };
    for entry in owned.split(':') {
        if entry.trim().is_empty() {
            continue;
        }
        if let Some(root) = absolute(entry.trim(), &cwd, home) {
            if within(&target, &root) {
                return String::new();
            }
        }
    }
    format!("{}{} is outside STEAK_ANTIGRAVITY_OWNED_PATHS.", PREFIX, target)
}

pub fn hook_owned_paths() {
    let owned = env::var("STEAK_ANTIGRAVITY_OWNED_PATHS").unwrap_or_default().trim().to_string();
    let acp_host = env::var("STEAK_PI_ACP_HOST").unwrap_or_default() == "1";
    let mut reason = String::new();
    if !acp_host && !owned.is_empty() {
        let mut payload = String::new();
        let _ = std::io::stdin().read_to_string(&mut payload);
        let home = env::var("HOME").unwrap_or_default();
        let here = env::current_dir().map(|p| p.to_string_lossy().to_string()).unwrap_or_default();
        reason = owned_paths_reason(&payload, &owned, &home, &here);
    }
    emit(reason);
}

// ---- write-requires-read (port of parity.evaluate_write) ----

const OVERWRITE_TOOLS: [&str; 2] = ["write_file", "write_to_file"];
const SWARM_TOOLS: [&str; 4] = ["swarm", "post_message", "read_board", "swarm_wait"];
const STATE_MAX_BYTES: u64 = 1048576;

extern "C" {
    #[axiom]
    fn getuid() -> u32;
}

// `STEAK_ANTIGRAVITY_<name>` wins when set; otherwise `STEAK_PI_<name>`.
fn env_value(name: &str) -> String {
    let own = env::var(&format!("STEAK_ANTIGRAVITY_{}", name)).unwrap_or_default();
    if !own.trim().is_empty() {
        return own;
    }
    env::var(&format!("STEAK_PI_{}", name)).unwrap_or_default()
}

fn switched_off(value: &str) -> bool {
    let v = value.trim().to_lowercase();
    v == "0" || v == "off" || v == "false" || v == "no"
}

// Lexical normalisation of an absolute path, like os.path.normpath.
fn normalize(path: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    for part in path.split('/') {
        if part == ".." {
            parts.pop();
        } else if !part.is_empty() && part != "." {
            parts.push(part.to_string());
        }
    }
    format!("/{}", parts.join("/"))
}

// Antigravity may JSON-encode argument values; unwrap a quoted string once.
fn decode(value: &str) -> String {
    if value.len() >= 2 && value.starts_with("\"") && value.ends_with("\"") {
        if let Ok(v) = serde_json::from_str::<Value>(value) {
            if let Some(s) = v.as_str() {
                return s.to_string();
            }
        }
    }
    value.to_string()
}

// The tool arguments: `args`, else `arguments`; either may be a JSON string.
fn call_args(data: &Value) -> Value {
    let mut args = data["toolCall"]["args"].clone();
    if !args.is_object() && !args.is_string() {
        args = data["toolCall"]["arguments"].clone();
    }
    if let Some(text) = args.as_str() {
        return serde_json::from_str(text).unwrap_or(json!( {}));
    }
    args
}

fn write_target(args: &Value, cwd: &str, home: &str) -> Option<String> {
    for key in TARGET_KEYS.iter() {
        let value = decode(args[*key].as_str().unwrap_or(""));
        if value.trim().is_empty() {
            continue;
        }
        let mut raw = value.trim().to_string();
        if raw.starts_with("@") {
            raw = raw[1..].to_string();
        }
        if raw.is_empty() || raw.len() > 4096 || raw.contains("\0") {
            return None;
        }
        if raw == "~" {
            raw = home.to_string();
        } else if raw.starts_with("~/") {
            raw = format!("{}{}", home, &raw[1..]);
        }
        if !raw.starts_with("/") {
            if !cwd.starts_with("/") {
                return None;
            }
            raw = format!("{}/{}", cwd, raw);
        }
        return Some(normalize(&raw));
    }
    None
}

pub fn data_dir(home: &str) -> String {
    let configured = env::var("PLUGIN_DATA").unwrap_or_default().trim().to_string();
    if configured.is_empty() {
        format!("{}/.steak-antigravity/data", home)
    } else if configured.starts_with("~/") {
        format!("{}{}", home, &configured[1..])
    } else {
        configured
    }
}

fn warn(message: &str) {
    eprintln!("[steak-antigravity] {}", message);
}

// Files this conversation has read, from a state file only this user could have written.
fn known_files(data: &str, conversation: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let dir = format!("{}/parity", data);
    let Ok(folder) = fs::symlink_metadata(&dir) else {
        return out;
    };
    let uid = unsafe {
        getuid()
    };
    if !folder.is_dir() || folder.uid() != uid || folder.mode() & 0o022 != 0 {
        warn(&format!("parity state folder unsafe: {}", dir));
        return out;
    }
    let key = sha256::str(conversation.trim());
    let path = format!("{}/{}.json", dir, &key[..32]);
    let Ok(info) = fs::symlink_metadata(&path) else {
        return out;
    };
    if !info.is_file() || info.uid() != uid || info.len() > STATE_MAX_BYTES {
        warn(&format!("ignored unsafe or oversized parity state {}", path));
        return out;
    }
    let state: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap_or_default()).unwrap_or(json!( {}));
    if let Some(list) = state["known"].as_array() {
        for item in list.iter() {
            if let Some(s) = item.as_str() {
                out.push(s.to_string());
            }
        }
    }
    out
}

// Empty string means allow; anything else is the deny reason.
fn write_reason(payload: &str, data: &str, home: &str) -> String {
    let hook: Value = serde_json::from_str(payload).unwrap_or(json!( {}));
    let name = hook["toolCall"]["name"].as_str().unwrap_or("").trim().to_string();
    if !OVERWRITE_TOOLS.contains(&name.as_str()) {
        return String::new();
    }
    let cwd = hook["cwd"].as_str().unwrap_or("");
    let Some(target) = write_target(&call_args(&hook), cwd, home) else {
        warn(&format!("write-requires-read: no resolvable target path in {} arguments; allowed", name));
        return String::new();
    };
    let Ok(info) = fs::metadata(&target) else {
        return String::new();
    };
    if info.is_dir() {
        return String::new();
    }
    let conversation = hook["conversationId"].as_str().unwrap_or("");
    if conversation.trim().is_empty() {
        warn("write-requires-read: hook payload has no conversationId; allowed");
        return String::new();
    }
    let real = resolve(&target, 0).unwrap_or(target.clone());
    if known_files(data, conversation).contains(&real) {
        return String::new();
    }
    format!("steak-antigravity write-requires-read: {} already exists and has not been read in this conversation. Read it first (read_file), then use an edit tool to change it, or write it only after reading it. The operator can set STEAK_ANTIGRAVITY_WRITE_GUARD=off to disable this guard.", target)
}

// ---- delegation guard ----

fn tool_name(data: &Value) -> String {
    let nested = data["toolCall"]["name"].as_str().unwrap_or("").trim().to_string();
    if !nested.is_empty() {
        return nested;
    }
    let keys = ["tool_name", "toolName", "name"];
    for key in keys.iter() {
        let value = data[*key].as_str().unwrap_or("").trim().to_string();
        if !value.is_empty() {
            return value;
        }
    }
    String::new()
}

// Deny native subagents only when USAP is wanted here and can actually start.
fn delegation_reason(payload: &str, enforce: bool, in_ultraterm: bool, ready: bool) -> String {
    let data: Value = serde_json::from_str(payload).unwrap_or(json!( {}));
    let name = tool_name(&data);
    if SWARM_TOOLS.contains(&name.as_str()) || (!name.is_empty() && name != "invoke_subagent") {
        return String::new();
    }
    if (enforce || in_ultraterm) && ready {
        return "In UltraTerm, USAP is the shared delegation route. Use the `usap` MCP tools `ultraterm_subagents` and `ultraterm_hub` so waves share routing, caps, telemetry, and receipts across agents. Set STEAK_ANTIGRAVITY_ALLOW_NATIVE_SUBAGENTS=1 to override.".to_string();
    }
    String::new()
}

pub fn stdin_text() -> String {
    let mut payload = String::new();
    let _ = std::io::stdin().read_to_string(&mut payload);
    payload
}

fn emit(reason: String) {
    let out = if reason.is_empty() {
        json!( {
            "decision": "allow"
        })
    } else {
        json!( {
            "decision": "deny", "reason": reason
        })
    };
    println!("{}", out.to_string());
}

fn acp_host() -> bool {
    env::var("STEAK_PI_ACP_HOST").unwrap_or_default() == "1"
}

pub fn hook_write_requires_read() {
    let mut reason = String::new();
    if !acp_host() && !switched_off(&env_value("WRITE_GUARD")) {
        let home = env::var("HOME").unwrap_or_default();
        reason = write_reason(&stdin_text(), &data_dir(&home), &home);
    }
    emit(reason);
}

// `ready` says whether this binary's own USAP server can run; until it is ported the caller passes false.
pub fn hook_delegation(ready: bool) {
    let mut reason = String::new();
    if !acp_host() && env::var("STEAK_ANTIGRAVITY_ALLOW_NATIVE_SUBAGENTS").unwrap_or_default() != "1" {
        let enforce = env::var("STEAK_ANTIGRAVITY_USAP_ONLY").unwrap_or_default() == "1";
        let in_ultraterm = !env::var("ULTRATERM_TMUX_SESSION").unwrap_or_default().is_empty();
        reason = delegation_reason(&stdin_text(), enforce, in_ultraterm, ready);
    }
    emit(reason);
}

fn verdict(target: &str) -> String {
    let payload = json!( {
        "cwd": "/w", "toolCall": {
            "args": {
                "TargetFile": target
            }
        }
    }).to_string();
    owned_paths_reason(&payload, "src:/abs", "/home/u", "/")
}

#[test]
fn allows_inside_owned_roots() {
    assert!(verdict("src/a.ts").is_empty());
    assert!(verdict("/abs/b").is_empty());
}

#[test]
fn denies_outside_and_escapes() {
    assert!(!verdict("other/b.ts").is_empty());
    assert!(!verdict("src/../other").is_empty());
    assert!(!verdict("srcx/a").is_empty());
    assert!(!verdict("~/x").is_empty());
}

#[test]
fn fails_closed_without_cwd_or_target() {
    assert!(!owned_paths_reason("{}", "src", "/h", "/").is_empty());
    assert!(!owned_paths_reason("{\"cwd\":\"/w\"}", "src", "/h", "/").is_empty());
    assert!(!owned_paths_reason("not json", "src", "/h", "/").is_empty());
}

#[test]
fn write_guard_needs_a_read_first() {
    let dir = format!("{}/sa-guard-{}", env::temp_dir().to_string_lossy().to_string(), std::process::id());
    let _ = fs::create_dir_all(&format!("{}/parity", dir));
    let file = format!("{}/f", dir);
    let _ = fs::write(&file, "x");
    let payload = json!( {
        "conversationId": "c", "cwd": dir.clone(), "toolCall": {
            "name": "write_file", "args": {
                "path": "f"
            }
        }
    }).to_string();
    assert!(write_reason(&payload, &dir, "/h").contains("has not been read"));
    let key = sha256::str("c");
    let state = json!( {
        "known": [resolve(&file, 0).unwrap_or_default()]
    }).to_string();
    let _ = fs::write(&format!("{}/parity/{}.json", dir, &key[..32]), &state);
    assert!(write_reason(&payload, &dir, "/h").is_empty());
    assert!(write_reason(&payload.replace("\"f\"", "\"new\""), &dir, "/h").is_empty());
    assert!(write_reason(&payload.replace("write_file", "edit_file"), &dir, "/h").is_empty());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn delegation_denies_only_native_subagents_when_usap_can_run() {
    let call = "{\"toolCall\":{\"name\":\"invoke_subagent\"}}";
    assert!(!delegation_reason(call, false, true, true).is_empty());
    assert!(delegation_reason(call, false, true, false).is_empty());
    assert!(delegation_reason(call, false, false, true).is_empty());
    assert!(delegation_reason("{\"toolCall\":{\"name\":\"swarm\"}}", true, true, true).is_empty());
}

pub fn uid() -> u32 {
    unsafe {
        getuid()
    }
}
