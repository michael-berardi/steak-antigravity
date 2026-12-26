// Shared helpers: paths, owned files, processes, UltraTerm identity, coordinator
// claims and update checks (ports of lib/ut_common.py, coordinator_claims.py, update_check.py).
use std::env;
use std::fs;
use std::io:: {
    Read, Seek, SeekFrom, Write
};
use std::os::unix::fs:: {
    FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt
};
use std::os::unix::process::CommandExt;
use std::process:: {
    Command, Stdio
};
use std::time:: {
    SystemTime, UNIX_EPOCH
};
use serde_json:: {
    json, Value
};

extern "C" {
    #[axiom]
    fn getuid() -> u32;
    #[axiom]
    fn kill(pid: i32, sig: i32) -> i32;
    #[axiom]
    fn isatty(fd: i32) -> i32;
}

const TOOL: &str = "steak-antigravity";
const DAY: i64 = 86400;

pub fn uid() -> u32 {
    unsafe {
        getuid()
    }
}

pub fn send_signal(pid: i64, sig: i32) -> bool {
    pid > 1 && unsafe {
        kill(pid as i32, sig)
    } == 0
}

pub fn pid_alive(pid: i64) -> bool {
    pid > 1 && (send_signal(pid, 0) || run("ps", vec!["-o".to_string(), "pid=".to_string(), "-p".to_string(), pid.to_string()]).ok)
}

pub fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

pub fn warn(message: &str) {
    eprintln!("[{}] {}", TOOL, message);
}

pub fn env_str(name: &str) -> String {
    env::var(name).unwrap_or_default().trim().to_string()
}

pub fn home_dir() -> String {
    env_str("HOME")
}

pub fn expand_home(path: &str, home: &str) -> String {
    if path == "~" {
        return home.to_string();
    }
    if path.starts_with("~/") {
        return format!("{}{}", home, &path[1..]);
    }
    path.to_string()
}

pub fn data_dir(home: &str) -> String {
    let configured = env_str("PLUGIN_DATA");
    if configured.is_empty() {
        format!("{}/.steak-antigravity/data", home)
    } else {
        expand_home(&configured, home)
    }
}

pub fn base_name(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind("/") {
        Some(i) => trimmed[i + 1..].to_string(),
        None => trimmed.to_string(),
    }
}

pub fn parent_dir(path: &str) -> String {
    match path.trim_end_matches('/').rfind("/") {
        Some(i) => {
            if i == 0 {
                "/".to_string()
            } else {
                path[..i].to_string()
            }
        }
        None => ".".to_string(),
    }
}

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

pub fn all_digits(text: &str) -> bool {
    !text.is_empty() && text.chars().all(|c| c.is_ascii_digit())
}

pub fn is_uuid(text: &str) -> bool {
    if text.len() != 36 {
        return false;
    }
    for (i, c) in text.chars().enumerate() {
        let dash = i == 8 || i == 13 || i == 18 || i == 23;
        if dash != (c == '-') || (!dash && !c.is_ascii_hexdigit()) {
            return false;
        }
    }
    true
}

pub fn one_line(text: &str, limit: usize) -> String {
    let mut out = String::new();
    let mut count = 0;
    for c in text.chars() {
        if count >= limit {
            break;
        }
        if (c as u32) < 32 || (c as u32) == 127 {
            out.push(' ');
        } else {
            out.push(c);
        }
        count += 1;
    }
    out
}

// -- files ---------------------------------------------------------------------------

/// Sorted entry names of a directory; empty when unreadable.
pub fn dir_names(path: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if let Ok(entries) = fs::read_dir(path) {
        for entry in entries.flatten() {
            out.push(entry.file_name().to_string_lossy().to_string());
        }
    }
    out.sort();
    out
}

/// A real directory owned by this user without group/other write bits.
pub fn private_dir(path: &str) -> bool {
    match fs::symlink_metadata(path) {
        Ok(m) => m.is_dir() && m.uid() == uid() && m.mode() & 0o022 == 0,
        Err(_) => false,
    }
}

/// Create (0700) and verify a private directory.
pub fn ensure_private_dir(path: &str) -> bool {
    if fs::symlink_metadata(path).is_err() {
        if fs::create_dir_all(path).is_err() {
            return false;
        }
    }
    if let Ok(m) = fs::symlink_metadata(path) {
        if m.is_dir() && m.uid() == uid() {
            let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
        }
    }
    private_dir(path)
}

/// Contents of a regular file owned by this user, not a symlink, at most `limit` bytes.
pub fn read_owned(path: &str, limit: u64) -> Option<String> {
    let Ok(m) = fs::symlink_metadata(path) else {
        return None;
    };
    if !m.is_file() || m.uid() != uid() || m.len() > limit {
        return None;
    }
    fs::read_to_string(path).ok()
}

/// A JSON object from an owned file, else `null`.
pub fn read_owned_json(path: &str, limit: u64) -> Value {
    let Some(text) = read_owned(path, limit) else {
        return json!(null);
    };
    let value: Value = serde_json::from_str(&text).unwrap_or(json!(null));
    if value.is_object() {
        value
    } else {
        json!(null)
    }
}

