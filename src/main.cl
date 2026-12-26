// Partial native port: `version` and the PreToolUse guard hooks.
// The Python implementation stays authoritative until every command and hook is ported.
mod guards;

use std::env;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let line = args.join(" ");
    if line == "version" || line == "--version" || line == "-v" {
        println!("{}", env!("CARGO_PKG_VERSION"));
    } else if line == "hook owned-paths" {
        guards::hook_owned_paths();
    } else if line == "hook write-requires-read" {
        guards::hook_write_requires_read();
    } else if line == "hook delegation" {
        // false until the native USAP server is ported: never deny without a delegation route.
        guards::hook_delegation(false);
    } else {
        eprintln!("steak-antigravity (native, partial port): version | hook owned-paths|write-requires-read|delegation");
        std::process::exit(2);
    }
}
