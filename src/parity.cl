// Steak Pi session parity for the Antigravity hooks (port of lib/parity.py, provider-neutral).
// Everything fails open and every failure names its cause on stderr.
use std::env;
use std::fs;
use std::io:: {
    Read, Write
};
use std::os::unix::fs:: {
    MetadataExt, OpenOptionsExt, DirBuilderExt
};
use std::os::unix::process::CommandExt;
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use std::time:: {
    Instant, Duration, SystemTime, UNIX_EPOCH
};
use std::crypto::sha256;
use serde_json:: {
    json, Value
};

extern "C" {
    #[axiom]
    fn getuid() -> u32;
    #[axiom]
    fn flock(fd: i32, op: i32) -> i32;
    #[axiom]
    fn kill(pid: i32, sig: i32) -> i32;
}

#[cfg(target_os = "macos")]
const O_NOFOLLOW: i32 = 256;
#[cfg(target_os = "macos")]
const O_NONBLOCK: i32 = 4;
#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
const O_NOFOLLOW: i32 = 131072;
#[cfg(all(target_os = "linux", target_arch = "aarch64"))]
const O_NOFOLLOW: i32 = 32768;
#[cfg(target_os = "linux")]
const O_NONBLOCK: i32 = 2048;

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;

pub const STATE_MAX_AGE_SECONDS: i64 = 604800;
const TEMP_MAX_AGE_SECONDS: i64 = 3600;
const SWEEP_MAX_ENTRIES: usize = 4096;
const STATE_MAX_BYTES: u64 = 1048576;
const MAX_KNOWN_FILES: usize = 512;
const MAX_PATH_CHARS: usize = 4096;
const MAX_CUSTOM_RULES_CHARS: usize = 16000;
const MEMORY_DEFAULT_BUDGET: f64 = 6000.0;
const MEMORY_MAX_BUDGET: f64 = 8000.0;
const MEMORY_MAX_OUTPUT_BYTES: usize = 65536;
const MEMORY_MAX_MESSAGE_CHARS: usize = 12000;
const ROUTE_NOTICE_MAX_AGE_SECONDS: f64 = 900.0;
const ROUTE_NOTICE_MAX_BYTES: u64 = 16384;
const ROUTE_NOTICE_MAX_CHARS: usize = 4096;
const DELEGATION_NUDGE_AFTER: i64 = 40;

pub const DELEGATION_NUDGE_TEXT: &str = "[USAP] You have run many tool calls in a row without subagents. If any remaining part is independent of the rest (another repo or file set, research, a review, a separate fix), dispatch it now with ultraterm_subagents in one background wave and keep integrating here. If everything left is one tightly coupled change, continue.";

pub const GAUSS_DELEGATION_NUDGE_TEXT: &str = "[USAP] You have run many tool calls in a row without subagents. If any remaining part is independent of the rest (another repo or file set, research, a review, a separate fix), dispatch it now with usap_subagents in one background wave and keep integrating here. If everything left is one tightly coupled change, continue.";

const BRIEF_RULE: &str = "- Keep your reasoning short: pick the next step and take it. Do not restate the task, and do not narrate between tool calls.";

const WORK_RULES: &str = "Work rules:\n- Be economical with steps. Send independent tool calls together in one step (several reads, or several checks, at once) instead of one per step.\n- Gather context once. Do not re-read a file you just read or wrote, and do not list a directory twice.\n- For large files and logs, search or compute with a command instead of reading the whole file.\n- After a change, check it once: run the project's tests or check script when one exists, otherwise run the changed code. If it fails, fix it and run again. Report failures as failures.\n- A request with several parts is done only when every part is done. Change only what was asked.\n- Final reply: a few short lines saying what changed and how you checked it.";

const FILE_RULE: &str = "Files: a failed command is not proof a file is missing. Use read_file or `test -e` to check, and never replace a file you have not read. To add to a file, append (`>>`) or use an edit tool.";

pub fn warn(message: &str) {
    eprintln!("[steak-antigravity] {}", message);
}

pub fn uid() -> u32 {
    unsafe {
        getuid()
    }
}

pub fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn now_nanos() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)
}

pub fn clip(text: &str, max: usize) -> String {
    text.chars().take(max).collect::<String>()
}

pub fn home_dir() -> String {
    env::var("HOME").unwrap_or_default()
}

pub fn expand_home(path: &str, home: &str) -> String {
    if path == "~" {
        home.to_string()
    } else if path.starts_with("~/") {
        format!("{}{}", home, &path[1..])
    } else {
        path.to_string()
    }
}

pub fn plugin_data_dir() -> String {
    let home = home_dir();
    let configured = env::var("PLUGIN_DATA").unwrap_or_default().trim().to_string();
    if configured.is_empty() {
        format!("{}/.steak-antigravity/data", home)
    } else {
        expand_home(&configured, &home)
    }
}

// ---- switches and rules ----

// `STEAK_ANTIGRAVITY_<name>` wins when set; otherwise `STEAK_PI_<name>`.
pub fn env_value(name: &str) -> String {
    let own = env::var(&format!("STEAK_ANTIGRAVITY_{}", name)).unwrap_or_default();
    if !own.trim().is_empty() {
        return own;
    }
    env::var(&format!("STEAK_PI_{}", name)).unwrap_or_default()
}

fn falsy(value: &str) -> bool {
    let v = value.trim().to_lowercase();
    v == "0" || v == "off" || v == "false" || v == "no"
}

fn truthy(value: &str) -> bool {
    let v = value.trim().to_lowercase();
    v == "1" || v == "on" || v == "true" || v == "yes"
}

pub fn switched_off(name: &str) -> bool {
    falsy(&env_value(name))
}

pub fn write_guard_enabled() -> bool {
    !switched_off("WRITE_GUARD")
}

pub fn delegation_nudge_enabled() -> bool {
    !switched_off("DELEGATION_NUDGE")
}

fn compose_work_rules(custom: &str, brief: bool) -> String {
    let custom = custom.trim();
    if !custom.is_empty() {
        return clip(custom, MAX_CUSTOM_RULES_CHARS);
    }
    if brief {
        return WORK_RULES.replacen("Work rules:\n", &format!("Work rules:\n{}\n", BRIEF_RULE), 1);
    }
    WORK_RULES.to_string()
}

pub fn work_rules_text() -> String {
    if switched_off("WORK_RULES") {
        return String::new();
    }
    compose_work_rules(&env_value("WORK_RULES_TEXT"), truthy(&env_value("WORK_RULES_BRIEF")))
}

pub fn session_rules_message() -> String {
    let mut parts: Vec<String> = Vec::new();
    let rules = work_rules_text();
    if !rules.is_empty() {
        parts.push(rules);
    }
    if write_guard_enabled() {
        parts.push(FILE_RULE.to_string());
    }
    parts.join("\n\n")
}

// ---- files ----