/// The last `limit` bytes of an owned regular file, starting at a whole line.
pub fn read_tail(path: &str, limit: u64) -> String {
    let Ok(m) = fs::symlink_metadata(path) else {
        return String::new();
    };
    if !m.is_file() || m.uid() != uid() {
        return String::new();
    }
    let Ok(mut file) = fs::File::open(path) else {
        return String::new();
    };
    let skip = if m.len() > limit {
        m.len() - limit
    } else {
        0
    };
    if skip > 0 && file.seek(SeekFrom::Start(skip)).is_err() {
        return String::new();
    }
    let mut bytes: Vec<u8> = Vec::new();
    if file.read_to_end(&mut bytes).is_err() {
        return String::new();
    }
    let text = String::from_utf8_lossy(&bytes).to_string();
    if skip > 0 {
        match text.find("\n") {
            Some(i) => text[i + 1..].to_string(),
            None => String::new(),
        }
    } else {
        text
    }
}

/// Atomically replace a 0600 file inside a private directory.
pub fn write_private(path: &str, body: &str) -> bool {
    let dir = parent_dir(path);
    if !private_dir(&dir) {
        return false;
    }
    if let Ok(m) = fs::symlink_metadata(path) {
        if !m.is_file() || m.uid() != uid() {
            return false;
        }
    }
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos() as i64).unwrap_or(0);
    let tmp = format!("{}/.{}.{}.{}.tmp", dir, base_name(path), std::process::id(), stamp);
    let mut options = fs::OpenOptions::new();
    let Ok(mut file) = options.write(true).create_new(true).mode(0o600).open(&tmp) else {
        return false;
    };
    if file.write_all(body.as_bytes()).is_err() || file.sync_all().is_err() || fs::rename(&tmp, path).is_err() {
        let _ = fs::remove_file(&tmp);
        return false;
    }
    true
}

pub fn write_json(path: &str, value: &Value) -> bool {
    let text = serde_json::to_string_pretty(value).unwrap_or_default();
    write_private(path, &format!("{}\n", text))
}

pub fn read_stdin(limit: usize) -> String {
    let mut text = String::new();
    let _ = std::io::stdin().read_to_string(&mut text);
    if text.len() > limit {
        String::new()
    } else {
        text
    }
}

pub fn read_hook_stdin() -> Value {
    serde_json::from_str(&read_stdin(4194304)).unwrap_or(json!( {}))
}

// -- processes -----------------------------------------------------------------------

pub struct Ran {
    pub ok: bool,
    pub out: String,
    pub err: String,
}

pub fn run(program: &str, args: Vec<String>) -> Ran {
    let mut cmd = Command::new(program);
    cmd.args(args).stdin(Stdio::null());
    match cmd.output() {
        Ok(o) => Ran {
            ok: o.status.success(),
            out: String::from_utf8_lossy(&o.stdout).to_string(),
            err: String::from_utf8_lossy(&o.stderr).to_string(),
        },
        Err(e) => Ran {
            ok: false, out: String::new(), err: format!("{}", e)
        },
    }
}

/// Start a process in its own group with no standard streams; returns its pid, 0 on failure.
pub fn spawn_detached(program: &str, args: Vec<String>) -> i64 {
    let mut cmd = Command::new(program);
    cmd.args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).process_group(0);
    match cmd.spawn() {
        Ok(child) => child.id() as i64,
        Err(_) => 0,
    }
}

/// (parent pid, command base name) of a process.
pub fn process_row(pid: i64) -> Option<(i64, String)> {
    let r = run("ps", vec!["-o".to_string(), "ppid=,comm=".to_string(), "-p".to_string(), pid.to_string()]);
    let text = r.out.trim().to_string();
    let Some(cut) = text.find(" ") else {
        return None;
    };
    let Ok(parent) = text[..cut].parse::<i64>() else {
        return None;
    };
    Some((parent, base_name(text[cut + 1..].trim())))
}

pub fn parent_pid() -> i64 {
    std::os::unix::process::parent_id() as i64
}

pub fn is_ancestor(pid: i64) -> bool {
    let mut current = std::process::id() as i64;
    for _ in 0..16 {
        let Some((up, _name)) = process_row(current) else {
            return false;
        };
        current = up;
        if current == pid {
            return true;
        }
        if current <= 1 {
            return false;
        }
    }
    false
}

// -- UltraTerm identity --------------------------------------------------------------

/// The slot of an `ultraterm-matrix-<n>` session name, 0 otherwise.
pub fn slot_of(session: &str) -> i64 {
    let prefix = "ultraterm-matrix-";
    if !session.starts_with(prefix) {
        return 0;
    }
    let digits = session[prefix.len()..].to_string();
    if !all_digits(&digits) || digits.len() > 8 || digits.starts_with("0") {
        return 0;
    }
    digits.parse::<i64>().unwrap_or(0)
}

pub fn valid_session(name: &str) -> bool {
    let agent = "ultraterm-agent-";
    slot_of(name) > 0 || (name.starts_with(agent) && name.len() == agent.len() + 12 && name[agent.len()..].chars().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()))
}

