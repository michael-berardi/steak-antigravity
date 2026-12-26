// Session hooks: session-start, stop, auto-resume, statusline and pane activity
// (ports of lib/auto_resume.py, lib/pane_activity.py and their hook scripts).
use std::env;
use std::fs;
use std::io:: {
    Read, Write
};
use std::os::fd::AsRawFd;
use std::os::unix::fs:: {
    MetadataExt, OpenOptionsExt
};
use std::net::TcpStream;
use std::crypto::sha256;
use serde_json:: {
    json, Value
};
use crate::common;

extern "C" {
    #[axiom]
    fn flock(fd: i32, op: i32) -> i32;
}

const DEFAULT_PROMPT: &str = "[steak-antigravity auto-resume] Quota has reset. Please continue where you left off.";
const MIN_BUFFER: i64 = 60;
const MAX_STATE: u64 = 65536;
const TAIL: u64 = 65536;

// ---- configuration ----

struct Config {
    enabled: bool,
    buffer: i64,
    jitter: i64,
    max_wait: i64,
    retries: i64,
    prompt: String,
}

fn is_false(v: &str) -> bool {
    let v = v.trim().to_lowercase();
    v == "0" || v == "false" || v == "off" || v == "no" || v == "disabled"
}

fn is_true(v: &str) -> bool {
    let v = v.trim().to_lowercase();
    v == "1" || v == "true" || v == "on" || v == "yes" || v == "enabled"
}

fn setting(section: &Value, key: &str, var: &str, default: i64, low: i64, high: i64) -> i64 {
    let mut v = section[key].as_i64().unwrap_or(default);
    if let Ok(n) = common::env_str(var).parse::<i64>() {
        v = n;
    }
    if v < low {
        low
    } else if v > high {
        high
    } else {
        v
    }
}

fn sanitize_prompt(raw: &str) -> String {
    let joined = common::one_line(raw, 2000).split_whitespace().collect::<Vec<_>>().join(" ");
    if joined.is_empty() {
        return DEFAULT_PROMPT.to_string();
    }
    common::one_line(&joined, 500)
}

fn load_config() -> Config {
    let file = common::read_owned_json(&format!("{}/.steak-antigravity/config.json", common::home_dir()), MAX_STATE);
    let s = file["autoResume"].clone();
    let mut enabled = s["enabled"].as_bool().unwrap_or(true);
    let var = common::env_str("STEAK_ANTIGRAVITY_AUTO_RESUME");
    if is_false(&var) {
        enabled = false;
    } else if is_true(&var) {
        enabled = true;
    }
    let mut prompt = common::env_str("STEAK_ANTIGRAVITY_AUTO_RESUME_PROMPT");
    if prompt.is_empty() {
        prompt = s["prompt"].as_str().unwrap_or("").to_string();
    }
    Config {
        enabled: enabled,
        buffer: setting(&s, "bufferSeconds", "STEAK_ANTIGRAVITY_AUTO_RESUME_BUFFER_SEC", 65, MIN_BUFFER, 3600),
        jitter: setting(&s, "jitterMaxSeconds", "STEAK_ANTIGRAVITY_AUTO_RESUME_JITTER_SEC", 25, 0, 300),
        max_wait: setting(&s, "maxWaitSeconds", "STEAK_ANTIGRAVITY_AUTO_RESUME_MAX_WAIT_SEC", 21600, 300, 43200),
        retries: setting(&s, "maxRetries", "STEAK_ANTIGRAVITY_AUTO_RESUME_MAX_RETRIES", 3, 1, 10),
        prompt: sanitize_prompt(&prompt),
    }
}

// ---- quota signal ----

// Lower case, without ANSI escapes, `_`/`-` and runs of blanks folded to one space.
fn fold(text: &str) -> String {
    let mut out = String::new();
    let mut escape = false;
    let mut space = false;
    for c in text.to_lowercase().chars() {
        if escape {
            if c.is_ascii_alphabetic() {
                escape = false;
            }
        } else if (c as u32) == 27 {
            escape = true;
        } else if c == '_' || c == '-' || c.is_whitespace() {
            if !space {
                out.push(' ');
            }
            space = true;
        } else {
            out.push(c);
            space = false;
        }
    }
    out.trim().to_string()
}

fn has_any(text: &str, list: &str) -> bool {
    list.split('|').any(|p| text.contains(p))
}

fn excluded(folded: &str) -> bool {
    has_any(folded, "connection reset by peer|econnreset|etimedout|enotfound|unauthenticated|authentication failed|authentication error|authentication required|not signed in|signed out|login required|log in required|invalid api key|invalid model|unknown model|model not found|permission denied|access denied|context length exceeded|context window exceeded|max token budget|maximum token budget|user cancel|cancelled by user|canceled by user")
}

fn is_quota_error(text: &str) -> bool {
    let t = fold(text);
    if t.is_empty() || excluded(&t) {
        return false;
    }
    has_any(&t, "resource exhausted|resourceexhausted|quota exceeded|quota exhausted|quota limit|quota reset|quotareset|exhausted your quota|exhausted your capacity|exhausted your usage|exhausted quota|exhausted capacity|capacity limit|capacity exhausted|capacity reached|rate limit|ratelimit|too many requests|usage limit reached|usage limit exceeded|5 hour quota|5 hour limit|5 hour cap|quota will reset|http429")
    || t.split(|c: char| !c.is_ascii_alphanumeric()).any(|w| w == "429")
    || (parse_duration(&t).is_some() && has_any(&t, "resets in |resets after |reset in |reset after "))
}

fn unit_seconds(unit: &str) -> i64 {
    match unit {
        "d" | "day" | "days" => 86400,
        "h" | "hr" | "hrs" | "hour" | "hours" => 3600,
        "m" | "min" | "mins" | "minute" | "minutes" => 60,
        "s" | "sec" | "secs" | "second" | "seconds" => 1,
        _ => 0,
    }
}

// Sum of leading `<number><unit>` pairs such as `4h32m15s` or `1h 20 minutes`.
fn leading_duration(text: &str) -> i64 {
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut i = 0;
    let mut total: i64 = 0;
    for _ in 0..4 {
        while i < n && (chars[i] == ' ' || chars[i] == ',') {
            i += 1;
        }
        let mut value: i64 = 0;
        let mut digits = 0;
        while i < n && chars[i].is_ascii_digit() && digits < 9 {
            value = value * 10 + (chars[i] as i64 - 48);
            digits += 1;
            i += 1;
        }
        while i < n && chars[i] == ' ' {
            i += 1;
        }
        let mut unit = String::new();
        while i < n && chars[i].is_ascii_alphabetic() {
            unit.push(chars[i]);
            i += 1;
        }
        let scale = unit_seconds(&unit);
        if digits == 0 || scale == 0 {
            break;
        }
        total += value * scale;
    }
    total
}

/// A server-reported relative reset such as "Resets in 4h32m15s".
pub fn parse_duration(text: &str) -> Option<i64> {
    let t = text.to_lowercase();
    let anchors = ["reset in ", "resets in ", "reset after ", "resets after ", "try again in ", "retry in ", "retry after ", "available in ", "available after "];
    for anchor in anchors.iter() {
        if let Some(at) = t.find(*anchor) {
            let mut rest = t[at + anchor.len()..].trim().to_string();
            for word in ["about ", "approximately "].iter() {
                if rest.starts_with(*word) {
                    rest = rest[word.len()..].to_string();
                }
            }
            let total = leading_duration(&rest);
            if total > 0 {
                return Some(total);
            }
        }
    }
    None
}

fn number(chars: &[char], from: usize, len: usize) -> Option<i64> {
    if from + len > chars.len() {
        return None;
    }
    let mut v: i64 = 0;
    for i in from..from + len {
        if !chars[i].is_ascii_digit() {
            return None;
        }
        v = v * 10 + (chars[i] as i64 - 48);
    }
    Some(v)
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 {
        y - 1
    } else {
        y
    };
    let era = y / 400;
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
}

