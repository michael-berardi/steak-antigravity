// PostToolUse verify-after-edit: run `.steak-pi/config.json` verify.command in trusted repos.
use std::env;
use std::fs;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use std::io::Write;
use serde_json:: {
    json, Value
};
use crate::guards;

const EDIT_TOOLS: [&str; 5] = ["write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content"];
const DEBOUNCE_MS: i64 = 500;
const FAIL_PAUSE_MS: i64 = 300000;
const MAX_TIMEOUT_MS: i64 = 110000;
const OUTPUT_TAIL: usize = 4000;
const RETENTION_SECONDS: i64 = 604800;

extern "C" {
    #[axiom]
    fn kill(pid: i32, sig: i32) -> i32;
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

fn private_dir(path: &str) -> bool {
    match fs::symlink_metadata(path) {
        Ok(m) => m.is_dir() && m.uid() == guards::uid() && m.mode() & 0o022 == 0,
        Err(_) => false,
    }
}

// Never run a repo-controlled command without explicit operator trust.
fn trusted(cwd: &str, home: &str) -> bool {
    if env::var("STEAK_ANTIGRAVITY_ALLOW_VERIFY").unwrap_or_default() == "1" {
        return true;
    }
    let dir = format!("{}/.steak-antigravity", home);
    if !private_dir(&dir) {
        return false;
    }
    let list = format!("{}/trusted-verify-repos.json", dir);
    let Ok(info) = fs::symlink_metadata(&list) else {
        return false;
    };
    if !info.is_file() || info.uid() != guards::uid() || info.mode() & 0o022 != 0 {
        return false;
    }
    let entries: Value = serde_json::from_str(&fs::read_to_string(&list).unwrap_or_default()).unwrap_or(json!(null));
    let Some(repo) = guards::absolute(cwd, "/", home) else {
        return false;
    };
    if let Some(items) = entries.as_array() {
        for item in items.iter() {
            let entry = item.as_str().unwrap_or("").trim().to_string();
            if entry.is_empty() {
                continue;
            }
            if let Some(root) = guards::absolute(&entry, cwd, home) {
                if guards::within(&repo, &root) {
                    return true;
                }
            }
        }
    }
    false
}

struct Config {
    command: String,
    limit: i64,
    timeout_ms: i64,
}

fn load_config(cwd: &str) -> Option<Config> {
    let text = fs::read_to_string(&format!("{}/.steak-pi/config.json", cwd)).ok()?;
    let data: Value = serde_json::from_str(&text).ok()?;
    let command = data["verify"]["command"].as_str().unwrap_or("").to_string();
    if command.trim().is_empty() {
        return None;
    }
    let limit = data["verify"]["failLimit"].as_i64().unwrap_or(0);
    let timeout = data["verify"]["timeoutMs"].as_f64().unwrap_or(0.0) as i64;
    let timeout = if timeout > 0 { timeout } else { 90000 };
    Some(Config {
        command: command,
        limit: if limit > 0 { limit } else { 2 },
        timeout_ms: if timeout > MAX_TIMEOUT_MS { MAX_TIMEOUT_MS } else { timeout },
    })
}

// Removes our own expired verify files (state, notes, locks, leftovers).
fn sweep(dir: &str) {
    let Ok(names) = fs::read_dir(dir) else {
        return;
    };
    let cutoff = now_ms() / 1000 - RETENTION_SECONDS;
    for entry in names {
        let Ok(entry) = entry else {
            continue;
        };
        let path = entry.path().to_string_lossy().to_string();
        let Ok(info) = fs::symlink_metadata(&path) else {
            continue;
        };
        let ours = path.ends_with(".json") || path.ends_with(".lock") || path.ends_with(".tmp") || path.ends_with(".log");
        if ours && info.is_file() && info.uid() == guards::uid() && info.nlink() == 1 && info.mtime() < cutoff {
            let _ = fs::remove_file(&path);
        }
    }
}

fn write_private(dir: &str, path: &str, body: &str) -> Result<(), String> {
    let tmp = format!("{}/.{}.{}.tmp", dir, std::process::id(), now_ms());
    let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp).map_err(|e| e.to_string())?;
    let written = file.write_all(body.as_bytes()).and_then(|_| fs::rename(&tmp, path));
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(e.to_string());
    }
    Ok(())
}

// PostToolUse output never reaches the model; the next PreInvocation hook delivers these.
fn queue_note(dir: &str, conversation: &str, message: &str) {
    let pending = format!("{}/{}.pending.json", dir, conversation);
    let saved: Value = serde_json::from_str(&fs::read_to_string(&pending).unwrap_or_default()).unwrap_or(json!(null));
    let mut notes: Vec<String> = Vec::new();
    if let Some(list) = saved["failures"].as_array() {
        for n in list.iter() {
            if let Some(s) = n.as_str() {
                notes.push(s.to_string());
            }
        }
    }
    notes.push(message.to_string());
    while notes.len() > 3 {
        notes.remove(0);
    }
    if let Err(e) = write_private(dir, &pending, &json!({"failures": notes}).to_string()) {
        eprintln!("[steak-antigravity] could not queue verify failure for the agent: {}", e);
    }
}