fn valid_pane(pane: &str) -> bool {
    pane.starts_with("%") && all_digits(&pane[1..])
}

fn tmux_program() -> String {
    let own = env_str("TMUX_BIN");
    if own.is_empty() {
        "tmux".to_string()
    } else {
        own
    }
}

fn strings(items: &[&str]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for item in items.iter() {
        out.push(item.to_string());
    }
    out
}

/// (pane id, tmux pin arguments); the pane is empty when this is not a verified pane.
fn resolve_pane() -> (String, Vec<String>) {
    let none: Vec<String> = Vec::new();
    let pane = env_str("TMUX_PANE");
    if !pane.is_empty() {
        return (if valid_pane(&pane) {
            pane
        } else {
            String::new()
        }, none);
    }
    let session = env_str("ULTRATERM_TMUX_SESSION");
    let socket = env_str("ULTRATERM_TMUX_SOCKET");
    if !valid_session(&session) || !socket.starts_with("/") {
        return (String::new(), none);
    }
    let Ok(info) = fs::symlink_metadata(&socket) else {
        return (String::new(), none);
    };
    if !info.file_type().is_socket() || info.uid() != uid() {
        return (String::new(), none);
    }
    let pin = strings(&["-S", socket.as_str(), "-f", "/dev/null"]);
    let mut args = pin.clone();
    args.extend(strings(&["list-panes", "-s", "-t"]));
    args.push(format!("={}:", session));
    args.push("-F".to_string());
    args.push("#{session_name}|#{pane_id}|#{pane_pid}|#{pane_dead}".to_string());
    let r = run(&tmux_program(), args);
    let rows: Vec<String> = r.out.lines().filter(|l| !l.is_empty()).map(|l| l.to_string()).collect();
    if !r.ok || rows.len() != 1 {
        return (String::new(), none);
    }
    let f: Vec<String> = rows[0].split('|').map(|s| s.to_string()).collect();
    if f.len() != 4 || f[0] != session || !valid_pane(&f[1]) || !all_digits(&f[2]) || f[3] != "0" {
        return (String::new(), none);
    }
    if !is_ancestor(f[2].parse::<i64>().unwrap_or(0)) {
        return (String::new(), none);
    }
    (f[1].clone(), pin)
}

fn utp_path() -> String {
    format!("{}/.ultraterm/bin/utp", home_dir())
}

/// Live `utp list` rows.
pub fn utp_terminals() -> Vec<Value> {
    let mut rows: Vec<Value> = Vec::new();
    if fs::metadata(&utp_path()).is_err() {
        return rows;
    }
    let r = run(&utp_path(), strings(&["list"]));
    if !r.ok {
        return rows;
    }
    for line in r.out.lines() {
        let p: Vec<String> = line.split('\t').map(|s| s.to_string()).collect();
        if p.len() >= 5 && all_digits(&p[0]) && is_uuid(p[4].trim()) {
            rows.push(json!( {
                "slot": p[0].parse::<i64>().unwrap_or(0),
                "title": p[1].clone(),
                "harness": p[2].clone(),
                "profile": p[3].clone(),
                "terminalId": p[4].trim(),
                "exited": line.to_lowercase().contains("exited:")
            }));
        }
    }
    rows
}

/// The verified pane of this process, without consulting the app catalog.
pub fn pane_session() -> Value {
    let mut identity = json!( {
        "insideUltraTerm": false, "harness": env_str("ULTRATERM_HARNESS_ID"), "launchProfile": env_str("ULTRATERM_HARNESS_PROFILE")
    });
    let (pane, pin) = resolve_pane();
    if pane.is_empty() {
        return identity;
    }
    let mut args = pin.clone();
    args.extend(strings(&["display-message", "-p", "-t"]));
    args.push(pane.clone());
    args.push("#{session_name}\t#{pane_id}\t#{pane_tty}\t#{pane_pid}".to_string());
    let r = run(&tmux_program(), args);
    let p: Vec<String> = r.out.trim_end().split('\t').map(|s| s.to_string()).collect();
    if !r.ok || p.len() != 4 || p[1] != pane {
        return identity;
    }
    let slot = slot_of(&p[0]);
    identity["insideUltraTerm"] = json!(slot > 0);
    identity["tmuxSession"] = json!(p[0].clone());
    identity["pane"] = json!(pane);
    identity["panePid"] = json!(p[3].parse::<i64>().unwrap_or(0));
    identity["slot"] = json!(slot);
    identity
}

pub fn terminal_identity() -> Value {
    let mut identity = pane_session();
    let slot = identity["slot"].as_i64().unwrap_or(0);
    if slot == 0 {
        return identity;
    }
    for row in utp_terminals().iter() {
        if row["slot"].as_i64() == Some(slot) {
            identity["terminalId"] = row["terminalId"].clone();
            identity["catalogHarness"] = row["harness"].clone();
        }
    }
    identity
}

// -- coordinator claims (read-only, fail-open) ---------------------------------------