/// Epoch seconds of an RFC 3339 stamp that carries a zone.
pub fn parse_iso(text: &str) -> Option<i64> {
    let c: Vec<char> = text.trim().chars().collect();
    let y = number(&c, 0, 4)?;
    let mo = number(&c, 5, 2)?;
    let d = number(&c, 8, 2)?;
    let h = number(&c, 11, 2)?;
    let mi = number(&c, 14, 2)?;
    let s = number(&c, 17, 2)?;
    if c[4] != '-' || c[7] != '-' || (c[10] != 'T' && c[10] != 't' && c[10] != ' ') || mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59 || s > 60 {
        return None;
    }
    let mut i = 19;
    if i < c.len() && c[i] == '.' {
        i += 1;
        while i < c.len() && c[i].is_ascii_digit() {
            i += 1;
        }
    }
    if i >= c.len() {
        return None;
    }
    let mut offset = 0;
    if c[i] == '+' || c[i] == '-' {
        let oh = number(&c, i + 1, 2)?;
        let om = number(&c, if i + 3 < c.len() && c[i + 3] == ':' {
            i + 4
        } else {
            i + 3
        }, 2)?;
        offset = (oh * 3600 + om * 60) * if c[i] == '-' {
            -1
        } else {
            1
        };
    } else if c[i] != 'Z' && c[i] != 'z' {
        return None;
    }
    Some(days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - offset)
}

// An ISO stamp that directly follows a reset/retry keyword.
fn iso_after_keyword(text: &str, now: i64) -> Option<i64> {
    let t = text.to_lowercase();
    let keys = ["quota reset", "quota_reset", "quotareset", "reset time", "reset_time", "resettime", "resets at", "reset at", "reset_at", "resetat", "available at", "retry after", "retry_after", "retry-after"];
    for key in keys.iter() {
        if let Some(at) = t.find(*key) {
            let rest = t[at + key.len()..].to_string();
            for (i, c) in rest.chars().enumerate() {
                if c.is_ascii_digit() {
                    let stamp: String = rest.chars().skip(i).take(40).collect::<String>();
                    let stamp = stamp.split(|x: char| x == '"' || x == '\'' || x == ',' || x == ')' || x == '}').next().unwrap_or("").to_string();
                    if let Some(ts) = parse_iso(&stamp) {
                        if ts >= now - 60 {
                            return Some(ts);
                        }
                    }
                    break;
                }
                if i > 9 {
                    break;
                }
            }
        }
    }
    None
}

fn epoch_value(value: &Value) -> Option<i64> {
    if let Some(f) = value.as_f64() {
        let s = if f > 100000000000.0 {
            (f / 1000.0) as i64
        } else {
            f as i64
        };
        return if s > 86400 {
            Some(s)
        } else {
            None
        };
    }
    parse_iso(value.as_str()?)
}

fn structured_reset(obj: &Value, now: i64) -> Option<(i64, String)> {
    for key in ["quota_resets", "quotaResets", "reset_time", "resetTime", "resetsAt", "resets_at"].iter() {
        if let Some(ts) = epoch_value(&obj[*key]) {
            if ts >= now - 60 {
                return Some((ts, "payload-iso".to_string()));
            }
        }
    }
    for key in ["retryAfter", "retry_after", "resetInSeconds", "reset_in_seconds"].iter() {
        if let Some(f) = obj[*key].as_f64() {
            if f > 0.0 && f < 1000000000.0 {
                return Some((now + f.ceil() as i64, "payload-duration".to_string()));
            }
        }
        if let Some(s) = obj[*key].as_str() {
            if let Some(d) = parse_duration(&format!("retry after {}", s)) {
                return Some((now + d, "payload-duration".to_string()));
            }
        }
    }
    None
}

fn error_text(payload: &Value) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(s) = payload["error"].as_str() {
        parts.push(s.to_string());
    }
    for key in ["message", "error", "detail", "details", "reason"].iter() {
        if let Some(s) = payload["error"][*key].as_str() {
            parts.push(s.to_string());
        }
    }
    if let Some(s) = payload["errorMessage"].as_str() {
        parts.push(s.to_string());
    }
    let joined = parts.join("\n").trim().to_string();
    if !joined.is_empty() && !(is_quota_error(&joined) && parse_duration(&joined).is_none() && iso_after_keyword(&joined, 0).is_none()) {
        return joined;
    }
    let tail = common::read_tail(payload["transcriptPath"].as_str().unwrap_or(""), TAIL);
    let lines: Vec<String> = tail.lines().map(|l| l.to_string()).collect();
    let n = lines.len();
    for k in 0..n {
        if k >= 8 {
            break;
        }
        let row: Value = serde_json::from_str(&lines[n - 1 - k]).unwrap_or(json!(null));
        let kind = row["type"].as_str().unwrap_or("").to_uppercase();
        if kind == "USER_INPUT" || kind == "PLANNER_RESPONSE" {
            break;
        }
        if kind == "ERROR" || kind == "ERROR_MESSAGE" || kind == "SYSTEM_MESSAGE" || kind == "QUOTA_EXHAUSTED" || row["status"].as_str().unwrap_or("").to_uppercase() == "ERROR" {
            for key in ["error", "content", "message"].iter() {
                if let Some(s) = row[*key].as_str() {
                    parts.push(s.to_string());
                }
            }
            break;
        }
    }
    parts.join("\n").trim().to_string()
}

fn statusline_reset(now: i64) -> Option<(i64, String)> {
    let snap = common::read_owned_json(&format!("{}/.ultraterm/antigravity/usage.json", common::home_dir()), MAX_STATE);
    if snap["source"].as_str() != Some("antigravity-statusline") || snap["available"].as_bool() != Some(true) {
        return None;
    }
    let age = now - snap["capturedAt"].as_i64().unwrap_or(0);
    if age < -60 || age > 600 {
        return None;
    }
    let five = snap["fiveHour"]["resetsAt"].as_i64().unwrap_or(0);
    let week = snap["sevenDay"]["resetsAt"].as_i64().unwrap_or(0);
    if snap["sevenDay"]["usedPercent"].as_f64().unwrap_or(0.0) >= 99.9 && week > now - 60 && week > five {
        return Some((week, "statusline-7d".to_string()));
    }
    if snap["fiveHour"]["usedPercent"].as_f64().unwrap_or(0.0) >= 99.0 && five > now - 60 {
        return Some((five, "statusline-5h".to_string()));
    }
    None
}

/// (reset epoch, source), or the reason there is nothing to schedule.
fn quota_reset(payload: &Value, now: i64, max_wait: i64) -> Result<(i64, String), String> {
    if payload["terminationReason"].as_str().unwrap_or("").trim().to_uppercase() != "ERROR" {
        return Err("not_error_stop".to_string());
    }
    let mut found = structured_reset(payload, now);
    if found.is_none() {
        found = structured_reset(&payload["error"], now);
    }
    let text = error_text(payload);
    if (found.is_none() && !is_quota_error(&text)) || excluded(&fold(&text)) {
        return Err("non_quota_error".to_string());
    }
    if found.is_none() {
        if let Some(ts) = iso_after_keyword(&text, now) {
            found = Some((ts, "error-iso".to_string()));
        } else if let Some(d) = parse_duration(&text) {
            found = Some((now + d, "error-duration".to_string()));
        } else {
            found = statusline_reset(now);
        }
    }
    let Some((reset, source)) = found else {
        return Err("no_reset_timestamp".to_string());
    };
    if reset - now > max_wait {
        return Err("exceeds_max_wait".to_string());
    }
    Ok((reset, source))
}

// ---- hold and activity ----

fn safe_id(raw: &str) -> String {
    if !raw.is_empty() && raw.len() <= 128 && raw != "." && raw != ".." && raw.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-') {
        return raw.to_string();
    }
    let digest = sha256::str(raw);
    format!("conv-{}", &digest[..24])
}