// A regular file of this user, opened without following symlinks. Ok(None) when it does not exist.
pub fn read_owned(path: &str, max_bytes: u64) -> Result<Option<String>, String> {
    let mut file = match fs::OpenOptions::new().read(true).custom_flags(O_NOFOLLOW | O_NONBLOCK).open(path) {
        Ok(f) => f,
        Err(e) => {
            if fs::symlink_metadata(path).is_err() {
                return Ok(None);
            }
            return Err(e.to_string());
        }
    };
    let info = file.metadata().map_err(|e| e.to_string())?;
    if !info.is_file() || info.uid() != uid() || info.len() > max_bytes {
        return Err("unsafe or oversized file".to_string());
    }
    let mut bytes: Vec<u8> = Vec::new();
    file.read_to_end(&mut bytes).map_err(|e| e.to_string())?;
    Ok(Some(String::from_utf8_lossy(&bytes).to_string()))
}

pub fn verify_private_dir(path: &str) -> Result<(), String> {
    let info = fs::symlink_metadata(path).map_err(|e| format!("{} does not exist or is unreadable: {}", path, e))?;
    if !info.is_dir() {
        return Err(format!("{} is not a real directory", path));
    }
    if info.uid() != uid() {
        return Err(format!("{} is not owned by current user", path));
    }
    if info.mode() & 0o022 != 0 {
        return Err(format!("{} is group- or world-writable", path));
    }
    Ok(())
}

pub fn make_private_dir(path: &str) -> Result<(), String> {
    fs::DirBuilder::new().recursive(true).mode(0o700).create(path).map_err(|e| format!("cannot create {}: {}", path, e))
}

pub fn temp_name(path: &str) -> String {
    let cut = path.rfind('/').unwrap_or(0);
    format!("{}/.{}.{}.{}.tmp", &path[..cut], &path[cut + 1..], std::process::id(), now_nanos())
}

// Creates a new 0600 file; an existing path or symlink is an error. Returns (dev, ino).
pub fn create_private(path: &str, body: &str) -> Result<(u64, u64), String> {
    let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).custom_flags(O_NOFOLLOW).open(path).map_err(|e| format!("cannot create {}: {}", path, e))?;
    let info = file.metadata().map_err(|e| e.to_string())?;
    file.write_all(body.as_bytes()).map_err(|e| format!("cannot write {}: {}", path, e))?;
    Ok((info.dev(), info.ino()))
}

pub fn replace_private(path: &str, body: &str) -> Result<(u64, u64), String> {
    let tmp = temp_name(path);
    let made = create_private(&tmp, body);
    let done = match made {
        Ok(ids) => fs::rename(&tmp, path).map(|_| ids).map_err(|e| format!("cannot replace {}: {}", path, e)),
        Err(e) => Err(e),
    };
    if done.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    done
}