/// Canonical repo root when `path` is a linked git worktree, else empty.
fn worktree_checkout(path: &str) -> String {
    let marker = format!("{}/.git", path);
    let Ok(info) = fs::metadata(&marker) else {
        return String::new();
    };
    if !info.is_file() {
        return String::new();
    }
    let text = fs::read_to_string(&marker).unwrap_or_default().trim().to_string();
    if !text.starts_with("gitdir:") {
        return String::new();
    }
    let mut gitdir = text[7..].trim().to_string();
    if !gitdir.starts_with("/") {
        gitdir = format!("{}/{}", path, gitdir);
    }
    let Ok(common) = fs::read_to_string(&format!("{}/commondir", gitdir)) else {
        return String::new();
    };
    let rel = common.trim().to_string();
    let base = if rel.starts_with("/") {
        normalize(&rel)
    } else {
        normalize(&format!("{}/{}", gitdir, rel))
    };
    if base_name(&base) != ".git" {
        return String::new();
    }
    parent_dir(&base)
}

pub fn repo_root(path: &str) -> String {
    let mut current = normalize(&expand_home(path, &home_dir()));
    for _ in 0..8 {
        let linked = worktree_checkout(&current);
        if !linked.is_empty() {
            return linked;
        }
        if fs::metadata(&format!("{}/.git", current)).map(|m| m.is_dir()).unwrap_or(false) {
            return current;
        }
        if current == "/" {
            break;
        }
        current = parent_dir(&current);
    }
    String::new()
}

fn overlap(a: &str, b: &str) -> bool {
    a == b || a.starts_with(&format!("{}/", b.trim_end_matches('/'))) || b.starts_with(&format!("{}/", a.trim_end_matches('/')))
}

fn claim_line(row: &Value, cwd: &str, home: &str) -> (bool, String) {
    let id = row["id"].as_str().unwrap_or("").to_string();
    let meta: Value = serde_json::from_str(row["meta"].as_str().unwrap_or("{}")).unwrap_or(json!( {}));
    let mut paths: Vec<String> = Vec::new();
    if let Some(list) = meta["paths"].as_array() {
        for item in list.iter() {
            let p = item.as_str().unwrap_or("").trim().to_string();
            if !p.is_empty() {
                paths.push(normalize(&expand_home(&p, home)));
            }
        }
    }
    let mut declared: Vec<String> = Vec::new();
    let mut sources = paths.clone();
    let job_cwd = row["cwd"].as_str().unwrap_or("").to_string();
    if !job_cwd.is_empty() {
        sources.push(job_cwd);
    }
    for p in sources.iter() {
        let repo = repo_root(p);
        if !repo.is_empty() && !declared.contains(&repo) {
            declared.push(repo);
        }
    }
    let mut repos = declared.clone();
    let mut undeclared: Vec<String> = Vec::new();
    if id.starts_with("J-") && all_digits(&id[2..]) {
        let job_dir = format!("{}/.cache/ut-coordinator/{}", home, id);
        let mut names = dir_names(&job_dir);
        for (i, name) in names.iter().enumerate() {
            if i >= 32 {
                break;
            }
            let entry = format!("{}/{}", job_dir, name);
            let repo = worktree_checkout(&entry);
            if repo.is_empty() || repo == entry {
                continue;
            }
            if !repos.contains(&repo) {
                repos.push(repo.clone());
            }
            if !declared.contains(&repo) && !paths.iter().any(|p| overlap(&entry, p)) && !undeclared.contains(&repo) {
                undeclared.push(repo);
            }
        }
    }
    let cwd_repo = if cwd.is_empty() {
        String::new()
    } else {
        repo_root(cwd)
    };
    let overlaps = (!cwd_repo.is_empty() && repos.contains(&cwd_repo)) || (!cwd.is_empty() && paths.iter().any(|p| overlap(&normalize(cwd), p)));
    repos.sort();
    let mut labels: Vec<String> = Vec::new();
    for repo in repos.iter() {
        if undeclared.contains(repo) {
            labels.push(format!("{} [undeclared worktree]", base_name(repo)));
        } else {
            labels.push(base_name(repo));
        }
    }
    let target = if labels.is_empty() {
        format!("paths=[{}]", paths.join(", "))
    } else {
        format!("repos=[{}]", labels.join(", "))
    };
    let prefix = if overlaps {
        "!! OVERLAPS CWD "
    } else {
        ""
    };
    let title = one_line(row["title"].as_str().unwrap_or("").trim(), 90);
    (overlaps, format!("- {}{} [{}] {} | {}", prefix, id, row["status"].as_str().unwrap_or(""), target, title))
}

/// The banner for rows of `{id,status,title,cwd,meta}`; overlapping jobs come first.
pub fn format_claims(rows: &[Value], cwd: &str, home: &str) -> String {
    let mut first: Vec<String> = Vec::new();
    let mut rest: Vec<String> = Vec::new();
    for row in rows.iter() {
        let (overlaps, line) = claim_line(row, cwd, home);
        if overlaps {
            first.push(line);
        } else {
            rest.push(line);
        }
    }
    first.extend(rest);
    if first.is_empty() {
        return String::new();
    }
    let mut out = format!("[{}] Active ut-coordinator jobs & repo claims (check before editing/pushing overlapping repos; use isolated worktrees):", TOOL);
    for (i, line) in first.iter().enumerate() {
        if out.len() + line.len() > 1200 {
            out.push_str(&format!("\n- ... ({} more active job(s); run `ut-coordinator job-list --status running`)", first.len() - i));
            break;
        }
        out.push('\n');
        out.push_str(line);
    }
    out
}