fn operator_text(text: &str) -> String {
    let mut t = text.to_string();
    for _ in 0..32 {
        let lower = t.to_lowercase();
        let (Some(a), Some(b)) = (lower.find("<system-reminder>"), lower.find("</system-reminder>")) else {
            break;
        };
        if b < a {
            break;
        }
        t = format!("{}{}", &t[..a], &t[b + 18..]);
    }
    t.replace("<USER_REQUEST>", "").replace("</USER_REQUEST>", "").trim().to_string()
}

fn says_hold(text: &str) -> bool {
    let t = operator_text(text).to_lowercase();
    let first = t.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_')).next().unwrap_or("").to_string();
    first == "hold" || first == "stop" || first == "pause" || has_any(&t, "operator hold|do not continue|do not resume")
}

fn latest_user_text(transcript: &str) -> String {
    let mut last = String::new();
    for line in common::read_tail(transcript, TAIL).lines() {
        let row: Value = serde_json::from_str(line).unwrap_or(json!(null));
        if row["type"].as_str() == Some("USER_INPUT") {
            if let Some(s) = row["content"].as_str() {
                last = s.to_string();
            }
        }
    }
    last
}

fn owned_file(path: &str) -> bool {
    fs::symlink_metadata(path).map(|m| m.is_file() && m.uid() == common::uid()).unwrap_or(false)
}

/// Why an operator HOLD is active, or empty.
fn hold_reason(conversation: &str, user_input: &str, transcript: &str) -> String {
    if is_true(&common::env_str("STEAK_ANTIGRAVITY_HOLD")) || is_true(&common::env_str("ULTRATERM_HOLD")) {
        return "env".to_string();
    }
    if says_hold(user_input) {
        return "last_user_input".to_string();
    }
    if says_hold(&latest_user_text(transcript)) {
        return "transcript_hold".to_string();
    }
    let home = common::home_dir();
    if safe_id(conversation) == conversation && owned_file(&format!("{}/.cache/agent-hold/{}/hold-handoff.md", home, conversation)) {
        return "agent_hold_file".to_string();
    }
    for var in ["ULTRATERM_JOB_ID", "UT_COORDINATOR_JOB_ID"].iter() {
        let job = common::env_str(var);
        if !job.is_empty() && safe_id(&job) == job && owned_file(&format!("{}/.cache/ut-coordinator/{}/hold-handoff.md", home, job)) {
            return "coordinator_hold_file".to_string();
        }
    }
    String::new()
}

fn snapshot(transcript: &str) -> Value {
    match fs::symlink_metadata(transcript) {
        Ok(m) => {
            if m.is_file() && m.uid() == common::uid() {
                json!( {
                    "size": m.len(), "ino": m.ino()
                })
            } else {
                json!( {})
            }
        }
        Err(_) => json!( {}),
    }
}

// New user or model steps since scheduling.
fn activity(transcript: &str, base: &Value) -> String {
    let Some(size) = base["size"].as_u64() else {
        return String::new();
    };
    let now = snapshot(transcript);
    let Some(current) = now["size"].as_u64() else {
        return String::new();
    };
    if now["ino"].as_u64() != base["ino"].as_u64() {
        return "transcript_rotated".to_string();
    }
    if current < size {
        return "transcript_truncated".to_string();
    }
    if current == size {
        return String::new();
    }
    let grown = if current - size > TAIL {
        TAIL
    } else {
        current - size
    };
    for line in common::read_tail(transcript, grown + 1).lines() {
        let row: Value = serde_json::from_str(line).unwrap_or(json!(null));
        let kind = row["type"].as_str().unwrap_or("").to_uppercase();
        if kind == "USER_INPUT" || kind == "PLANNER_RESPONSE" || kind == "TOOL_RESULT" {
            return format!("transcript_activity:{}", kind.to_lowercase());
        }
    }
    String::new()
}

// GetConversation on Antigravity's loopback API. A raw socket: no proxy, no redirect.
fn conversation_state(conversation: &str) -> Value {
    let address = common::env_str("ANTIGRAVITY_LS_ADDRESS");
    let token = common::env_str("ANTIGRAVITY_CSRF_TOKEN");
    let loopback = address.starts_with("127.0.0.1:") || address.starts_with("localhost:") || address.starts_with("[::1]:");
    if !loopback || token.is_empty() || token.contains("\r") || token.contains("\n") || is_false(&common::env_str("STEAK_ANTIGRAVITY_AUTO_RESUME_CHECK_LS")) {
        return json!(null);
    }
    let Ok(mut stream) = TcpStream::connect(&address) else {
        return json!(null);
    };
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(3)));
    let body = serde_json::to_string(&json!( {
        "conversationId": conversation
    })).unwrap_or_default();
    let request = format!("POST /product.v1.ConversationService/GetConversation HTTP/1.0\r\nHost: {}\r\nContent-Type: application/json\r\nConnect-Protocol-Version: 1\r\nx-antigravity-csrf-token: {}\r\nContent-Length: {}\r\n\r\n{}", address, token, body.len(), body);
    if stream.write_all(request.as_bytes()).is_err() {
        return json!(null);
    }
    let mut bytes: Vec<u8> = Vec::new();
    let _ = stream.read_to_end(&mut bytes);
    let text = String::from_utf8_lossy(&bytes).to_string();
    if !text.starts_with("HTTP/1.0 200") && !text.starts_with("HTTP/1.1 200") {
        return json!(null);
    }
    match text.find("\r\n\r\n") {
        Some(at) => serde_json::from_str(&text[at + 4..]).unwrap_or(json!(null)),
        None => json!(null),
    }
}

// ---- auto-resume state ----

fn lock(path: &str) -> Option<fs::File> {
    let mut options = fs::OpenOptions::new();
    let file = options.write(true).create(true).mode(0o600).open(path).ok()?;
    let fd = file.as_raw_fd();
    if unsafe {
        flock(fd, 2)
    } != 0 {
        return None;
    }
    Some(file)
}

fn resume_dir() -> String {
    format!("{}/auto-resume", common::data_dir(&common::home_dir()))
}

fn state_files(dir: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if common::private_dir(dir) {
        for name in common::dir_names(dir).iter() {
            if name.ends_with(".json") && !name.starts_with(".") {
                out.push(format!("{}/{}", dir, name));
            }
        }
    }
    out
}

fn is_waiter(pid: i64, token: &str) -> bool {
    if token.is_empty() || pid <= 1 {
        return false;
    }
    let r = common::run("ps", vec!["-o".to_string(), "args=".to_string(), "-p".to_string(), pid.to_string()]);
    r.ok && r.out.contains("auto-resume waiter") && r.out.contains(token)
}

fn stop_waiter(state: &Value) {
    let pid = state["waiterPid"].as_i64().unwrap_or(0);
    if pid != std::process::id() as i64 && is_waiter(pid, state["token"].as_str().unwrap_or("")) {
        common::send_signal(pid, 15);
    }
}

fn end_state(state: &mut Value, status: &str, reason: &str) {
    state["status"] = json!(status);
    state["cancelReason"] = json!(reason);
    state["waiterPid"] = json!(null);
    state["updatedAt"] = json!(common::now_secs());
}

/// Cancel a scheduled timer; `expected` limits this to one token.
fn cancel(dir: &str, conversation: &str, reason: &str, reset_attempts: bool, expected: &str) -> bool {
    if conversation.is_empty() || !common::private_dir(dir) {
        return false;
    }
    let path = format!("{}/{}.json", dir, safe_id(conversation));
    if fs::symlink_metadata(&path).is_err() {
        return false;
    }
    let guard = lock(&path.replace(".json", ".lock"));
    if guard.is_none() {
        return false;
    }
    let mut state = common::read_owned_json(&path, MAX_STATE);
    if !state.is_object() || (!expected.is_empty() && state["token"].as_str() != Some(expected)) {
        return false;
    }
    let scheduled = state["status"].as_str() == Some("scheduled");
    if scheduled {
        stop_waiter(&state);
        end_state(&mut state, "cancelled", reason);
    }
    let reset = reset_attempts && state["attempt"].as_i64().unwrap_or(0) != 0;
    if reset {
        state["attempt"] = json!(0);
    }
    if scheduled || reset {
        common::write_json(&path, &state);
    }
    scheduled
}