// Runs the command in its own process group and reaps the whole group.
fn execute(cwd: &str, command: &str, log: &str, timeout_ms: i64) -> Result<(bool, bool), String> {
    let wrapper = "exec /bin/bash --noprofile --norc -o pipefail -c \"$1\" >\"$0\" 2>&1";
    let mut cmd = Command::new("/bin/bash");
    cmd.args(["--noprofile", "--norc", "-c", wrapper, log, command]).current_dir(cwd).stdin(Stdio::null()).process_group(0);
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let group = child.id() as i32;
    let started = Instant::now();
    let mut timed_out = false;
    let mut ok = false;
    loop {
        if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
            ok = status.success() && !timed_out;
            break;
        }
        let elapsed = started.elapsed().as_millis() as i64;
        if elapsed >= timeout_ms {
            timed_out = true;
            unsafe {
                kill(-group, if elapsed >= timeout_ms + 2000 { 9 } else { 15 });
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    unsafe {
        kill(-group, 9);
    }
    Ok((ok, timed_out))
}

fn verify(payload: &str, data_dir: &str, home: &str) {
    let data: Value = serde_json::from_str(payload).unwrap_or(json!({}));
    let tool = data["toolCall"]["name"].as_str().unwrap_or("").to_lowercase();
    let error = &data["error"];
    let failed = !(error.is_null() || error.as_bool() == Some(false) || error.as_str() == Some(""));
    let cwd = data["cwd"].as_str().unwrap_or("").to_string();
    if !EDIT_TOOLS.contains(&tool.as_str()) || failed || cwd.trim().is_empty() {
        return;
    }
    let Some(config) = load_config(&cwd) else {
        return;
    };
    if !trusted(&cwd, home) {
        eprintln!("[steak-antigravity] verify skipped (untrusted repo {}; set STEAK_ANTIGRAVITY_ALLOW_VERIFY=1 or add repo path to ~/.steak-antigravity/trusted-verify-repos.json)", cwd);
        return;
    }
    let mut conversation = data["conversationId"].as_str().unwrap_or("").replace("/", "_");
    if conversation.is_empty() {
        conversation = "default".to_string();
    }
    let dir = format!("{}/verify", data_dir);
    if let Err(e) = fs::create_dir_all(&dir) {
        eprintln!("[steak-antigravity] verify state dir unavailable: {}", e);
        return;
    }
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    if !private_dir(&dir) {
        eprintln!("[steak-antigravity] verify state dir unsafe: {}", dir);
        return;
    }
    sweep(&dir);
    let state_path = format!("{}/{}.json", dir, conversation);
    let state: Value = serde_json::from_str(&fs::read_to_string(&state_path).unwrap_or_default()).unwrap_or(json!(null));
    let mut consecutive = state["consecutive"].as_i64().unwrap_or(0);
    let last = state["lastRunMs"].as_i64().unwrap_or(0);
    let now = now_ms();
    if now - last < DEBOUNCE_MS {
        return;
    }
    if consecutive >= config.limit {
        if now - last < FAIL_PAUSE_MS {
            return;
        }
        consecutive = 0;
    }
    let log = format!("{}/{}.{}.log", dir, std::process::id(), now);
    if let Err(e) = write_private(&dir, &log, "") {
        eprintln!("[steak-antigravity] verify log unavailable: {}", e);
        return;
    }
    let (ok, timed_out) = match execute(&cwd, &config.command, &log, config.timeout_ms) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("[steak-antigravity] verify could not run: {}", e);
            let _ = fs::remove_file(&log);
            return;
        }
    };
    let output = String::from_utf8_lossy(&fs::read(&log).unwrap_or_default()).to_string();
    let _ = fs::remove_file(&log);
    consecutive = if ok { 0 } else { consecutive + 1 };
    if let Err(e) = write_private(&dir, &state_path, &json!({"consecutive": consecutive, "lastRunMs": now_ms()}).to_string()) {
        eprintln!("[steak-antigravity] verify state write failed: {}", e);
    }
    if ok {
        return;
    }
    let chars: Vec<char> = output.chars().collect();
    let skip = if chars.len() > OUTPUT_TAIL { chars.len() - OUTPUT_TAIL } else { 0 };
    let mut tail = String::new();
    for c in chars[skip..].iter() {
        tail.push(*c);
    }
    tail = tail.trim().to_string();
    if timed_out {
        if !tail.is_empty() {
            tail.push('\n');
        }
        tail.push_str(&format!("(timed out after {} ms)", config.timeout_ms));
    }
    let mut message = format!("[steak-antigravity] verify failed ({}/{}): {}\n{}", consecutive, config.limit, config.command, tail);
    if consecutive >= config.limit {
        message.push_str(&format!("\n(verify paused for 5 minutes after {} consecutive failures)", config.limit));
    }
    eprintln!("{}", message);
    queue_note(&dir, &conversation, &message);
}

pub fn hook() {
    if env::var("STEAK_PI_ACP_HOST").unwrap_or_default() != "1" {
        let home = env::var("HOME").unwrap_or_default();
        verify(&guards::stdin_text(), &guards::data_dir(&home), &home);
    }
    println!("{{}}");
}

#[test]
fn timeout_kills_the_group_and_failure_is_reported() {
    let dir = env::temp_dir().to_string_lossy().to_string();
    let log = format!("{}/sa-verify-{}.log", dir, std::process::id());
    let result = execute(&dir, "echo hi; sleep 9", &log, 200).unwrap();
    assert!(!result.0 && result.1);
    assert!(fs::read_to_string(&log).unwrap().contains("hi"));
    let result = execute(&dir, "false | true", &log, 5000).unwrap();
    assert!(!result.0 && !result.1);
    let _ = fs::remove_file(&log);
}