// The database is read with the system sqlite3 shell, strictly read-only.
pub fn claims_banner(cwd: &str) -> String {
    let home = home_dir();
    let db = format!("{}/.ultraterm/overseer/overseer.sqlite3", home);
    if !fs::metadata(&db).map(|m| m.is_file()).unwrap_or(false) {
        return String::new();
    }
    let query = "SELECT id, status, title, cwd, meta FROM jobs WHERE status IN ('starting','running','blocked') ORDER BY id DESC LIMIT 12";
    let r = run("sqlite3", strings(&["-readonly", "-json", "-cmd", ".timeout 200", db.as_str(), query]));
    if !r.ok {
        return String::new();
    }
    let rows: Value = serde_json::from_str(&r.out).unwrap_or(json!([]));
    match rows.as_array() {
        Some(list) => format_claims(list, cwd, &home),
        None => String::new(),
    }
}

// -- update checks (update contract v1) ----------------------------------------------

pub fn cache_dir() -> String {
    let xdg = env_str("XDG_CACHE_HOME");
    if !xdg.is_empty() {
        format!("{}/{}", xdg, TOOL)
    } else if cfg!(target_os = "macos") {
        format!("{}/Library/Caches/{}", home_dir(), TOOL)
    } else {
        format!("{}/.cache/{}", home_dir(), TOOL)
    }
}

/// Stable x.y.z (optional leading v) as one comparable number.
pub fn parse_version(text: &str) -> Option<i64> {
    let t = text.trim();
    let t = if t.starts_with("v") {
        &t[1..]
    } else {
        t
    };
    let parts: Vec<String> = t.split('.').map(|s| s.to_string()).collect();
    if parts.len() != 3 {
        return None;
    }
    let mut n: i64 = 0;
    for p in parts.iter() {
        if !all_digits(p) || p.len() > 5 {
            return None;
        }
        n = n * 100000 + p.parse::<i64>().unwrap_or(0);
    }
    Some(n)
}

pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(a), Some(b)) => a > b,
        _ => false,
    }
}

fn config_path() -> String {
    format!("{}/.steak-antigravity/config.json", home_dir())
}

fn update_settings() -> Value {
    read_owned_json(&config_path(), 65536)["updates"].clone()
}

pub fn disabled_reason() -> String {
    let off = env_str("STEAK_ANTIGRAVITY_NO_UPDATE_CHECK");
    if !off.is_empty() && off != "0" {
        return "STEAK_ANTIGRAVITY_NO_UPDATE_CHECK is set".to_string();
    }
    for key in ["CI", "CLAUDECODE", "ULTRATERM_JOB_ID", "UT_COORDINATOR_JOB_ID"].iter() {
        let v = env_str(key).to_lowercase();
        if !v.is_empty() && v != "0" && v != "false" {
            return format!("{} is set", key);
        }
    }
    if update_settings()["checkAutomatically"].as_bool() == Some(false) {
        return "turned off in ~/.steak-antigravity/config.json".to_string();
    }
    String::new()
}

fn state_path() -> String {
    format!("{}/update-check.json", cache_dir())
}

fn read_state() -> Value {
    let v = read_owned_json(&state_path(), 1048576);
    if v.is_object() {
        v
    } else {
        json!( {})
    }
}

fn write_state(state: &Value) -> bool {
    ensure_private_dir(&cache_dir()) && write_json(&state_path(), state)
}

/// owner/name from a package.json `repository`, never hard-coded.
pub fn repo_slug(url: &str) -> String {
    let Some(at) = url.find("github.com") else {
        return String::new();
    };
    let rest = url[at + 10..].to_string();
    if rest.len() < 2 {
        return String::new();
    }
    let slug = rest[1..].trim_end_matches('/').to_string();
    let slug = if slug.ends_with(".git") {
        slug[..slug.len() - 4].to_string()
    } else {
        slug
    };
    if slug.split('/').count() == 2 {
        slug
    } else {
        String::new()
    }
}

pub fn package_json(root: &str) -> Value {
    serde_json::from_str(&fs::read_to_string(&format!("{}/package.json", root)).unwrap_or_default()).unwrap_or(json!( {}))
}