fn cancel_terminal(terminal: &str, exclude: &str) {
    let dir = resume_dir();
    for path in state_files(&dir).iter() {
        let state = common::read_owned_json(path, MAX_STATE);
        let conversation = state["conversationId"].as_str().unwrap_or("").to_string();
        if state["status"].as_str() == Some("scheduled") && conversation != exclude && state["transport"]["terminalId"].as_str().unwrap_or("").to_lowercase() == terminal.to_lowercase() {
            cancel(&dir, &conversation, "new_session", false, "");
        }
    }
}

fn sweep_states(dir: &str, now: i64) {
    for path in state_files(dir).iter() {
        let Ok(m) = fs::symlink_metadata(path) else {
            continue;
        };
        if now - (m.mtime() as i64) < 604800 {
            continue;
        }
        let state = common::read_owned_json(path, MAX_STATE);
        if state["status"].as_str() == Some("scheduled") && is_waiter(state["waiterPid"].as_i64().unwrap_or(0), state["token"].as_str().unwrap_or("")) {
            continue;
        }
        let _ = fs::remove_file(path);
        let _ = fs::remove_file(&path.replace(".json", ".lock"));
    }
}

fn agy_pid() -> i64 {
    let mut current = common::parent_pid();
    for _ in 0..12 {
        if current <= 1 {
            break;
        }
        let Some((up, name)) = common::process_row(current) else {
            break;
        };
        let shell = name == "sh" || name == "bash" || name == "zsh" || name == "dash" || name == "fish" || name == "env" || name == "timeout";
        if !shell {
            return current;
        }
        current = up;
    }
    0
}

// False for an `agy` nested under another `agy` (spawned from a tool call).
fn pane_process(pane_pid: i64) -> bool {
    pane_pid > 1 && agy_pid() == pane_pid
}

/// Evaluate a Stop payload and schedule at most one post-reset resume.
fn schedule(payload: &Value) -> Result<String, String> {
    let cfg = load_config();
    if !cfg.enabled {
        return Err("disabled".to_string());
    }
    let conversation = payload["conversationId"].as_str().unwrap_or("").trim().to_string();
    if conversation.is_empty() {
        return Err("missing_conversation_id".to_string());
    }
    let now = common::now_secs();
    let dir = resume_dir();
    let (reset, source) = match quota_reset(payload, now, cfg.max_wait) {
        Ok(found) => found,
        Err(why) => {
            if why == "non_quota_error" {
                cancel(&dir, &conversation, &why, false, "");
            }
            return Err(why);
        }
    };
    let transcript = payload["transcriptPath"].as_str().unwrap_or("").to_string();
    let held = hold_reason(&conversation, payload["lastUserInput"].as_str().unwrap_or(""), &transcript);
    if !held.is_empty() {
        cancel(&dir, &conversation, &format!("hold:{}", held), false, "");
        return Err(format!("hold:{}", held));
    }
    let conv = conversation_state(&conversation);
    if !conv["metadata"]["parentConversationId"].as_str().unwrap_or("").is_empty() {
        return Err("child_conversation".to_string());
    }
    let identity = common::terminal_identity();
    let terminal = identity["terminalId"].as_str().unwrap_or("").to_string();
    if !common::is_uuid(&terminal) {
        common::warn("auto-resume: quota reset detected, but no UltraTerm terminal identity is active; skipping");
        return Err("no_utp_transport".to_string());
    }
    if !pane_process(identity["panePid"].as_i64().unwrap_or(0)) {
        return Err("nested_process".to_string());
    }
    if !common::ensure_private_dir(&dir) {
        return Err("unsafe_state_dir".to_string());
    }
    sweep_states(&dir, now);
    let path = format!("{}/{}.json", dir, safe_id(&conversation));
    let guard = lock(&path.replace(".json", ".lock"));
    if guard.is_none() {
        return Err("lock_failed".to_string());
    }
    let mut prev = common::read_owned_json(&path, MAX_STATE);
    let scheduled = prev["status"].as_str() == Some("scheduled");
    let attempt = prev["attempt"].as_i64().unwrap_or(0) + 1;
    let jitter = if cfg.jitter == 0 {
        0
    } else {
        let seed = sha256::str(&format!("{} {} {}", conversation, now, std::process::id()));
        let mut n: i64 = 0;
        for c in seed.chars().take(8) {
            n = n * 31 + (c as i64);
        }
        n % (cfg.jitter + 1)
    };
    let wake = (if reset > now {
        reset
    } else {
        now
    }) + cfg.buffer + jitter;
    let old_wake = prev["wakeAt"].as_i64().unwrap_or(0);
    if scheduled && old_wake - wake <= 120 && wake - old_wake <= 120 && is_waiter(prev["waiterPid"].as_i64().unwrap_or(0), prev["token"].as_str().unwrap_or("")) {
        return Ok("deduplicated".to_string());
    }
    if attempt > cfg.retries {
        prev["status"] = json!("max_retries");
        common::write_json(&path, &prev);
        return Err("max_retries_reached".to_string());
    }
    if scheduled {
        stop_waiter(&prev);
    }
    let token = sha256::str(&format!("{} {} {} {}", conversation, now, wake, std::process::id()))[..32].to_string();
    let parent = agy_pid();
    let mut record = json!( {
        "schemaVersion": 1, "conversationId": conversation.clone(), "status": "scheduled", "token": token.clone(),
        "attempt": attempt, "maxRetries": cfg.retries, "resetAt": reset, "bufferSeconds": cfg.buffer,
        "jitterSeconds": jitter, "wakeAt": wake, "scheduledAt": now, "resetSource": source,
        "waiterPid": null, "parentPid": if parent > 1 {
            json!(parent)
        } else {
            json!(null)
        },
        "transcriptPath": transcript.clone(), "transcriptBaseline": snapshot(&transcript),
        "conversationUpdateTime": conv["state"]["updateTime"].as_str().unwrap_or(""), "prompt": cfg.prompt.clone(),
        "transport": {
            "kind": "utp", "terminalId": terminal, "harness": identity["catalogHarness"].as_str().unwrap_or("antigravity")
        },
        "updatedAt": now
    });
    if !common::write_json(&path, &record) {
        return Err("state_write_failed".to_string());
    }
    let Ok(exe) = env::current_exe() else {
        return Err("waiter_spawn_failed".to_string());
    };
    let args = vec!["auto-resume".to_string(), "waiter".to_string(), "--state".to_string(), path.clone(), "--token".to_string(), token];
    let pid = common::spawn_detached(&format!("{}", exe.display()), args);
    if pid == 0 {
        end_state(&mut record, "failed", "waiter_spawn_failed");
        common::write_json(&path, &record);
        return Err("waiter_spawn_failed".to_string());
    }
    record["waiterPid"] = json!(pid);
    common::write_json(&path, &record);
    eprintln!("[steak-antigravity] auto-resume scheduled for {}: resetAt={}, wakeAt={} (attempt {}/{})", conversation, reset, wake, attempt, cfg.retries);
    Ok("scheduled".to_string())
}

// Why a scheduled resume must no longer fire (checks that need no subprocess lookups).
fn withdrawn(state: &Value) -> String {
    if !load_config().enabled {
        return "disabled".to_string();
    }
    if let Some(parent) = state["parentPid"].as_i64() {
        if !common::pid_alive(parent) {
            return "session_ended".to_string();
        }
    }
    let transcript = state["transcriptPath"].as_str().unwrap_or("").to_string();
    let held = hold_reason(state["conversationId"].as_str().unwrap_or(""), "", &transcript);
    if !held.is_empty() {
        return format!("hold:{}", held);
    }
    activity(&transcript, &state["transcriptBaseline"])
}

