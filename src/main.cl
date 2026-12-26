// Steak Antigravity: one program for the command line, every agy hook and the USAP MCP server.
mod cli;
mod common;
mod guards;
mod mcp_usap;
mod parity;
mod session_hooks;
mod transcript;
mod verify;
mod wait;

use std::env;
use serde_json:: {
    json, Value
};

fn acp_host() -> bool {
    common::env_str("STEAK_PI_ACP_HOST") == "1"
}

fn is_child(conversation: &str) -> bool {
    session_hooks::is_child_conversation(conversation)
}

fn owner_pid() -> Option<i64> {
    session_hooks::owned_pane_pid()
}

// Publish the UI Mode transcript before the session-start and stop hooks answer.
fn flush_transcript(event: &str, payload: &Value) {
    let ui_file = common::env_str("ULTRATERM_UI_TRANSCRIPT_FILE").trim().to_string();
    let session_id = common::env_str("ULTRATERM_UI_SESSION_ID").trim().to_string();
    if ui_file.is_empty() || session_id.is_empty() || !transcript::publisher_is_pane_process() {
        return;
    }
    let mut cwd = payload["cwd"].as_str().unwrap_or("").to_string();
    if cwd.is_empty() {
        cwd = env::current_dir();
    }
    let request = transcript::SyncRequest {
        ui_file: ui_file, session_id: session_id, conversation_id: payload["conversationId"].as_str().unwrap_or("").to_string(), source: payload["transcriptPath"].as_str().unwrap_or("").to_string(), cwd: cwd, event: event.to_string(), data_dir: parity::plugin_data_dir(), owner_pid: owner_pid()
    };
    if let Err(why) = transcript::sync_transcript(&request, &|c| is_child(c)) {
        parity::warn(&format!("UI transcript sync failed at {}: {}", event, why));
    }
}

fn hook_session_start() {
    if acp_host() {
        println!("{}", "{\"injectSteps\": []}");
        return;
    }
    let payload = common::read_hook_stdin();
    flush_transcript("session-start", &payload);
    let home = common::home_dir();
    let mut cwd = payload["cwd"].as_str().unwrap_or("").to_string();
    if cwd.is_empty() {
        cwd = env::current_dir();
    }
    parity::sweep_stale_state(&parity::plugin_data_dir(), parity::now_secs());
    let mut extra: Vec<Value> = Vec::new();
    let rules = parity::session_rules_message();
    if !rules.is_empty() {
        extra.push(json!( {
            "systemMessage": {
                "systemMessage": rules
            }
        }));
    }
    if let Some(memory) = parity::memory_message(&cwd, &home) {
        extra.push(json!( {
            "systemMessage": {
                "systemMessage": memory
            }
        }));
    }
    let answer = session_hooks::session_start(&payload, extra);
    println!("{}", serde_json::to_string(&answer).unwrap_or_default());
}

fn hook_stop() {
    if acp_host() {
        println!("{}", "{}");
        return;
    }
    let payload = common::read_hook_stdin();
    flush_transcript("stop", &payload);
    let answer = session_hooks::stop(&payload);
    println!("{}", serde_json::to_string(&answer).unwrap_or_default());
}

fn hook_transcript(event: &str) {
    let payload = if acp_host() {
        json!( {})
    } else {
        common::read_hook_stdin()
    };
    if !acp_host() {
        session_hooks::record_activity(event, &payload);
        let conversation = payload["conversationId"].as_str().unwrap_or("").to_string();
        if event == "pre-invocation" && !conversation.is_empty() {
            session_hooks::cancel_pre_invocation(&conversation);
        }
    }
    let answer = transcript::hook(event, &payload, owner_pid(), &|c| is_child(c), &|| mcp_usap::usap_ready());
    println!("{}", answer);
}

fn hook(args: &[String]) -> i32 {
    let name = args.get(0).map(|a| a.as_str()).unwrap_or("");
    if name == "session-start" {
        hook_session_start();
    } else if name == "stop" {
        hook_stop();
    } else if (name == "pre-invocation" || name == "post-invocation" || name == "post-tool" || name == "sync") {
        hook_transcript(name);
    } else if name == "owned-paths" {
        guards::hook_owned_paths();
    } else if name == "write-requires-read" {
        guards::hook_write_requires_read();
    } else if name == "verify-after-edit" {
        verify::hook();
    } else if name == "delegation" {
        guards::hook_delegation(mcp_usap::usap_ready());
    } else {
        eprintln!("steak-antigravity: unknown hook '{}'", name);
        return 2;
    }
    0
}

fn run(command: &str, rest: &[String]) -> i32 {
    if command == "version" || command == "--version" || command == "-v" {
        println!("{}", env!("CARGO_PKG_VERSION"));
    } else if command == "help" || command == "--help" || command == "-h" {
        println!("{}", cli::HELP);
    } else if command == "install" {
        return cli::install();
    } else if command == "uninstall" {
        return cli::uninstall();
    } else if command == "doctor" || command == "status" {
        return cli::doctor();
    } else if command == "auto-resume" {
        return cli::auto_resume(rest);
    } else if command == "update" {
        return common::update_command(rest, &cli::plugin_root());
    } else if command == "identity" {
        println!("{}", serde_json::to_string_pretty(&common::terminal_identity()).unwrap_or_default());
    } else {
        eprintln!("{}", cli::HELP);
        return 2;
    }
    0
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let command = args.get(0).map(|a| a.to_string()).unwrap_or("status".to_string());
    let rest: Vec<String> = args.iter().skip(1).map(|a| a.clone()).collect();
    // Machine entry points print only their own answer.
    let code = if command == "hook" {
        hook(&rest)
    } else if command == "mcp-usap" {
        mcp_usap::run_mcp_usap()
    } else if command == "usap-wait" {
        wait::run(&rest)
    } else if command == "statusline" {
        session_hooks::statusline(&rest, &cli::plugin_root(), vec!["update-check".to_string()])
    } else if command == "update-check" {
        common::run_background(&cli::plugin_root())
    } else {
        let code = run(&command, &rest);
        if command != "install" && command != "uninstall" && command != "update" {
            cli::after_command();
        }
        code
    };
    std::process::exit(code);
}