/// The detached daily check: one anonymous GET of the latest release record.
pub fn check_now(root: &str) -> Value {
    let mut state = read_state();
    state["checkedAt"] = json!(now_secs());
    let package = package_json(root);
    let repo = &package["repository"];
    let url = repo["url"].as_str().unwrap_or(repo.as_str().unwrap_or("")).to_string();
    let mut api = env_str("STEAK_ANTIGRAVITY_UPDATE_API");
    if api.is_empty() && !repo_slug(&url).is_empty() {
        api = format!("https://api.github.com/repos/{}/releases/latest", repo_slug(&url));
    }
    let mut error = String::new();
    if !(api.starts_with("https://") || api.starts_with("http://127.0.0.1") || api.starts_with("http://localhost:")) {
        error = "no https release address".to_string();
    } else {
        let headers = "{\"User-Agent\":\"steak-antigravity-update-check\",\"Accept\":\"application/vnd.github+json\"}";
        let response = std::http::send("GET", api.clone(), headers, "", "{}");
        if response.error_kind != "" {
            error = format!("release check failed: {}", response.error_kind);
        } else {
            let record: Value = serde_json::from_str(&response.body).unwrap_or(json!(null));
            let tag = record["tag_name"].as_str().unwrap_or("").trim().to_string();
            let unstable = record["draft"].as_bool() == Some(true) || record["prerelease"].as_bool() == Some(true);
            if unstable || parse_version(&tag).is_none() {
                error = "the latest release is not a stable x.y.z release".to_string();
            } else {
                state["latest"] = json!(if tag.starts_with("v") {
                    tag[1..].to_string()
                } else {
                    tag.clone()
                });
            }
        }
    }
    state["error"] = if error.is_empty() {
        json!(null)
    } else {
        json!(error)
    };
    write_state(&state);
    state
}

/// statusLine footer: start the daily detached check, return the notice (or empty).
/// `check_args` are the arguments that make this executable call `check_now`.
pub fn footer_line(root: &str, check_args: Vec<String>) -> String {
    prune_previous(root, 0);
    if !disabled_reason().is_empty() {
        return String::new();
    }
    let stamp = now_secs();
    let mut state = read_state();
    let checked = state["checkedAt"].as_i64().unwrap_or(0);
    if stamp - checked >= DAY || stamp < checked {
        state["checkedAt"] = json!(stamp);
        state["error"] = json!("the check started but did not finish");
        if write_state(&state) {
            if let Ok(exe) = env::current_exe() {
                let _ = spawn_detached(&format!("{}", exe.display()), check_args);
            }
        }
    }
    let current = package_json(root)["version"].as_str().unwrap_or("").to_string();
    let latest = state["latest"].as_str().unwrap_or("").to_string();
    if !is_newer(&latest, &current) || update_settings()["skipVersion"].as_str() == Some(latest.as_str()) {
        return String::new();
    }
    let same = state["noticeVersion"].as_str() == Some(latest.as_str());
    let shown = state["noticeAt"].as_i64().unwrap_or(0);
    if same && stamp - shown < DAY {
        if stamp - shown >= 3600 {
            return String::new();
        }
    } else {
        state["noticeVersion"] = json!(latest.clone());
        state["noticeAt"] = json!(stamp);
        write_state(&state);
    }
    format!("{} {} available (you have {}) · run: {} update", TOOL, latest, current, TOOL)
}

pub fn stderr_is_tty() -> bool {
    unsafe {
        isatty(2) == 1
    }
}

#[test]
fn test_paths_and_ids() {
    assert_eq!(normalize("/a/b/../c/./d"), "/a/c/d");
    assert_eq!(base_name("/a/b.json"), "b.json");
    assert_eq!(parent_dir("/a/b"), "/a");
    assert!(is_uuid("61cc12bb-eb69-4dca-837a-d1098daf2ad7"));
    assert!(!is_uuid("61cc12bb"));
    assert_eq!(slot_of("ultraterm-matrix-4"), 4);
    assert_eq!(slot_of("ultraterm-matrix-04"), 0);
    assert!(valid_session("ultraterm-agent-0123456789ab"));
}

#[test]
fn test_versions() {
    assert!(is_newer("v0.6.0", "0.5.12"));
    assert!(!is_newer("0.6.0-rc1", "0.5.12"));
    assert_eq!(repo_slug("git+https://github.com/o/n.git"), "o/n");
}

#[test]
fn test_claims_banner() {
    let rows = vec![json!( {
        "id": "J-1", "status": "running", "title": "a", "cwd": "", "meta": "{\"paths\":[\"/nowhere/x\"]}"
    }), json!( {
        "id": "J-2", "status": "blocked", "title": "b", "cwd": "", "meta": "{\"paths\":[\"/nowhere/y\"]}"
    })];
    let banner = format_claims(&rows, "/nowhere/y/z", "/nowhere");
    assert!(banner.contains("!! OVERLAPS CWD J-2"));
    assert!(banner.find("J-2").unwrap() < banner.find("J-1").unwrap());
}

// -- the `update` command ------------------------------------------------------------

fn save_setting(key: &str, value: Value) -> bool {
    let mut raw = if fs::symlink_metadata(&config_path()).is_err() {
        json!( {})
    } else {
        read_owned_json(&config_path(), 1048576)
    };
    // Never overwrite a config file that cannot be parsed.
    if !raw.is_object() || !ensure_private_dir(&parent_dir(&config_path())) {
        return false;
    }
    let mut section = if raw["updates"].is_object() {
        raw["updates"].clone()
    } else {
        json!( {})
    };
    section[key] = value;
    raw["updates"] = section;
    write_json(&config_path(), &raw)
}

fn version_of(root: &str) -> String {
    package_json(root)["version"].as_str().unwrap_or("").trim().to_string()
}