// Re-verify every guard under the lock, then send once.
fn deliver(path: &str, token: &str) {
    let lock_path = path.replace(".json", ".lock");
    let mut terminal = String::new();
    let mut prompt = String::new();
    {
        let guard = lock(&lock_path);
        let mut state = common::read_owned_json(path, MAX_STATE);
        if guard.is_none() || state["token"].as_str() != Some(token) || state["status"].as_str() != Some("scheduled") {
            return;
        }
        let now = common::now_secs();
        let mut why = withdrawn(&state);
        if why.is_empty() && now > state["wakeAt"].as_i64().unwrap_or(0) + 3600 {
            why = "stale_wake_window".to_string();
        }
        if why.is_empty() {
            let conv = conversation_state(state["conversationId"].as_str().unwrap_or(""));
            let run_state = conv["state"]["runState"].as_str().unwrap_or("").to_string();
            let before = state["conversationUpdateTime"].as_str().unwrap_or("").to_string();
            let after = conv["state"]["updateTime"].as_str().unwrap_or("").to_string();
            if !run_state.is_empty() && run_state != "RUN_STATE_IDLE" {
                why = format!("conversation_state:{}", run_state);
            } else if !before.is_empty() && !after.is_empty() && before != after {
                why = "conversation_updated".to_string();
            }
        }
        terminal = state["transport"]["terminalId"].as_str().unwrap_or("").to_string();
        if why.is_empty() {
            why = "terminal_gone_or_exited".to_string();
            for row in common::utp_terminals().iter() {
                if row["terminalId"].as_str().unwrap_or("").to_lowercase() == terminal.to_lowercase() && row["exited"].as_bool() != Some(true) {
                    let expected = state["transport"]["harness"].as_str().unwrap_or("").to_string();
                    let live = row["harness"].as_str().unwrap_or("").to_string();
                    why = if !expected.is_empty() && !live.is_empty() && live != expected {
                        "terminal_harness_changed".to_string()
                    } else {
                        String::new()
                    };
                }
            }
        }
        if !why.is_empty() {
            end_state(&mut state, "cancelled", &why);
            common::write_json(path, &state);
            return;
        }
        prompt = sanitize_prompt(state["prompt"].as_str().unwrap_or(""));
        state["status"] = json!("firing");
        if !common::write_json(path, &state) {
            return;
        }
    }
    let utp = format!("{}/.ultraterm/bin/utp", common::home_dir());
    let r = common::run(&utp, vec!["send".to_string(), "--id".to_string(), terminal.clone(), "--expected-id".to_string(), terminal, prompt]);
    let guard = lock(&lock_path);
    let mut latest = common::read_owned_json(path, MAX_STATE);
    if guard.is_some() && latest["token"].as_str() == Some(token) && latest["status"].as_str() == Some("firing") {
        if r.ok {
            end_state(&mut latest, "fired", "");
            latest["firedAt"] = json!(common::now_secs());
        } else {
            end_state(&mut latest, "failed", &common::one_line(r.err.trim(), 200));
        }
        common::write_json(path, &latest);
    }
}

fn run_waiter(path: &str, token: &str) -> i32 {
    let dir = common::parent_dir(path);
    if !path.starts_with("/") || !common::private_dir(&dir) {
        return 0;
    }
    loop {
        let state = common::read_owned_json(path, MAX_STATE);
        if state["token"].as_str() != Some(token) || state["status"].as_str() != Some("scheduled") {
            return 0;
        }
        let (Some(wake), Some(reset)) = (state["wakeAt"].as_i64(), state["resetAt"].as_i64()) else {
            return 0;
        };
        let why = withdrawn(&state);
        if !why.is_empty() {
            cancel(&dir, state["conversationId"].as_str().unwrap_or(""), &why, false, token);
            return 0;
        }
        // Never fire before reset + the minimum buffer.
        let due = if wake > reset + MIN_BUFFER {
            wake
        } else {
            reset + MIN_BUFFER
        };
        let left = due - common::now_secs();
        if left > 0 {
            std::time::sleep_ms(if left > 30 {
                30000
            } else {
                (left * 1000) as u64
            });
            continue;
        }
        deliver(path, token);
        return 0;
    }
}

/// `auto-resume [status | cancel [<conversationId>] | waiter --state <file> --token <t>]`
pub fn auto_resume_command(args: &[String]) -> i32 {
    let dir = resume_dir();
    let verb = if args.is_empty() {
        "status".to_string()
    } else {
        args[0].clone()
    };
    if verb == "waiter" && args.len() == 5 && args[1] == "--state" && args[3] == "--token" {
        return run_waiter(&args[2], &args[4]);
    }
    if verb == "cancel" {
        let mut count = 0;
        for path in state_files(&dir).iter() {
            let conversation = common::read_owned_json(path, MAX_STATE)["conversationId"].as_str().unwrap_or("").to_string();
            if (args.len() < 2 || args[1] == conversation) && cancel(&dir, &conversation, "operator_cancel", true, "") {
                count += 1;
            }
        }
        println!("Cancelled {} pending auto-resume timer(s).", count);
        return 0;
    }
    if verb == "status" {
        let cfg = load_config();
        let mut pending: Vec<Value> = Vec::new();
        for path in state_files(&dir).iter() {
            let s = common::read_owned_json(path, MAX_STATE);
            if s["status"].as_str() == Some("scheduled") {
                let alive = is_waiter(s["waiterPid"].as_i64().unwrap_or(0), s["token"].as_str().unwrap_or(""));
                pending.push(json!( {
                    "conversationId": s["conversationId"].clone(), "resetAt": s["resetAt"].clone(), "wakeAt": s["wakeAt"].clone(), "attempt": s["attempt"].clone(), "waiterAlive": alive
                }));
            }
        }
        let out = json!( {
            "enabled": cfg.enabled, "bufferSeconds": cfg.buffer, "jitterMaxSeconds": cfg.jitter, "maxWaitSeconds": cfg.max_wait, "maxRetries": cfg.retries, "optOutEnv": "STEAK_ANTIGRAVITY_AUTO_RESUME=0", "pending": pending
        });
        println!("{}", serde_json::to_string_pretty(&out).unwrap_or_default());
        return 0;
    }
    eprintln!("usage: auto-resume [status | cancel [<conversationId>]]");
    2
}

// ---- pane activity ----

fn hash_conversation(id: &str) -> String {
    if id.trim().is_empty() {
        return String::new();
    }
    sha256::str(id.trim())[..16].to_string()
}

// Keep entries of `{hash: time}` younger than `ttl`, without `drop`, at most 256.
fn prune(map: &Value, now: i64, ttl: i64, drop: &str) -> Value {
    let mut out = json!( {});
    let mut kept = 0;
    if let Some(entries) = map.as_object() {
        for (key, value) in entries.iter() {
            let ts = value.as_i64().unwrap_or(0);
            if key.len() == 16 && key.as_str() != drop && ts <= now + 300 && now - ts <= ttl && kept < 256 {
                out[key.as_str()] = json!(ts);
                kept += 1;
            }
        }
    }
    out
}

fn size_of(map: &Value) -> i64 {
    map.as_object().map(|m| m.len() as i64).unwrap_or(0)
}

fn count(value: i64) -> i64 {
    if value < 0 {
        0
    } else if value > 999 {
        999
    } else {
        value
    }
}

