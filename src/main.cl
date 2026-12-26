// First slice of the native port: `version` and the owned-paths PreToolUse hook.
// The Python implementation stays authoritative until every command and hook is ported.
use std::env;
use std::fs;
use std::io::Read;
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

fn absolute(raw: &str, cwd: &str, home: &str) -> Option<String> {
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

fn within(target: &str, root: &str) -> bool {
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

fn hook_owned_paths() {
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

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let line = args.join(" ");
    if line == "version" || line == "--version" || line == "-v" {
        println!("{}", env!("CARGO_PKG_VERSION"));
    } else if line == "hook owned-paths" {
        hook_owned_paths();
    } else {
        eprintln!("steak-antigravity (native, partial port): version | hook owned-paths");
        std::process::exit(2);
    }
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