// An exclusive flock held until the returned file is dropped. `timeout_ms` 0 tries once.
pub fn lock_file(path: &str, timeout_ms: u64) -> Result<fs::File, String> {
    let file = fs::OpenOptions::new().write(true).create(true).mode(0o600).custom_flags(O_NOFOLLOW).open(path).map_err(|e| format!("cannot open lock {}: {}", path, e))?;
    let started = Instant::now();
    loop {
        let got = unsafe {
            flock(file.as_raw_fd(), LOCK_EX | LOCK_NB)
        };
        if got == 0 {
            return Ok(file);
        }
        if started.elapsed().as_millis() >= timeout_ms as u128 {
            return Err(format!("lock {} busy for {}ms", path, timeout_ms));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

pub fn lock_is_free(path: &str) -> bool {
    match fs::symlink_metadata(path) {
        Ok(info) => !info.is_file() || lock_file(path, 0).is_ok(),
        Err(_) => true,
    }
}

// ---- per-conversation state: <data>/parity/<sha256(conversationId)[:32]>.json (+ .lock) ----

pub fn conversation_key(conversation_id: &str) -> String {
    if conversation_id.trim().is_empty() {
        return String::new();
    }
    let digest = sha256::str(conversation_id.trim());
    digest[..32].to_string()
}

pub fn state_dir(data: &str, create: bool) -> Option<String> {
    let base = format!("{}/parity", data);
    if create {
        if let Err(e) = make_private_dir(&base) {
            warn(&format!("parity state folder unavailable ({})", e));
            return None;
        }
    } else if fs::symlink_metadata(&base).is_err() {
        return None;
    }
    if let Err(e) = verify_private_dir(&base) {
        warn(&format!("parity state folder unsafe: {}", e));
        return None;
    }
    Some(base)
}

// A JSON object from an owned file; anything else is an empty object with its cause on stderr.
pub fn load_state(path: &str) -> Value {
    match read_owned(path, STATE_MAX_BYTES) {
        Ok(Some(text)) => {
            let parsed: Value = serde_json::from_str(&text).unwrap_or(json!(null));
            if parsed.is_object() {
                return parsed;
            }
            warn(&format!("ignored non-object state file {}", path));
        }
        Ok(None) => {}
        Err(e) => {
            warn(&format!("ignored unreadable state {} ({})", path, e));
        }
    }
    json!( {})
}

pub fn save_state(path: &str, state: &Value) -> Result<(), String> {
    replace_private(path, &state.to_string()).map(|_| ())
}

pub fn sweep_stale_state(data: &str, now: i64) -> usize {
    let Some(base) = state_dir(data, false) else {
        return 0;
    };
    let Ok(entries) = fs::read_dir(&base) else {
        return 0;
    };
    let mut removed = 0;
    let mut seen = 0;
    for entry in entries {
        if seen >= SWEEP_MAX_ENTRIES {
            break;
        }
        seen += 1;
        let Ok(entry) = entry else {
            continue;
        };
        let path = entry.path().to_string_lossy().to_string();
        let name = path[path.rfind('/').unwrap_or(0) + 1..].to_string();
        let Ok(info) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !info.is_file() || info.uid() != uid() {
            continue;
        }
        let age = now - info.mtime();
        if name.starts_with(".") && name.ends_with(".tmp") {
            if age >= TEMP_MAX_AGE_SECONDS && fs::remove_file(&path).is_ok() {
                removed += 1;
            }
            continue;
        }
        let dot = name.find('.').unwrap_or(0);
        let stem = name[..dot].to_string();
        let suffix = name[dot..].to_string();
        let ours = stem.len() == 32 && stem.chars().all(|c| c.is_ascii_hexdigit()) && (suffix == ".json" || suffix == ".lock");
        if !ours || age < STATE_MAX_AGE_SECONDS {
            continue;
        }
        if suffix == ".json" && !lock_is_free(&format!("{}/{}.lock", base, stem)) {
            continue;
        }
        if fs::remove_file(&path).is_ok() {
            removed += 1;
        }
    }
    removed
}

// ---- tool classification ----

fn is_read_tool(name: &str) -> bool {
    name == "read_file" || name == "view_file"
}

fn is_overwrite_tool(name: &str) -> bool {
    name == "write_file" || name == "write_to_file"
}

fn is_edit_tool(name: &str) -> bool {
    name == "edit_file" || name == "replace_file_content" || name == "multi_replace_file_content"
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

fn arg_text(args: &Value, keys: &[&str]) -> Option<String> {
    for key in keys.iter() {
        if let Some(s) = args[*key].as_str() {
            return Some(decode(s));
        }
    }
    None
}

pub fn tool_name(payload: &Value) -> String {
    payload["toolCall"]["name"].as_str().unwrap_or("").trim().to_string()
}

// The tool arguments: `args`, else `arguments`; either may be a JSON string.
pub fn tool_args(payload: &Value) -> Value {
    let mut args = payload["toolCall"]["args"].clone();
    if !args.is_object() && !args.is_string() {
        args = payload["toolCall"]["arguments"].clone();
    }
    if let Some(text) = args.as_str() {
        args = serde_json::from_str(text).unwrap_or(json!( {}));
    }
    if args.is_object() {
        args
    } else {
        json!( {})
    }
}

fn names_any_tool(text: &str, tools: &[&str]) -> bool {
    for tool in tools.iter() {
        if text.ends_with(*tool) {
            let before = text[..text.len() - tool.len()].chars().last();
            match before {
                Some(c) => {
                    if !c.is_ascii_alphanumeric() {
                        return true;
                    }
                }
                None => {
                    return true;
                }
            }
        }
    }
    false
}

fn names_usap_tool(text: &str) -> bool {
    names_any_tool(text, &["ultraterm_subagents", "ultraterm_hub", "usap_subagents", "usap_hub"])
}

fn names_gauss_usap_tool(text: &str) -> bool {
    names_any_tool(text, &["usap_subagents", "usap_hub"])
}

fn uses_gauss_tools(name: &str, args: &Value) -> bool {
    let lower = name.to_lowercase();
    if lower.contains("gauss-tools") || names_gauss_usap_tool(name) {
        return true;
    }
    if !lower.contains("mcp") {
        return false;
    }
    for key in ["ServerName", "serverName", "server_name", "Server", "server", "McpServerName"].iter() {
        let value = decode(args[*key].as_str().unwrap_or(""));
        if value.trim().to_lowercase() == "gauss-tools" {
            return true;
        }
    }
    for key in ["ToolName", "toolName", "tool_name", "Tool", "tool", "Name", "name", "McpToolName"].iter() {
        let value = decode(args[*key].as_str().unwrap_or(""));
        let trimmed = value.trim();
        if trimmed.len() <= 256 && (trimmed.to_lowercase().contains("gauss-tools") || names_gauss_usap_tool(trimmed)) {
            return true;
        }
    }
    false
}

fn is_gauss_harness_name(value: &str) -> bool {
    value.trim().to_lowercase() == "gauss"
}

fn explicit_harness_env(lookup: &dyn Fn(&str) -> String) -> Option<String> {
    for key in ["ULTRATERM_HARNESS", "ULTRATERM_HARNESS_ID"].iter() {
        let value = lookup(key);
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    None
}

fn has_gauss_session_env(lookup: &dyn Fn(&str) -> String) -> bool {
    for key in ["GAUSS_SESSION_ID", "GAUSS_SESSION", "GAUSS_PARENT_PID", "GAUSS_TRANSCRIPT"].iter() {
        if !lookup(key).trim().is_empty() {
            return true;
        }
    }
    false
}

fn env_is_gauss_harness(lookup: &dyn Fn(&str) -> String) -> bool {
    if let Some(harness) = explicit_harness_env(lookup) {
        return is_gauss_harness_name(&harness);
    }
    has_gauss_session_env(lookup)
}

fn resolve_is_gauss_harness(persisted_harness: &str, lookup: &dyn Fn(&str) -> String) -> bool {
    if let Some(harness) = explicit_harness_env(lookup) {
        return is_gauss_harness_name(&harness);
    }
    if has_gauss_session_env(lookup) {
        return true;
    }
    is_gauss_harness_name(persisted_harness)
}

pub fn delegation_nudge_text_for(is_gauss: bool) -> &'static str {
    if is_gauss {
        GAUSS_DELEGATION_NUDGE_TEXT
    } else {
        DELEGATION_NUDGE_TEXT
    }
}

pub fn delegation_nudge_text() -> &'static str {
    delegation_nudge_text_for(env_is_gauss_harness(&|k| env::var(k).unwrap_or_default()))
}

// A USAP dispatch or hub call (direct or through call_mcp_tool) or native Antigravity delegation.
pub fn is_usap_dispatch(name: &str, args: &Value) -> bool {
    if ["swarm", "post_message", "read_board", "swarm_wait", "invoke_subagent"].contains(&name) || names_usap_tool(name) {
        return true;
    }
    if !name.to_lowercase().contains("mcp") {
        return false;
    }
    for key in ["ToolName", "toolName", "tool_name", "Tool", "tool", "Name", "name", "McpToolName"].iter() {
        let value = decode(args[*key].as_str().unwrap_or(""));
        if value.len() <= 256 && names_usap_tool(value.trim()) {
            return true;
        }
    }
    false
}

fn truthy_value(value: &Value) -> bool {
    !(value.is_null() || value.as_bool() == Some(false) || value.as_str() == Some("") || value.as_i64() == Some(0))
}

pub fn tool_failed(payload: &Value) -> bool {
    if truthy_value(&payload["error"]) || truthy_value(&payload["isError"]) || truthy_value(&payload["toolCall"]["error"]) || truthy_value(&payload["toolCall"]["isError"]) {
        return true;
    }
    if payload["status"].as_str().unwrap_or("").to_uppercase() == "ERROR" {
        return true;
    }
    let marker = "exited with code ";
    for key in ["toolOutput", "output", "result", "toolResult"].iter() {
        let text = clip(payload[*key].as_str().unwrap_or(""), 4096);
        if let Some(at) = text.find(marker) {
            let code: String = text[at + marker.len()..].chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect::<String>();
            if !code.is_empty() && code != "0" {
                return true;
            }
        }
    }
    false
}

// Lexical normalisation of an absolute path, like os.path.normpath.
pub fn normalize(path: &str) -> String {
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

fn resolve_path(cwd: &str, raw: &str) -> Option<String> {
    let mut raw = raw.trim().to_string();
    if raw.starts_with("@") {
        raw = raw[1..].to_string();
    }
    if raw.is_empty() || raw.len() > MAX_PATH_CHARS || raw.contains("\0") {
        return None;
    }
    let mut path = expand_home(&raw, &home_dir());
    if !path.starts_with("/") {
        if !cwd.starts_with("/") {
            return None;
        }
        path = format!("{}/{}", cwd, path);
    }
    Some(normalize(&path))
}

fn is_file(path: &str) -> bool {
    fs::metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

pub fn target_path(args: &Value, cwd: &str, scan_values: bool) -> Option<String> {
    for key in ["Path", "path", "file_path", "TargetFile", "AbsolutePath", "FilePath"].iter() {
        let value = decode(args[*key].as_str().unwrap_or(""));
        if !value.trim().is_empty() {
            return resolve_path(cwd, &value);
        }
    }
    if scan_values {
        // A read tool with an unexpected argument name: the first value naming a file.
        if let Some(map) = args.as_object() {
            for (_, raw) in map.iter() {
                let value = decode(raw.as_str().unwrap_or(""));
                if value.contains("/") && value.len() <= MAX_PATH_CHARS {
                    if let Some(found) = resolve_path(cwd, &value) {
                        if is_file(&found) {
                            return Some(found);
                        }
                    }
                }
            }
        }
    }
    None
}

fn separator(c: char) -> bool {
    c.is_whitespace() || ";&|()<>`".contains(c)
}

fn prints_contents(command: &str) -> bool {
    let chars: Vec<char> = command.chars().collect::<Vec<char>>();
    let mut word = String::new();
    let mut boundary = true;
    for c in chars.iter() {
        let c = *c;
        if c.is_whitespace() && boundary && ["cat", "head", "tail", "nl", "sed", "awk", "less", "more", "bat"].contains(&word.as_str()) {
            return true;
        }
        if c.is_whitespace() || ";&|(`".contains(c) {
            word = String::new();
            boundary = true;
        } else {
            word.push(c);
        }
    }
    false
}

// `*` matching within one path component.
fn star_match(pattern: &str, name: &str) -> bool {
    let parts: Vec<String> = pattern.split('*').map(|p| p.to_string()).collect::<Vec<String>>();
    if parts.len() == 1 {
        return pattern == name;
    }
    if !name.starts_with(parts[0].as_str()) {
        return false;
    }
    let mut at = parts[0].len();
    for i in 1..parts.len() - 1 {
        match name[at..].find(parts[i].as_str()) {
            Some(n) => {
                at += n + parts[i].len();
            }
            None => {
                return false;
            }
        }
    }
    name[at..].ends_with(parts[parts.len() - 1].as_str())
}

fn push_unique(list: &mut Vec<String>, item: String) {
    if list.len() < 256 && !list.contains(&item) {
        list.push(item);
    }
}

// Existing files a contents-printing shell command names.
pub fn files_shown_by(cwd: &str, command: &str) -> Vec<String> {
    let mut shown: Vec<String> = Vec::new();
    if command.len() > 20000 || cwd.is_empty() || !prints_contents(command) {
        return shown;
    }
    let mut spaced = String::new();
    for c in command.chars() {
        spaced.push(if separator(c) {
            ' '
        } else {
            c
        });
    }
    let mut tokens = 0;
    for raw in spaced.split(' ') {
        if raw.is_empty() {
            continue;
        }
        tokens += 1;
        if tokens > 512 {
            break;
        }
        let token = raw.trim_matches(|c| c == '"' || c == '\'').to_string();
        if token.is_empty() || token.starts_with("-") || token.contains("$") || token.len() > 1024 {
            continue;
        }
        let full = if token.starts_with("/") {
            token.clone()
        } else {
            format!("{}/{}", cwd, token)
        };
        if !token.contains("*") {
            let path = normalize(&full);
            if is_file(&path) {
                push_unique(&mut shown, path);
            }
            continue;
        }
        let slash = full.rfind('/').unwrap_or(0);
        let folder = full[..slash].to_string();
        let name = full[slash + 1..].to_string();
        if folder.contains("*") || name.contains("**") {
            continue;
        }
        let directory = normalize(&folder);
        let Ok(listing) = fs::read_dir(&directory) else {
            continue;
        };
        let mut names: Vec<String> = Vec::new();
        for entry in listing {
            if let Ok(entry) = entry {
                let path = entry.path().to_string_lossy().to_string();
                names.push(path[path.rfind('/').unwrap_or(0) + 1..].to_string());
            }
        }
        names.sort();
        for entry in names.iter() {
            if entry.starts_with(".") && !name.starts_with(".") {
                continue;
            }
            let path = format!("{}/{}", directory, entry);
            if star_match(&name, entry) && is_file(&path) {
                push_unique(&mut shown, path);
            }
        }
    }
    shown
}

pub fn real_path(path: &str) -> String {
    fs::canonicalize(path).map(|p| p.to_string_lossy().to_string()).unwrap_or(path.to_string())
}

fn add_known(state: &mut Value, paths: &Vec<String>) -> bool {
    let mut known: Vec<String> = Vec::new();
    if let Some(list) = state["known"].as_array() {
        for item in list.iter() {
            if let Some(s) = item.as_str() {
                known.push(s.to_string());
            }
        }
    }
    let mut changed = false;
    for path in paths.iter() {
        let real = real_path(path);
        if real.len() > MAX_PATH_CHARS || known.last() == Some(&real) {
            continue;
        }
        known.retain(|k| *k != real);
        known.push(real);
        changed = true;
    }
    if changed {
        while known.len() > MAX_KNOWN_FILES {
            known.remove(0);
        }
        state["known"] = json!(known);
    }
    changed
}

// ---- PostToolUse: read tracking and the delegation counter ----

fn record_post_tool_with_env(payload: &Value, data: &str, env_lookup: &dyn Fn(&str) -> String) {
    let key = conversation_key(payload["conversationId"].as_str().unwrap_or(""));
    let track_reads = write_guard_enabled();
    let count_calls = delegation_nudge_enabled();
    if key.is_empty() || (!track_reads && !count_calls) {
        return;
    }
    let name = tool_name(payload);
    let args = tool_args(payload);
    let cwd = payload["cwd"].as_str().unwrap_or("").to_string();
    let mut seen: Vec<String> = Vec::new();
    if track_reads && !name.is_empty() && !tool_failed(payload) {
        if is_read_tool(&name) || is_overwrite_tool(&name) || is_edit_tool(&name) {
            if let Some(path) = target_path(&args, &cwd, is_read_tool(&name)) {
                seen.push(path);
            }
        } else if name == "run_command" {
            let command = arg_text(&args, &["CommandLine", "command", "cmd", "Command"]).unwrap_or_default();
            let run_cwd = arg_text(&args, &["Cwd", "cwd", "WorkingDirectory"]).unwrap_or_default();
            let base_cwd = if run_cwd.starts_with("/") {
                run_cwd
            } else {
                cwd.clone()
            };
            seen = files_shown_by(&base_cwd, &command);
        }
    }
    if seen.is_empty() && !count_calls {
        return;
    }
    let dispatch = count_calls && is_usap_dispatch(&name, &args);
    let gauss_tools = count_calls && explicit_harness_env(env_lookup).is_none() && uses_gauss_tools(&name, &args);
    let Some(base) = state_dir(data, true) else {
        return;
    };
    let Ok(_lock) = lock_file(&format!("{}/{}.lock", base, key), 1000).map_err(|e| warn(&format!("parity state update failed ({})", e))) else {
        return;
    };
    let path = format!("{}/{}.json", base, key);
    let mut state = load_state(&path);
    let mut changed = !seen.is_empty() && add_known(&mut state, &seen);
    if count_calls {
        if gauss_tools {
            state["harness"] = json!("gauss");
        }
        if dispatch {
            state["serialCalls"] = json!(0);
            state["nudgePending"] = json!(false);
        } else {
            let previous = state["serialCalls"].as_i64().unwrap_or(0);
            let mut serial = if previous >= 0 {
                previous + 1
            } else {
                1
            };
            if serial >= DELEGATION_NUDGE_AFTER {
                state["nudgePending"] = json!(true);
                serial = 0;
            }
            state["serialCalls"] = json!(serial);
        }
        changed = true;
    }
    if changed {
        state["updatedAt"] = json!(now_secs());
        if let Err(e) = save_state(&path, &state) {
            warn(&format!("parity state update failed ({})", e));
        }
    }
}

pub fn record_post_tool(payload: &Value, data: &str) {
    record_post_tool_with_env(payload, data, &|k| env::var(k).unwrap_or_default());
}

// ---- PreToolUse: write-requires-read ----

pub fn evaluate_write(payload: &Value, data: &str) -> Value {
    let allow = json!( {
        "decision": "allow"
    });
    let name = tool_name(payload);
    if !write_guard_enabled() || !is_overwrite_tool(&name) {
        return allow;
    }
    let cwd = payload["cwd"].as_str().unwrap_or("");
    let Some(target) = target_path(&tool_args(payload), cwd, false) else {
        warn(&format!("write-requires-read: no resolvable target path in {} arguments; allowed", name));
        return allow;
    };
    let Ok(info) = fs::metadata(&target) else {
        return allow;
    };
    if info.is_dir() {
        return allow;
    }
    let key = conversation_key(payload["conversationId"].as_str().unwrap_or(""));
    if key.is_empty() {
        warn("write-requires-read: hook payload has no conversationId; allowed");
        return allow;
    }
    if let Some(base) = state_dir(data, false) {
        let state = load_state(&format!("{}/{}.json", base, key));
        let real = real_path(&target);
        if let Some(list) = state["known"].as_array() {
            if list.iter().any(|k| k.as_str() == Some(real.as_str())) {
                return allow;
            }
        }
    }
    json!( {
        "decision": "deny", "reason": format!("steak-antigravity write-requires-read: {} already exists and has not been read in this conversation. Read it first (read_file), then use an edit tool to change it, or write it only after reading it. The operator can set STEAK_ANTIGRAVITY_WRITE_GUARD=off to disable this guard.", target)
    })
}

// ---- UltraTerm memory ----

pub fn memory_vault(home: &str) -> String {
    format!("{}/.ultraterm/memory", home)
}

// None when the settings say `"enabled": false`.
pub fn memory_settings(home: &str) -> Option<Value> {
    let configured = env::var("ULTRATERM_MEMORY_CONFIG").unwrap_or_default().trim().to_string();
    let path = if configured.is_empty() {
        format!("{}/.config/ultraterm/memory.json", home)
    } else {
        expand_home(&configured, home)
    };
    let mut settings = json!( {});
    let loose = fs::symlink_metadata(&path).map(|m| m.mode() & 0o022 != 0).unwrap_or(false);
    let read = if loose {
        Err("group- or world-writable".to_string())
    } else {
        read_owned(&path, 65536)
    };
    match read {
        Ok(Some(text)) => {
            match serde_json::from_str::<Value>(&text) {
                Ok(value) => {
                    if value.is_object() {
                        settings = value;
                    }
                }
                Err(e) => warn(&format!("UltraTerm memory settings {} ignored ({}); using defaults", path, e)),
            }
        }
        Ok(None) => {}
        Err(e) => warn(&format!("UltraTerm memory settings {} ignored ({}); using defaults", path, e)),
    }
    if settings["enabled"].as_bool() == Some(false) {
        None
    } else {
        Some(settings)
    }
}

// Resolves existing ancestors too: the vault need not exist yet. None on a dangling link.
fn canonical(path: &str) -> Option<String> {
    if let Ok(real) = fs::canonicalize(path) {
        return Some(real.to_string_lossy().to_string());
    }
    if fs::symlink_metadata(path).is_ok() {
        return None;
    }
    let cut = path.rfind('/')?;
    if cut == 0 {
        return Some(path.to_string());
    }
    let parent = canonical(&path[..cut])?;
    Some(format!("{}/{}", parent, &path[cut + 1..]))
}

pub fn generic_vault_separated(home: &str) -> bool {
    let Some(generic) = canonical(&memory_vault(home)) else {
        return false;
    };
    let Some(private) = canonical(&format!("{}/.ultraterm/vocabulary-memory", home)) else {
        return false;
    };
    generic != private && !private.starts_with(&format!("{}/", generic)) && !generic.starts_with(&format!("{}/", private))
}

pub fn memory_context_args(config: &Value, cwd: &str, home: &str) -> Vec<String> {
    let requested = config["budget"].as_f64().unwrap_or(0.0);
    let mut budget = if requested > 0.0 {
        requested
    } else {
        MEMORY_DEFAULT_BUDGET
    };
    if budget > MEMORY_MAX_BUDGET {
        budget = MEMORY_MAX_BUDGET;
    }
    let mut args: Vec<String> = vec!["memory".to_string(), "context".to_string(), "--budget".to_string(), format!("{}", budget as i64), "--harness".to_string(), "antigravity".to_string(), "--heading".to_string(), "UltraTerm memory".to_string(), "--vault".to_string(), memory_vault(home)];
    let trimmed = cwd.trim_end_matches('/');
    let project = match config["project"].as_str() {
        Some(p) => p.to_string(),
        None => trimmed[trimmed.rfind('/').map(|n| n + 1).unwrap_or(0)..].to_string(),
    }.to_lowercase();
    if !project.is_empty() && project != "/" {
        args.push("--project".to_string());
        args.push(project);
    }
    args
}

pub fn memory_propose_rule(retex: &str, home: &str) -> String {
    format!("When the operator corrects you or states a durable rule, propose it: `{} memory propose --op add --vault {} --lean --json '{{\"key\":\"global/<slug>\",\"kind\":\"correction\",\"title\":\"<one-line rule>\",\"body\":\"<why, how to apply>\",\"evidence\":[\"operator:<YYYY-MM-DD>\"],\"certainty\":\"observed\"}}'` (kind: correction|gotcha|decision|procedure|preference; key scope global or project-<name>; reinforce an existing one with `--op upvote --key <key> --evidence operator:<date>`). Never promote, reject or retire without the operator's explicit instruction.", retex, memory_vault(home))
}

fn executable(path: &str) -> bool {
    fs::metadata(path).map(|m| m.is_file() && m.mode() & 0o111 != 0).unwrap_or(false)
}

pub fn retex_binary(home: &str) -> Option<String> {
    let configured = env::var("RETEX_BIN").unwrap_or_default().trim().to_string();
    if !configured.is_empty() && executable(&configured) {
        return Some(configured);
    }
    let candidate = format!("{}/.ultraterm/bin/retex", home);
    if executable(&candidate) {
        Some(candidate)
    } else {
        None
    }
}

// Runs in its own process group with a time limit; output goes through private files.
fn run_bounded(program: &str, args: &Vec<String>, timeout_ms: u64, cwd: &str) -> Result<String, String> {
    let base = format!("{}/steak-antigravity-{}-{}", env::temp_dir().to_string_lossy().to_string(), std::process::id(), now_nanos());
    let out_path = format!("{}.out", base);
    let err_path = format!("{}.err", base);
    let out = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&out_path).map_err(|e| e.to_string())?;
    let err = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&err_path).map_err(|e| e.to_string())?;
    let mut command = Command::new(program);
    command.args(args.clone()).stdin(Stdio::null()).stdout(Stdio::from(out)).stderr(Stdio::from(err)).process_group(0);
    if fs::metadata(cwd).map(|m| m.is_dir()).unwrap_or(false) {
        command.current_dir(cwd);
    }
    let result = match command.spawn() {
        Err(e) => Err(format!("could not start {} ({})", program, e)),
        Ok(mut child) => {
            let started = Instant::now();
            loop {
                match child.try_wait() {
                    Err(e) => break Err(e.to_string()),
                    Ok(Some(status)) => {
                        let text = fs::read_to_string(&out_path).unwrap_or_default();
                        if status.success() {
                            break Ok(text);
                        }
                        let mut detail = fs::read_to_string(&err_path).unwrap_or_default().trim().to_string();
                        if detail.is_empty() {
                            detail = text.trim().to_string();
                        }
                        break Err(format!("exited {}: {}", status.code().unwrap_or(-1), clip(&detail, 200)));
                    }
                    Ok(None) => {
                        if started.elapsed().as_millis() >= timeout_ms as u128 {
                            unsafe {
                                kill(-(child.id() as i32), 9);
                            }
                            let _ = child.wait();
                            break Err(format!("timed out after {}ms", timeout_ms));
                        }
                        std::thread::sleep(Duration::from_millis(20));
                    }
                }
            }
        }
    };
    let _ = fs::remove_file(&out_path);
    let _ = fs::remove_file(&err_path);
    result
}

// The UltraTerm memory system message; None when memory is off, not set up, or retex is absent.
pub fn memory_message(cwd: &str, home: &str) -> Option<String> {
    if falsy(&env::var("STEAK_ANTIGRAVITY_MEMORY").unwrap_or_default()) || env::var("ULTRADREAM_IN_DREAM").unwrap_or_default() == "1" {
        return None;
    }
    let retex = retex_binary(home)?;
    let config = memory_settings(home)?;
    if !generic_vault_separated(home) || fs::metadata(&format!("{}/.retex", memory_vault(home))).is_err() {
        return None;
    }
    let mut pack = String::new();
    match run_bounded(&retex, &memory_context_args(&config, cwd, home), 4000, cwd) {
        Err(cause) => warn(&format!("UltraTerm memory unavailable (retex memory context {})", cause)),
        Ok(out) => {
            if out.len() > MEMORY_MAX_OUTPUT_BYTES {
                warn(&format!("UltraTerm memory unavailable (retex memory context printed {} bytes, over 64 KiB)", out.len()));
            } else if out.trim().chars().count() > MEMORY_MAX_BUDGET as usize {
                warn("UltraTerm memory pack exceeds the budget; pack skipped");
            } else {
                pack = out.trim().to_string();
            }
        }
    }
    let rule = memory_propose_rule(&retex, home);
    let body = if pack.is_empty() {
        format!("## UltraTerm memory\n\n{}", rule)
    } else {
        format!("{}\n\n{}", pack, rule)
    };
    Some(clip(&format!("<ultraterm-memory>\n{}\n</ultraterm-memory>", body), MEMORY_MAX_MESSAGE_CHARS))
}

// ---- PreInvocation: route availability notice and the delegation nudge ----

fn read_route_notice_file(path: &str, now: i64) -> Option<String> {
    let text = match read_owned(path, ROUTE_NOTICE_MAX_BYTES) {
        Ok(Some(t)) => t,
        Ok(None) => return None,
        Err(e) => {
            warn(&format!("ignored route notice file {} ({})", path, e));
            return None;
        }
    };
    let record: Value = serde_json::from_str(&text).unwrap_or(json!(null));
    let Some(at) = record["at"].as_f64() else {
        warn(&format!("ignored route notice file {}: needs numeric `at` and string `text`", path));
        return None;
    };
    let Some(body) = record["text"].as_str() else {
        warn(&format!("ignored route notice file {}: needs numeric `at` and string `text`", path));
        return None;
    };
    let seconds = if at > 100000000000.0 {
        at / 1000.0
    } else {
        at
    };
    if now as f64 - seconds >= ROUTE_NOTICE_MAX_AGE_SECONDS {
        return None;
    }
    let mut clean = String::new();
    for c in body.chars() {
        if c == '\t' || c == '\n' || c == '\r' || !c.is_ascii_control() {
            clean.push(c);
        }
    }
    let clean = clip(clean.trim(), ROUTE_NOTICE_MAX_CHARS);
    if clean.is_empty() {
        None
    } else {
        Some(clean)
    }
}

// The fresh notice of the nearest ancestor PID; `ancestors` runs only when a PID file exists.
pub fn read_route_notice(data: &str, ancestors: &dyn Fn() -> Vec<i64>, now: i64) -> Option<String> {
    let folder = format!("{}/usap-route-notice", data);
    let Ok(listing) = fs::read_dir(&folder) else {
        return None;
    };
    let mut pids: Vec<String> = Vec::new();
    for entry in listing {
        let Ok(entry) = entry else {
            continue;
        };
        let path = entry.path().to_string_lossy().to_string();
        let name = path[path.rfind('/').unwrap_or(0) + 1..].to_string();
        if name.ends_with(".json") && name.len() > 5 && name[..name.len() - 5].chars().all(|c| c.is_ascii_digit()) {
            pids.push(name[..name.len() - 5].to_string());
        }
    }
    if pids.is_empty() {
        return None;
    }
    for pid in ancestors() {
        let text = format!("{}", pid);
        if pids.contains(&text) {
            return read_route_notice_file(&format!("{}/{}.json", folder, text), now);
        }
    }
    None
}

fn pre_invocation_messages_with_env(
conversation_id: &str,
data: &str,
notice: Option<String>,
is_child: &dyn Fn(&str) -> bool,
usap_ready: &dyn Fn() -> bool,
env_lookup: &dyn Fn(&str) -> String,
) -> Vec<String> {
    let mut messages: Vec<String> = Vec::new();
    let key = conversation_key(conversation_id);
    if key.is_empty() {
        return messages;
    }
    let notice = notice.unwrap_or_default();
    let Some(base) = state_dir(data, !notice.is_empty()) else {
        return messages;
    };
    let path = format!("{}/{}.json", base, key);
    let peek = load_state(&path);
    let notice_hash = if notice.is_empty() {
        String::new()
    } else {
        sha256::str(&notice)[..16].to_string()
    };
    let want_notice = !notice.is_empty() && peek["routeNoticeHash"].as_str() != Some(notice_hash.as_str());
    let want_nudge = delegation_nudge_enabled() && peek["nudgePending"].as_bool() == Some(true);
    if !want_notice && !want_nudge {
        return messages;
    }
    let mut deliver_nudge = false;
    if want_nudge {
        if is_child(conversation_id) {
            warn("delegation nudge skipped: this is a child conversation");
        } else if !usap_ready() {
            warn("delegation nudge skipped: USAP runtime unavailable");
        } else {
            deliver_nudge = true;
        }
    }
    let Ok(_lock) = lock_file(&format!("{}/{}.lock", base, key), 1000).map_err(|e| warn(&format!("parity state update failed ({})", e))) else {
        return messages;
    };
    let mut state = load_state(&path);
    let mut changed = false;
    if want_notice && state["routeNoticeHash"].as_str() != Some(notice_hash.as_str()) {
        state["routeNoticeHash"] = json!(notice_hash);
        messages.push(notice);
        changed = true;
    }
    if want_nudge && state["nudgePending"].as_bool() == Some(true) {
        state["nudgePending"] = json!(false);
        if deliver_nudge {
            let is_gauss = resolve_is_gauss_harness(state["harness"].as_str().unwrap_or(""), env_lookup);
            messages.push(delegation_nudge_text_for(is_gauss).to_string());
        }
        changed = true;
    }
    if changed {
        state["updatedAt"] = json!(now_secs());
        if let Err(e) = save_state(&path, &state) {
            warn(&format!("parity state update failed ({})", e));
        }
    }
    messages
}

pub fn pre_invocation_messages(
conversation_id: &str,
data: &str,
notice: Option<String>,
is_child: &dyn Fn(&str) -> bool,
usap_ready: &dyn Fn() -> bool,
) -> Vec<String> {
    pre_invocation_messages_with_env(conversation_id, data, notice, is_child, usap_ready, &|k| env::var(k).unwrap_or_default())
}

fn test_dir(tag: &str) -> String {
    let dir = format!("{}/sa-parity-{}-{}", env::temp_dir().to_string_lossy().to_string(), tag, std::process::id());
    let _ = fs::remove_dir_all(&dir);
    let _ = make_private_dir(&dir);
    real_path(&dir)
}

#[test]
fn classifies_tools_and_failures() {
    assert!(is_usap_dispatch("mcp__usap__ultraterm_hub", &json!( {})));
    assert!(is_usap_dispatch("call_mcp_tool", &json!( {
        "ToolName": "\"ultraterm_subagents\""
    })));
    assert!(!is_usap_dispatch("myultraterm_hub", &json!( {})));
    assert!(tool_failed(&json!( {
        "output": "process exited with code 2"
    })));
    assert!(!tool_failed(&json!( {
        "output": "process exited with code 0", "error": ""
    })));
    assert!(compose_work_rules("", true).contains("reasoning short"));
    assert!(compose_work_rules(" mine ", false) == "mine");
}

#[test]
fn shell_reads_are_tracked_then_writes_allowed() {
    let dir = test_dir("write");
    let _ = fs::write(&format!("{}/a.txt", dir), "x");
    assert!(files_shown_by(&dir, "cat *.txt | wc").len() == 1);
    assert!(files_shown_by(&dir, "ls a.txt").is_empty());
    let write = json!( {
        "conversationId": "c", "cwd": dir.clone(), "toolCall": {
            "name": "write_file", "args": {
                "path": "a.txt"
            }
        }
    });
    assert!(evaluate_write(&write, &dir)["decision"].as_str() == Some("deny"));
    record_post_tool(&json!( {
        "conversationId": "c", "cwd": dir.clone(), "toolCall": {
            "name": "run_command", "args": {
                "CommandLine": "head a.txt"
            }
        }
    }), &dir);
    assert!(evaluate_write(&write, &dir)["decision"].as_str() == Some("allow"));
    assert!(sweep_stale_state(&dir, now_secs() + STATE_MAX_AGE_SECONDS + 1) == 2);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn nudges_once_after_forty_calls_and_notice_once() {
    let dir = test_dir("nudge");
    let call = json!( {
        "conversationId": "n", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool(&call, &dir);
    }
    let got = pre_invocation_messages("n", &dir, Some("route".to_string()), &|_| false, &|| true);
    assert!(got.len() == 2);
    assert!(pre_invocation_messages("n", &dir, Some("route".to_string()), &|_| false, &|| true).is_empty());
    let _ = make_private_dir(&format!("{}/usap-route-notice", dir));
    let _ = fs::write(&format!("{}/usap-route-notice/7.json", dir), "{\"at\":1000,\"text\":\"down\"}");
    assert!(read_route_notice(&dir, &|| vec![7], 1100) == Some("down".to_string()));
    assert!(read_route_notice(&dir, &|| vec![7], 3000).is_none());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn gauss_usap_tools_reset_delegation_counter() {
    assert!(is_usap_dispatch("usap_subagents", &json!( {})));
    assert!(is_usap_dispatch("usap_hub", &json!( {})));
    assert!(is_usap_dispatch("gauss-tools/usap_subagents", &json!( {})));
    assert!(is_usap_dispatch("gauss-tools/usap_hub", &json!( {})));
    assert!(is_usap_dispatch("mcp__gauss-tools__usap_subagents", &json!( {})));
    assert!(is_usap_dispatch("call_mcp_tool", &json!( {
        "ServerName": "gauss-tools", "ToolName": "usap_subagents"
    })));
    assert!(is_usap_dispatch("call_mcp_tool", &json!( {
        "ServerName": "gauss-tools", "ToolName": "\"usap_hub\""
    })));
    assert!(is_usap_dispatch("call_mcp_tool", &json!( {
        "ServerName": "gauss-tools", "ToolName": "gauss-tools/usap_subagents"
    })));
    assert!(!is_usap_dispatch("call_mcp_tool", &json!( {
        "ServerName": "gauss-tools", "ToolName": "bash"
    })));
    assert!(!is_usap_dispatch("myusap_hub", &json!( {})));
    assert!(!is_usap_dispatch("myusap_subagents", &json!( {})));

    let dir = test_dir("gauss-reset");
    let empty_env = &|_: &str| String::new();
    let base = state_dir(&dir, true).unwrap();

    // Direct usap_subagents and usap_hub reset serialCalls and clear nudgePending.
    for (conv, tool) in [("g-direct-sub", "usap_subagents"), ("g-direct-hub", "usap_hub")].iter() {
        let non_usap = json!( {
            "conversationId": *conv, "toolCall": {
                "name": "grep_search", "args": {}
            }
        });
        for _ in 0..40 {
            record_post_tool_with_env(&non_usap, &dir, empty_env);
        }
        record_post_tool_with_env(&non_usap, &dir, empty_env);
        let before = load_state(&format!("{}/{}.json", base, conversation_key(conv)));
        assert!(before["nudgePending"].as_bool() == Some(true));
        assert!(before["serialCalls"].as_i64() == Some(1));

        let dispatch = json!( {
            "conversationId": *conv, "toolCall": {
                "name": *tool, "args": {}
            }
        });
        record_post_tool_with_env(&dispatch, &dir, empty_env);
        let after = load_state(&format!("{}/{}.json", base, conversation_key(conv)));
        assert!(after["serialCalls"].as_i64() == Some(0));
        assert!(after["nudgePending"].as_bool() == Some(false));
        assert!(pre_invocation_messages_with_env(conv, &dir, None, &|_| false, &|| true, empty_env).is_empty());
    }

    // call_mcp_tool with usap_subagents and usap_hub reset serialCalls and clear nudgePending.
    for (conv, tool) in [("g-mcp-sub", "usap_subagents"), ("g-mcp-hub", "usap_hub")].iter() {
        let non_usap = json!( {
            "conversationId": *conv, "toolCall": {
                "name": "call_mcp_tool", "args": {
                    "ServerName": "gauss-tools", "ToolName": "bash"
                }
            }
        });
        for _ in 0..40 {
            record_post_tool_with_env(&non_usap, &dir, empty_env);
        }
        record_post_tool_with_env(&non_usap, &dir, empty_env);
        let before = load_state(&format!("{}/{}.json", base, conversation_key(conv)));
        assert!(before["nudgePending"].as_bool() == Some(true));
        assert!(before["serialCalls"].as_i64() == Some(1));

        let dispatch = json!( {
            "conversationId": *conv, "toolCall": {
                "name": "call_mcp_tool", "args": {
                    "ServerName": "gauss-tools", "ToolName": *tool
                }
            }
        });
        record_post_tool_with_env(&dispatch, &dir, empty_env);
        let after = load_state(&format!("{}/{}.json", base, conversation_key(conv)));
        assert!(after["serialCalls"].as_i64() == Some(0));
        assert!(after["nudgePending"].as_bool() == Some(false));
        assert!(pre_invocation_messages_with_env(conv, &dir, None, &|_| false, &|| true, empty_env).is_empty());
    }

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn delegation_nudge_text_matches_harness() {
    let dir = test_dir("nudge-harness");
    let empty_env = &|_: &str| String::new();
    let base = state_dir(&dir, true).unwrap();

    let call_agy = json!( {
        "conversationId": "agy-conv", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_agy, &dir, empty_env);
    }
    let agy_msgs = pre_invocation_messages_with_env("agy-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS_ID" {
            "antigravity".to_string()
        } else {
            String::new()
        }
    });
    assert!(agy_msgs.len() == 1);
    assert!(agy_msgs[0] == DELEGATION_NUDGE_TEXT);
    assert!(agy_msgs[0].contains("ultraterm_subagents") && !agy_msgs[0].contains("usap_subagents"));

    let call_pi = json!( {
        "conversationId": "pi-conv", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_pi, &dir, empty_env);
    }
    let pi_msgs = pre_invocation_messages_with_env("pi-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS" {
            "steak-pi".to_string()
        } else {
            String::new()
        }
    });
    assert!(pi_msgs.len() == 1);
    assert!(pi_msgs[0] == DELEGATION_NUDGE_TEXT);

    let call_gauss_env = json!( {
        "conversationId": "gauss-env-conv", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_gauss_env, &dir, empty_env);
    }
    let gauss_env_msgs = pre_invocation_messages_with_env("gauss-env-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS" {
            "gauss".to_string()
        } else {
            String::new()
        }
    });
    assert!(gauss_env_msgs.len() == 1);
    assert!(gauss_env_msgs[0] == GAUSS_DELEGATION_NUDGE_TEXT);
    assert!(gauss_env_msgs[0].contains("usap_subagents") && !gauss_env_msgs[0].contains("ultraterm_subagents"));

    let call_gauss_id = json!( {
        "conversationId": "gauss-id-conv", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_gauss_id, &dir, empty_env);
    }
    let gauss_id_msgs = pre_invocation_messages_with_env("gauss-id-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS_ID" {
            "gauss".to_string()
        } else {
            String::new()
        }
    });
    assert!(gauss_id_msgs.len() == 1);
    assert!(gauss_id_msgs[0] == GAUSS_DELEGATION_NUDGE_TEXT);

    let call_gauss_session = json!( {
        "conversationId": "gauss-session-conv", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_gauss_session, &dir, empty_env);
    }
    let gauss_session_msgs = pre_invocation_messages_with_env("gauss-session-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "GAUSS_SESSION_ID" {
            "sess-1".to_string()
        } else {
            String::new()
        }
    });
    assert!(gauss_session_msgs.len() == 1);
    assert!(gauss_session_msgs[0] == GAUSS_DELEGATION_NUDGE_TEXT);

    // Persisted state["harness"] = "gauss" is set only when explicit harness env is unset.
    let call_gauss_tools = json!( {
        "conversationId": "gauss-tools-conv", "toolCall": {
            "name": "call_mcp_tool", "args": {
                "ServerName": "gauss-tools", "ToolName": "bash"
            }
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_gauss_tools, &dir, empty_env);
    }
    let persisted = load_state(&format!("{}/{}.json", base, conversation_key("gauss-tools-conv")));
    assert!(persisted["harness"].as_str() == Some("gauss"));
    let gauss_tools_msgs = pre_invocation_messages_with_env("gauss-tools-conv", &dir, None, &|_| false, &|| true, empty_env);
    assert!(gauss_tools_msgs.len() == 1);
    assert!(gauss_tools_msgs[0] == GAUSS_DELEGATION_NUDGE_TEXT);

    // Explicit ULTRATERM_HARNESS=antigravity overrides persisted state["harness"] = "gauss".
    let call_override = json!( {
        "conversationId": "override-conv", "toolCall": {
            "name": "call_mcp_tool", "args": {
                "ServerName": "gauss-tools", "ToolName": "bash"
            }
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_override, &dir, empty_env);
    }
    let stale_state = load_state(&format!("{}/{}.json", base, conversation_key("override-conv")));
    assert!(stale_state["harness"].as_str() == Some("gauss"));
    let override_msgs = pre_invocation_messages_with_env("override-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS" {
            "antigravity".to_string()
        } else if k == "GAUSS_SESSION_ID" {
            "sess-stale".to_string()
        } else {
            String::new()
        }
    });
    assert!(override_msgs.len() == 1);
    assert!(override_msgs[0] == DELEGATION_NUDGE_TEXT);
    assert!(override_msgs[0].contains("ultraterm_subagents") && !override_msgs[0].contains("usap_subagents"));

    // Explicit ULTRATERM_HARNESS_ID=agy also overrides persisted state["harness"] = "gauss".
    let call_override_id = json!( {
        "conversationId": "override-id-conv", "toolCall": {
            "name": "call_mcp_tool", "args": {
                "ServerName": "gauss-tools", "ToolName": "bash"
            }
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_override_id, &dir, empty_env);
    }
    let override_id_msgs = pre_invocation_messages_with_env("override-id-conv", &dir, None, &|_| false, &|| true, &|k| {
        if k == "ULTRATERM_HARNESS_ID" {
            "agy".to_string()
        } else {
            String::new()
        }
    });
    assert!(override_id_msgs.len() == 1);
    assert!(override_id_msgs[0] == DELEGATION_NUDGE_TEXT);

    // When explicit harness env is set, observing gauss-tools does not persist state["harness"] = "gauss".
    let call_no_persist = json!( {
        "conversationId": "no-persist-conv", "toolCall": {
            "name": "call_mcp_tool", "args": {
                "ServerName": "gauss-tools", "ToolName": "bash"
            }
        }
    });
    let explicit_agy_env = &|k: &str| {
        if k == "ULTRATERM_HARNESS" {
            "antigravity".to_string()
        } else {
            String::new()
        }
    };
    for _ in 0..40 {
        record_post_tool_with_env(&call_no_persist, &dir, explicit_agy_env);
    }
    let no_persist_state = load_state(&format!("{}/{}.json", base, conversation_key("no-persist-conv")));
    assert!(no_persist_state["harness"].is_null());
    let no_persist_msgs = pre_invocation_messages_with_env("no-persist-conv", &dir, None, &|_| false, &|| true, empty_env);
    assert!(no_persist_msgs.len() == 1);
    assert!(no_persist_msgs[0] == DELEGATION_NUDGE_TEXT);

    // Readiness gate still blocks delegation nudge for Gauss when usap_ready is false.
    let call_not_ready = json!( {
        "conversationId": "gauss-not-ready", "toolCall": {
            "name": "grep_search", "args": {}
        }
    });
    for _ in 0..40 {
        record_post_tool_with_env(&call_not_ready, &dir, empty_env);
    }
    let not_ready_msgs = pre_invocation_messages_with_env("gauss-not-ready", &dir, None, &|_| false, &|| false, &|k| {
        if k == "ULTRATERM_HARNESS" {
            "gauss".to_string()
        } else {
            String::new()
        }
    });
    assert!(not_ready_msgs.is_empty());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn memory_args_and_vault_separation() {
    let args = memory_context_args(&json!( {
        "budget": 99999
    }), "/x/Proj/", "/h");
    assert!(args.contains(&"8000".to_string()) && args.contains(&"proj".to_string()));
    assert!(generic_vault_separated("/nonexistent-home"));
}