// Apply one event (`statusline` or a hook name) to a pane's private state.
fn apply_event(state: &mut Value, event: &str, payload: &Value, now: i64) {
    let mut coordinator = state["coordinatorHash"].as_str().unwrap_or("").to_string();
    let mut active = prune(&state["activeChildren"], now, 900, "");
    let mut done = prune(&state["completedChildren"], now, 21600, "");
    if event == "statusline" {
        let conv = hash_conversation(payload["conversation_id"].as_str().unwrap_or(""));
        if !conv.is_empty() {
            if !coordinator.is_empty() && coordinator != conv {
                active = json!( {});
                done = json!( {});
            }
            coordinator = conv;
            state["coordinatorPinnedByStatusline"] = json!(true);
        }
        let mut running = 0;
        let mut finished = 0;
        if let Some(list) = payload["subagents"].as_array() {
            for item in list.iter() {
                let status = item["status"].as_str().unwrap_or("").to_lowercase();
                let sub = item["state"].as_str().unwrap_or("").to_lowercase();
                if status == "running" && !(sub == "waiting" || sub == "idle" || sub == "paused" || sub == "sleeping") {
                    running += 1;
                } else if status == "completed" || status == "done" || status == "finished" || status == "failed" || status == "cancelled" || status == "canceled" {
                    finished += 1;
                }
            }
        }
        state["statuslineActive"] = json!(count(running));
        state["statuslineCompleted"] = json!(count(finished));
        state["taskCount"] = json!(count(payload["task_count"].as_i64().unwrap_or(0)));
        let raw = payload["agent_state"].as_str().unwrap_or("").to_lowercase();
        let known = !raw.is_empty() && "|initializing|idle|working|waiting|thinking|executing|authenticating|error|".contains(&format!("|{}|", raw));
        state["agentState"] = json!(if known {
            raw
        } else {
            "idle".to_string()
        });
    } else {
        let conv = hash_conversation(payload["conversationId"].as_str().unwrap_or(""));
        let pinned = state["coordinatorPinnedByStatusline"].as_bool() == Some(true);
        if !pinned && event == "session-start" && size_of(&active) == 0 && (coordinator.is_empty() || state["agentState"].as_str() != Some("working")) {
            if coordinator != conv {
                done = json!( {});
            }
            coordinator = conv.clone();
        }
        if coordinator.is_empty() {
        } else if conv == coordinator {
            if event == "pre-invocation" || event == "post-tool" {
                state["agentState"] = json!("working");
            } else if event == "stop" {
                state["agentState"] = json!("idle");
            }
        } else if event == "stop" || (event == "post-tool" && payload["toolCall"]["name"].as_str() == Some("swarm_wait")) {
            if active[conv.as_str()].as_i64().is_some() {
                active = prune(&active, now, 900, &conv);
                done[conv.as_str()] = json!(now);
                let shown = state["statuslineActive"].as_i64().unwrap_or(0);
                if shown > 0 {
                    state["statuslineActive"] = json!(if size_of(&active) > shown - 1 {
                        size_of(&active)
                    } else {
                        shown - 1
                    });
                }
            }
        } else if event == "post-invocation" {
            if active[conv.as_str()].as_i64().is_some() {
                active[conv.as_str()] = json!(now);
            }
        } else if event == "session-start" || event == "pre-invocation" || event == "post-tool" {
            active[conv.as_str()] = json!(now);
            done = prune(&done, now, 21600, &conv);
        }
    }
    state["coordinatorHash"] = json!(coordinator);
    state["activeChildren"] = active;
    state["completedChildren"] = done;
}

fn public_snapshot(state: &Value, source: &str, pid: i64, now: i64) -> Value {
    let active = size_of(&state["activeChildren"]);
    let done = size_of(&state["completedChildren"]);
    let shown_active = state["statuslineActive"].as_i64().unwrap_or(0);
    let shown_done = state["statuslineCompleted"].as_i64().unwrap_or(0);
    json!( {
        "schemaVersion": 1, "source": source, "pid": pid, "capturedAt": now,
        "activeSubagents": count(if shown_active > active {
            shown_active
        } else {
            active
        }),
        "inactiveSubagents": count(if shown_done > done {
            shown_done
        } else {
            done
        }),
        "taskCount": count(state["taskCount"].as_i64().unwrap_or(0)),
        "agentState": state["agentState"].as_str().unwrap_or("idle")
    })
}

// Remove `pid-<n>.json` state and pane files of processes that are gone.
fn sweep_panes(state_dir: &str, out_dir: &str) {
    for name in common::dir_names(state_dir).iter().take(256) {
        if name.starts_with("pid-") {
            let pid = name[4..].split('.').next().unwrap_or("").parse::<i64>().unwrap_or(0);
            if pid > 1 && !common::pid_alive(pid) {
                let _ = fs::remove_file(&format!("{}/{}", state_dir, name));
            }
        }
    }
    for name in common::dir_names(out_dir).iter().take(256) {
        let path = format!("{}/{}", out_dir, name);
        let pid = common::read_owned_json(&path, MAX_STATE)["pid"].as_i64().unwrap_or(0);
        if pid > 1 && !common::pid_alive(pid) {
            let _ = fs::remove_file(&path);
        }
    }
}

/// Publish per-pane activity for one event. Does nothing outside a verified pane.
pub fn record_activity(event: &str, payload: &Value) -> bool {
    if event != "statusline" && payload["conversationId"].as_str().unwrap_or("").trim().is_empty() {
        return false;
    }
    let pane = common::pane_session();
    let session = pane["tmuxSession"].as_str().unwrap_or("").to_string();
    let pid = pane["panePid"].as_i64().unwrap_or(0);
    if pid <= 1 || !common::valid_session(&session) || !common::is_ancestor(pid) {
        return false;
    }
    let home = common::home_dir();
    let state_dir = format!("{}/pane-activity", common::data_dir(&home));
    let out_dir = format!("{}/.ultraterm/antigravity/panes", home);
    if !common::ensure_private_dir(&state_dir) || !common::ensure_private_dir(&out_dir) {
        return false;
    }
    let now = common::now_secs();
    let guard = lock(&format!("{}/pid-{}.lock", state_dir, pid));
    if guard.is_none() {
        return false;
    }
    let path = format!("{}/pid-{}.json", state_dir, pid);
    let mut state = common::read_owned_json(&path, MAX_STATE);
    if state["pid"].as_i64() != Some(pid) {
        state = json!( {
            "pid": pid, "agentState": "idle"
        });
    }
    if event == "session-start" {
        sweep_panes(&state_dir, &out_dir);
    }
    apply_event(&mut state, event, payload, now);
    let previous = state["lastPublishedSession"].as_str().unwrap_or("").to_string();
    let source = if event == "statusline" {
        "antigravity-statusline"
    } else {
        "steak-antigravity"
    };
    if !common::write_json(&format!("{}/{}.json", out_dir, session), &public_snapshot(&state, source, pid, now)) {
        return false;
    }
    // A renumbered slot leaves its old file behind.
    if previous != session && common::valid_session(&previous) {
        let old = format!("{}/{}.json", out_dir, previous);
        if common::read_owned_json(&old, MAX_STATE)["pid"].as_i64() == Some(pid) {
            let _ = fs::remove_file(&old);
        }
    }
    state["lastPublishedSession"] = json!(session);
    common::write_json(&path, &state)
}

/// `hook pane-activity <event>`: read the hook payload and publish activity.
pub fn hook_pane_activity(event: &str) {
    record_activity(event, &common::read_hook_stdin());
    println!("{}", "{}");
}

// ---- stop ----

fn open_titles(data: &Value) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for key in ["items", "tasks", "steps"].iter() {
        if let Some(list) = data[*key].as_array() {
            for item in list.iter() {
                let status = item["status"].as_str().unwrap_or("").to_lowercase();
                if status == "pending" || status == "in_progress" || status == "open" {
                    out.push(item["title"].as_str().unwrap_or(item["text"].as_str().unwrap_or(item["step"].as_str().unwrap_or("untitled"))).to_string());
                }
            }
        }
    }
    out
}