/// The digest of `name` in a SHA256SUMS text, only when there is exactly one.
pub fn expected_sha256(sums: &str, name: &str) -> String {
    let mut found: Vec<String> = Vec::new();
    for line in sums.lines() {
        let parts: Vec<String> = line.split_whitespace().map(|s| s.to_string()).collect();
        if parts.len() == 2 && parts[1].trim_start_matches('*') == name {
            found.push(parts[0].to_lowercase());
        }
    }
    if found.len() == 1 && found[0].len() == 64 && found[0].chars().all(|c| c.is_ascii_hexdigit()) {
        found[0].clone()
    } else {
        String::new()
    }
}

fn download(url: &str) -> Result<String, String> {
    let response = std::http::send("GET", url.to_string(), "{\"User-Agent\":\"steak-antigravity-update-check\"}", "", "{\"redirects\":5}");
    if response.error_kind != "" {
        return Err(format!("download of {} failed: {}", url, response.error_kind));
    }
    Ok(response.body)
}

/// Verify the release installer against SHA256SUMS, then run it (or name the package manager).
fn install(version: &str, root: &str) -> Result<(), String> {
    if fs::metadata(&format!("{}/.git", root)).is_ok() {
        return Err(format!("this copy is a git checkout; update it with: git -C '{}' pull --ff-only", root));
    }
    if root.contains("/node_modules/") || root.contains("/Cellar/") {
        let (program, args) = if root.contains("/Cellar/") {
            ("brew", vec!["upgrade".to_string(), TOOL.to_string()])
        } else {
            ("npm", vec!["install".to_string(), "-g".to_string(), format!("{}@{}", TOOL, version)])
        };
        let r = run(program, args);
        return if r.ok {
            Ok(())
        } else {
            Err(one_line(r.err.trim(), 300))
        };
    }
    let mut base = env_str("STEAK_ANTIGRAVITY_BASE_URL").trim_end_matches('/').to_string();
    if base.is_empty() {
        let package = package_json(root);
        let repo = &package["repository"];
        let url = repo["url"].as_str().unwrap_or(repo.as_str().unwrap_or("")).to_string();
        base = format!("https://github.com/{}/releases/download/v{}", repo_slug(&url), version);
    }
    if !base.starts_with("https://") {
        return Err("STEAK_ANTIGRAVITY_BASE_URL must be https://".to_string());
    }
    let script = download(&format!("{}/install.sh", base))?;
    let expected = expected_sha256(&download(&format!("{}/SHA256SUMS", base))?, "install.sh");
    if expected.is_empty() || std::crypto::sha256::str(&script) != expected {
        return Err("install.sh checksum mismatch; nothing was installed".to_string());
    }
    let work = format!("{}/update-{}", cache_dir(), std::process::id());
    let path = format!("{}/install.sh", work);
    if !ensure_private_dir(&cache_dir()) || !ensure_private_dir(&work) || !write_private(&path, &script) {
        return Err("cannot stage the installer".to_string());
    }
    let mut command = Command::new("sh");
    command.args(vec![path.clone(), "--version".to_string(), version.to_string(), "--dir".to_string(), root.to_string()]).env("STEAK_ANTIGRAVITY_BASE_URL", &base).stdin(Stdio::null());
    let done = command.output();
    let _ = fs::remove_dir_all(&work);
    match done {
        Ok(o) => {
            if o.status.success() {
                Ok(())
            } else {
                Err(one_line(String::from_utf8_lossy(&o.stderr).trim(), 300))
            }
        }
        Err(e) => Err(format!("installer did not start: {}", e)),
    }
}

fn rollback_copy(root: &str) -> String {
    let previous = format!("{}.previous", root);
    let real = fs::symlink_metadata(&previous).map(|m| m.is_dir()).unwrap_or(false);
    if real && fs::metadata(&format!("{}/.steak-antigravity-managed", previous)).is_ok() {
        previous
    } else {
        String::new()
    }
}

/// Remove the one rollback copy once this version has run (`max_age` 0) or aged out.
pub fn prune_previous(root: &str, max_age: i64) {
    let previous = rollback_copy(root);
    if previous.is_empty() {
        return;
    }
    let mtime = fs::metadata(&previous).map(|m| m.mtime() as i64).unwrap_or(0);
    if max_age == 0 || now_secs() - mtime >= max_age {
        let _ = fs::remove_dir_all(&previous);
    }
}

fn rollback(root: &str) -> Result<String, String> {
    let previous = rollback_copy(root);
    if previous.is_empty() {
        return Err("no previous version is kept".to_string());
    }
    let old = version_of(&previous);
    let holder = format!("{}.rollback.{}", root, std::process::id());
    if fs::rename(root, &holder).is_err() {
        return Err("rollback failed; nothing was changed".to_string());
    }
    if fs::rename(&previous, root).is_err() {
        let _ = fs::rename(&holder, root);
        return Err("rollback failed; nothing was changed".to_string());
    }
    let _ = fs::remove_dir_all(&holder);
    Ok(old)
}