fn open_todos(conversation: &str, cwd: &str) -> Vec<String> {
    let mut best: Vec<String> = Vec::new();
    if conversation.is_empty() {
        return best;
    }
    let root = format!("{}/.steak-pi/todo", cwd);
    if !cwd.is_empty() && common::private_dir(&root) {
        let mut newest: i64 = 0;
        for name in common::dir_names(&root).iter() {
            let path = format!("{}/{}/todo.json", root, name);
            let data = common::read_owned_json(&path, 262144);
            if data["ownerSessionId"].as_str() != Some(conversation) {
                continue;
            }
            let mtime = fs::metadata(&path).map(|m| m.mtime() as i64).unwrap_or(0);
            let titles = open_titles(&data);
            if !titles.is_empty() && mtime >= newest {
                newest = mtime;
                best = titles;
            }
        }
    }
    if best.is_empty() && safe_id(conversation) == conversation {
        best = open_titles(&common::read_owned_json(&format!("{}/.steak-pi/todo/{}.json", common::home_dir(), conversation), 262144));
    }
    best
}

// Open items of the latest native `update_steps` plan in the transcript.
fn open_plan_steps(transcript: &str) -> Vec<String> {
    let mut plan = json!(null);
    for line in common::read_tail(transcript, 268435456).lines() {
        if !line.contains("\"update_steps\"") {
            continue;
        }
        let row: Value = serde_json::from_str(line).unwrap_or(json!(null));
        if let Some(calls) = row["tool_calls"].as_array() {
            for call in calls.iter() {
                if call["name"].as_str() == Some("update_steps") {
                    let mut steps = call["args"]["steps"].clone();
                    if let Some(text) = steps.as_str() {
                        steps = serde_json::from_str(text).unwrap_or(json!(null));
                    }
                    if steps.is_array() {
                        plan = json!( {
                            "steps": steps
                        });
                    }
                }
            }
        }
    }
    open_titles(&plan)
}

/// The Stop hook's answer. The UI transcript is flushed by the caller first.
pub fn stop(payload: &Value) -> Value {
    record_activity("stop", payload);
    let conversation = payload["conversationId"].as_str().unwrap_or("").to_string();
    let reason = payload["terminationReason"].as_str().unwrap_or("").trim().to_uppercase();
    let dir = resume_dir();
    if reason == "ERROR" {
        if let Err(why) = schedule(payload) {
            if why == "state_write_failed" || why == "unsafe_state_dir" || why == "waiter_spawn_failed" {
                common::warn(&format!("auto-resume scheduling failed: {}", why));
            }
        }
        return json!( {});
    }
    if reason == "USER_CANCELED" {
        cancel(&dir, &conversation, "user_canceled", false, "");
        return json!( {});
    }
    if reason != "NO_TOOL_CALL" {
        return json!( {});
    }
    cancel(&dir, &conversation, "turn_completed", true, "");
    let continuing = payload["continuationActive"].as_bool() == Some(true);
    if continuing || common::env_str("STEAK_ANTIGRAVITY_FINISH_GUARD") == "0" || payload["executionNum"].as_i64().unwrap_or(0) >= 3 {
        return json!( {});
    }
    let cwd = payload["cwd"].as_str().unwrap_or("").to_string();
    let mut open = open_todos(&conversation, &cwd);
    if open.is_empty() {
        open = open_plan_steps(payload["transcriptPath"].as_str().unwrap_or(""));
    }
    if open.is_empty() {
        return json!( {});
    }
    let preview = open.iter().take(5).map(|s| s.clone()).collect::<Vec<_>>().join(", ");
    json!( {
        "decision": "continue", "reason": format!("[steak-antigravity finish-guard] {} open todo item(s) remain ({}). Finish them or record a real external blocker before stopping.", open.len(), preview)
    })
}

pub fn hook_stop() {
    if common::env_str("STEAK_PI_ACP_HOST") == "1" {
        println!("{}", "{}");
        return;
    }
    let answer = stop(&common::read_hook_stdin());
    println!("{}", serde_json::to_string(&answer).unwrap_or_default());
}

// ---- session start ----

fn step(text: String) -> Value {
    json!( {
        "systemMessage": {
            "systemMessage": text
        }
    })
}

fn operator_rules() -> String {
    let home = common::home_dir();
    let mut path = format!("{}/.config/gauss/AGENTS.md", home);
    if !fs::metadata(&path).map(|m| m.is_file()).unwrap_or(false) {
        let mut agent = common::env_str("PI_CODING_AGENT_DIR");
        if agent.is_empty() {
            agent = format!("{}/.pi/agent", home);
        }
        path = format!("{}/AGENTS.md", common::expand_home(&agent, &home));
    }
    let Ok(text) = fs::read_to_string(&path) else {
        return String::new();
    };
    let mut shown = text.clone();
    if text.len() > 96000 {
        let mut cut = 96000;
        while !text.is_char_boundary(cut) {
            cut -= 1;
        }
        let notice = format!("[steak-antigravity] rules truncated: {} of {} bytes shown; read {} for the rest", cut, text.len(), path);
        eprintln!("{}", notice);
        shown = format!("{}\n\n{}", &text[..cut], notice);
    }
    format!("[steak-antigravity] Shared UltraTerm operator rules loaded from {}:\n\n{}", path, shown)
}

/// The SessionStart answer; `extra` are the work-rule and memory steps of the caller.
pub fn session_start(payload: &Value, extra: Vec<Value>) -> Value {
    record_activity("session-start", payload);
    let mut cwd = payload["cwd"].as_str().unwrap_or("").to_string();
    if cwd.is_empty() {
        cwd = env::current_dir().map(|p| format!("{}", p.display())).unwrap_or_default();
    }
    let mut steps: Vec<Value> = Vec::new();
    let rules = operator_rules();
    if !rules.is_empty() {
        steps.push(step(rules));
    }
    steps.extend(extra);
    let identity = common::terminal_identity();
    let terminal = identity["terminalId"].as_str().unwrap_or("").to_string();
    if !terminal.is_empty() {
        cancel_terminal(&terminal, payload["conversationId"].as_str().unwrap_or(""));
    }
    if identity["insideUltraTerm"].as_bool() == Some(true) {
        let mut text = format!("[steak-antigravity] UltraTerm pane identity: slot={}, pane={}, tmux={}", identity["slot"].as_i64().unwrap_or(0), identity["pane"].as_str().unwrap_or(""), identity["tmuxSession"].as_str().unwrap_or(""));
        let fields = [("terminalId", "terminalId"), ("harness", "harness"), ("launchProfile", "profile")];
        for (key, label) in fields.iter() {
            let value = identity[*key].as_str().unwrap_or("").to_string();
            if !value.is_empty() {
                text.push_str(&format!(", {}={}", label, value));
            }
        }
        steps.push(step(text));
    }
    let banner = common::claims_banner(&cwd);
    if !banner.is_empty() {
        steps.push(step(banner));
    }
    json!( {
        "injectSteps": steps
    })
}

pub fn hook_session_start(extra: Vec<Value>) {
    if common::env_str("STEAK_PI_ACP_HOST") == "1" {
        println!("{}", "{\"injectSteps\": []}");
        return;
    }
    let answer = session_start(&common::read_hook_stdin(), extra);
    println!("{}", serde_json::to_string(&answer).unwrap_or_default());
}

// ---- statusline ----

fn window(bucket: &Value) -> Value {
    let Some(rem) = bucket["remaining_fraction"].as_f64() else {
        return json!(null);
    };
    let rem = if rem < 0.0 {
        0.0
    } else if rem > 1.0 {
        1.0
    } else {
        rem
    };
    let used = ((1.0 - rem) * 1000000.0).round() / 10000.0;
    let resets = parse_iso(bucket["reset_time"].as_str().unwrap_or(""));
    json!( {
        "usedPercent": used, "resetsAt": match resets {
            Some(t) => json!(t), None => json!(null)
        }
    })
}

/// The non-PII quota snapshot, or `null` while no quota is loaded.
pub fn usage_snapshot(quota: &Value, credits: &Value, now: i64) -> Value {
    let five = window(&quota["gemini-5h"]);
    let week = window(&quota["gemini-weekly"]);
    let other_five = window(&quota["3p-5h"]);
    let other_week = window(&quota["3p-weekly"]);
    let has_other = !other_five.is_null() || !other_week.is_null();
    if five.is_null() && week.is_null() && !has_other {
        return json!(null);
    }
    let mut snap = json!( {
        "schemaVersion": 1, "source": "antigravity-statusline", "capturedAt": now, "available": true, "fiveHour": five, "sevenDay": week
    });
    if has_other {
        snap["claude"] = json!( {
            "fiveHour": other_five, "sevenDay": other_week
        });
    }
    if let Some(c) = credits.as_f64() {
        if c >= 0.0 && c <= 1000000000.0 {
            snap["credits"] = credits.clone();
        }
    }
    snap
}

fn write_usage(target: &str, snap: &Value) -> bool {
    target.starts_with("/") && common::ensure_private_dir(&common::parent_dir(target)) && common::write_json(target, snap)
}

fn agy_json(slash: &str) -> Value {
    let mut agy = common::env_str("STEAK_ANTIGRAVITY_AGY_BIN");
    if agy.is_empty() {
        agy = "agy".to_string();
    }
    let mut command = std::process::Command::new(&agy);
    command.args(vec!["-p".to_string(), slash.to_string(), "--output-format".to_string(), "json".to_string()]).stdin(std::process::Stdio::null());
    let Ok(done) = command.output() else {
        return json!(null);
    };
    if !done.status.success() || done.stdout.len() > 1048576 {
        return json!(null);
    }
    let doc: Value = serde_json::from_str(&String::from_utf8_lossy(&done.stdout)).unwrap_or(json!(null));
    doc["command"]["data"].clone()
}

// Map `/usage` groups back onto the statusLine bucket ids.
fn quota_from_usage(data: &Value) -> Value {
    let mut quota = json!( {});
    if let Some(groups) = data["groups"].as_array() {
        for group in groups.iter() {
            let name = group["name"].as_str().unwrap_or("").to_lowercase();
            if let Some(buckets) = group["buckets"].as_array() {
                for bucket in buckets.iter() {
                    let mut id = bucket["id"].as_str().unwrap_or("").to_string();
                    if id != "gemini-5h" && id != "gemini-weekly" && id != "3p-5h" && id != "3p-weekly" {
                        let span = bucket["window"].as_str().unwrap_or("").to_string();
                        if span != "5h" && span != "weekly" {
                            continue;
                        }
                        let family = if name.contains("gemini") {
                            "gemini"
                        } else {
                            "3p"
                        };
                        id = format!("{}-{}", family, span);
                    }
                    if quota[id.as_str()].as_object().is_none() {
                        quota[id.as_str()] = bucket.clone();
                    }
                }
            }
        }
    }
    quota
}

/// `statusline [--refresh] [--output <file>]`; `root` is the plugin folder and
/// `check_args` make this executable call `common::check_now`.
pub fn statusline(args: &[String], root: &str, check_args: Vec<String>) -> i32 {
    let mut target = String::new();
    let mut refresh = false;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--refresh" {
            refresh = true;
        } else if args[i] == "--output" && i + 1 < args.len() {
            target = args[i + 1].clone();
            i += 1;
        }
        i += 1;
    }
    let test = !target.is_empty();
    if !test {
        target = format!("{}/.ultraterm/antigravity/usage.json", common::home_dir());
    }
    if refresh {
        let usage = agy_json("/usage");
        if usage.is_null() {
            return 1;
        }
        let credits = agy_json("/credits")["remaining_credits"].clone();
        let snap = usage_snapshot(&quota_from_usage(&usage), &credits, common::now_secs());
        if snap.is_null() {
            return 1;
        }
        return if write_usage(&target, &snap) {
            0
        } else {
            2
        };
    }
    let payload: Value = serde_json::from_str(&common::read_stdin(4194304)).unwrap_or(json!(null));
    if !payload.is_object() {
        return 0;
    }
    // Quota first, so pane activity can never delay it under agy's statusLine timeout.
    let snap = usage_snapshot(&payload["quota"], &json!(null), common::now_secs());
    if !snap.is_null() {
        write_usage(&target, &snap);
    }
    if !test {
        record_activity("statusline", &payload);
        let line = common::footer_line(root, check_args);
        if !line.is_empty() {
            println!("{}", line);
        }
    }
    0
}

#[test]
fn test_quota_parsing() {
    assert_eq!(parse_duration("Resets in 4h32m15s"), Some(16335));
    assert_eq!(parse_duration("try again in about 1h 20 minutes."), Some(4800));
    assert_eq!(parse_iso("1970-01-02T00:00:00Z"), Some(86400));
    assert_eq!(parse_iso("1970-01-02T01:00:00.5+01:00"), Some(86400));
    assert_eq!(parse_iso("1970-01-02T00:00:00"), None);
    assert!(is_quota_error("RESOURCE_EXHAUSTED (code 429)"));
    assert!(!is_quota_error("connection reset by peer"));
    assert!(!is_quota_error("request 14290 failed"));
}

#[test]
fn test_quota_reset_signal() {
    let p = json!( {
        "terminationReason": "ERROR", "error": "Quota exceeded. Resets in 2h"
    });
    assert_eq!(quota_reset(&p, 1000, 21600).unwrap().0, 8200);
    assert_eq!(quota_reset(&p, 1000, 3600).unwrap_err(), "exceeds_max_wait");
    let p = json!( {
        "terminationReason": "ERROR", "error": "quota reset at: 1970-01-01T01:00:00Z"
    });
    assert_eq!(quota_reset(&p, 1000, 21600).unwrap().0, 3600);
}

#[test]
fn test_hold_words() {
    assert!(says_hold("<USER_REQUEST>stop</USER_REQUEST>"));
    assert!(says_hold("please do not resume"));
    assert!(!says_hold("stopwatch feature"));
}

#[test]
fn test_child_activity() {
    let mut state = json!( {
        "pid": 5, "agentState": "idle"
    });
    apply_event(&mut state, "session-start", &json!( {
        "conversationId": "main"
    }), 100);
    apply_event(&mut state, "pre-invocation", &json!( {
        "conversationId": "child"
    }), 101);
    assert_eq!(public_snapshot(&state, "x", 5, 101)["activeSubagents"].as_i64(), Some(1));
    apply_event(&mut state, "stop", &json!( {
        "conversationId": "child"
    }), 102);
    assert_eq!(public_snapshot(&state, "x", 5, 102)["inactiveSubagents"].as_i64(), Some(1));
}

#[test]
fn test_usage_snapshot() {
    let snap = usage_snapshot(&json!( {
        "gemini-5h": {
            "remaining_fraction": 0.25
        }
    }), &json!(3), 7);
    assert_eq!(snap["fiveHour"]["usedPercent"].as_f64(), Some(75.0));
    assert!(usage_snapshot(&json!( {}), &json!(null), 7).is_null());
}

/// The pane's PID, only when this process's first non-shell ancestor is that pane.
pub fn owned_pane_pid() -> Option<i64> {
    let pid = common::pane_session()["panePid"].as_i64().unwrap_or(0);
    if pane_process(pid) {
        Some(pid)
    } else {
        None
    }
}

/// True only for a conversation other than the coordinator the statusLine pinned for this pane.
pub fn is_child_conversation(conversation: &str) -> bool {
    let Some(pid) = owned_pane_pid() else {
        return false;
    };
    if conversation.trim().is_empty() {
        return false;
    }
    let state = common::read_owned_json(&format!("{}/pane-activity/pid-{}.json", common::data_dir(&common::home_dir()), pid), MAX_STATE);
    let coordinator = state["coordinatorHash"].as_str().unwrap_or("").to_string();
    state["pid"].as_i64() == Some(pid) && state["coordinatorPinnedByStatusline"].as_bool() == Some(true) && !coordinator.is_empty() && hash_conversation(conversation) != coordinator
}

/// A new model call in a conversation cancels its pending resume. Prints nothing.
pub fn cancel_pre_invocation(conversation: &str) {
    cancel(&resume_dir(), conversation, "pre_invocation", false, "");
}