/// The detached daily check; installs only when automatic updates are on.
pub fn run_background(root: &str) -> i32 {
    if !disabled_reason().is_empty() {
        return 0;
    }
    let mut state = check_now(root);
    let latest = state["latest"].as_str().unwrap_or("").to_string();
    let settings = update_settings();
    if settings["autoInstall"].as_bool() != Some(true) || !is_newer(&latest, &version_of(root)) || settings["skipVersion"].as_str() == Some(latest.as_str()) || state["autoTried"].as_str() == Some(latest.as_str()) {
        return 0;
    }
    state["autoTried"] = json!(latest.clone());
    write_state(&state);
    state["autoError"] = match install(&latest, root) {
        Ok(_) => json!(null),
        Err(why) => json!(why),
    };
    write_state(&state);
    0
}

/// `update [--check | --skip | --auto on|off|status | --rollback]`
pub fn update_command(args: &[String], root: &str) -> i32 {
    prune_previous(root, 604800);
    let current = version_of(root);
    let flag = if args.is_empty() {
        String::new()
    } else {
        args[0].clone()
    };
    if args.len() == 2 && flag == "--auto" && (args[1] == "on" || args[1] == "off") {
        if !save_setting("autoInstall", json!(args[1] == "on")) {
            eprintln!("{} update --auto: cannot write {}", TOOL, config_path());
            return 1;
        }
        println!("Automatic updates: {}", args[1]);
        return 0;
    }
    if args.len() == 2 && flag == "--auto" && args[1] == "status" {
        println!("Automatic updates: {}", if update_settings()["autoInstall"].as_bool() == Some(true) {
            "on"
        } else {
            "off"
        });
        let why = disabled_reason();
        println!("Update checks: {}", if why.is_empty() {
            "on".to_string()
        } else {
            format!("off ({})", why)
        });
        return 0;
    }
    if args.len() == 1 && flag == "--rollback" {
        return match rollback(root) {
            Ok(old) => {
                if is_newer(&current, &old) {
                    save_setting("skipVersion", json!(current.clone()));
                }
                println!("Rolled back to {} {}. {} is skipped until a newer release.", TOOL, old, current);
                0
            }
            Err(why) => {
                eprintln!("{} update --rollback: {}", TOOL, why);
                1
            }
        };
    }
    if args.len() > 1 || !(flag.is_empty() || flag == "--check" || flag == "--skip") {
        eprintln!("Usage: {} update [--check | --skip | --auto on|off|status | --rollback]", TOOL);
        return 2;
    }
    let state = check_now(root);
    if let Some(why) = state["error"].as_str() {
        eprintln!("{} update check failed: {}", TOOL, why);
        return 1;
    }
    let latest = state["latest"].as_str().unwrap_or("").to_string();
    if !is_newer(&latest, &current) {
        println!("{} {} is up to date.", TOOL, current);
        return 0;
    }
    if flag == "--check" {
        println!("{} {} available (you have {}) · run: {} update", TOOL, latest, current, TOOL);
        return 10;
    }
    if flag == "--skip" {
        if !save_setting("skipVersion", json!(latest.clone())) {
            eprintln!("{} update --skip: cannot write {}", TOOL, config_path());
            return 1;
        }
        println!("Skipped {} {}. A newer release will notify again.", TOOL, latest);
        return 0;
    }
    if unsafe {
        isatty(0) == 1 && isatty(1) == 1
    } {
        print!("Install {} now? [Y/n] ", latest);
        let _ = std::io::stdout().flush();
        let mut answer = String::new();
        let _ = std::io::stdin().read_line(&mut answer);
        let answer = answer.trim().to_lowercase();
        if !answer.is_empty() && !answer.starts_with("y") {
            println!("Not installed.");
            return 0;
        }
    }
    match install(&latest, root) {
        Ok(_) => {
            println!("Installed {} {}. New agy sessions use it.", TOOL, latest);
            0
        }
        Err(why) => {
            eprintln!("{} update failed: {}\n{} is still installed.", TOOL, why, current);
            1
        }
    }
}

/// Update status for `doctor`.
pub fn status_summary(root: &str) -> Value {
    let state = read_state();
    let settings = update_settings();
    let why = disabled_reason();
    let current = version_of(root);
    let cached = state["latest"].as_str().unwrap_or("").to_string();
    let latest = if parse_version(&cached).is_none() || is_newer(&current, &cached) {
        current
    } else {
        cached
    };
    json!( {
        "checks": if why.is_empty() {
            "on".to_string()
        } else {
            format!("off ({})", why)
        }, "autoInstall": settings["autoInstall"].as_bool() == Some(true), "skipVersion": settings["skipVersion"].clone(), "latest": latest, "checkedAt": state["checkedAt"].clone(), "lastCheckError": state["error"].clone(), "lastAutoInstallError": state["autoError"].clone(), "rollbackAvailable": !rollback_copy(root).is_empty()
    })
}

#[test]
fn test_expected_sha256() {
    let digest = "a".repeat(64);
    assert_eq!(expected_sha256(&format!("{}  install.sh\n", digest), "install.sh"), digest);
    assert_eq!(expected_sha256("zz  install.sh", "install.sh"), "");
}
