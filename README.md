# Steak Antigravity

[![Latest release](https://img.shields.io/github/v/release/michael-berardi/steak-antigravity?style=flat-square&label=release)](https://github.com/michael-berardi/steak-antigravity/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-green?style=flat-square)](LICENSE)
[![Zero npm deps](https://img.shields.io/badge/npm_deps-0-555?style=flat-square)](package.json)
[![Antigravity CLI](https://img.shields.io/badge/Antigravity-plugin-3178C6?style=flat-square)](#what-it-adds)

**Subagents, edit verification, owned-path guards, and transcript sync for Google Antigravity CLI (`agy`).**

[What it adds](#what-it-adds) · [Quota Auto-Resume](#quota-auto-resume) · [Install](#install) · [Provider Neutrality](#provider-neutrality) · [Privacy](#privacy)

`steak-antigravity` is a provider-neutral native Antigravity plugin that connects `agy`
to the shared UltraTerm and Steak Pi ecosystem using Antigravity's supported
plugin mechanisms (`plugin.json`, `mcp_config.json`, `hooks.json`, `rules/`,
and `skills/`).

MIT. Zero runtime npm dependencies. By [Pareto Cybernetics](https://paretocybernetics.com).

## What it adds

| Capability | Mechanism | What it does |
| --- | --- | --- |
| **USAP subagents** | `mcp_config.json` + `lib/usap-bridge.mjs` | Hosts Steak Pi's `ultraterm-subagents` extension over stdio MCP (`ultraterm_subagents`, `ultraterm_hub`), honoring `~/.config/ultraterm/routing.json`. Fail-closed stand-in parent with a hard ~150 s call deadline, schema-backed argument validation, launcher-matched Pi runtime resolution, stale-bridge notices, per-turn route availability publishing, and an enriched deterministic Overview. |
| **UltraTerm UI Mode** | `scripts/ui_transcript_sync.py` | Publishes Antigravity `transcript.jsonl` incrementally to `ULTRATERM_UI_TRANSCRIPT_FILE` in `ultraterm.transcript/1` format (mode `0600`, exclusive create, atomic `/new` rotation, `stopReason: "stop"`). |
| **Shared operator rules, memory & skills** | `scripts/session_start.py` + `lib/parity.py` + `skills/` | Injects `~/.pi/agent/AGENTS.md` (up to 96 KB UTF-8 with truncation notice), UltraTerm memory (`retex memory context`), and Steak Pi work/file rules on `SessionStart`, ships the Antigravity `ultraterm-subagent-protocol` skill, and wires `~/.config/agents/skills` into Antigravity discovery. |
| **UTP peer awareness, route notice & USAP events** | `lib/ut_common.py` + `lib/parity.py` + `scripts/session_start.py` + `scripts/ui_transcript_sync.py` | Reports live tmux pane & UltraTerm terminal UUID (`utp list`), injects fresh USAP route availability and delegation nudges on `PreInvocation`, and surfaces metadata-only USAP `complete`, `stall`, and `route_hop` pointers without injecting worker text. |
| **Verify-after-edit** | `scripts/verify_after_edit.py` | Runs `.steak-pi/config.json` `verify.command` after `write_file`/`edit_file` with debouncing, `failLimit` (then a 5-minute pause), and process-group reaping. Failures are shown to the agent on its next model call. Runs only in repos you trust (`STEAK_ANTIGRAVITY_ALLOW_VERIFY=1` or `~/.steak-antigravity/trusted-verify-repos.json`). |
| **Owned-paths & write-requires-read guards** | `scripts/owned_paths_guard.py` + `scripts/write_requires_read.py` | Enforces `STEAK_ANTIGRAVITY_OWNED_PATHS` on scoped worker writes and blocks overwriting an existing file that has not been read in the current conversation (`STEAK_ANTIGRAVITY_WRITE_GUARD=off` opts out). |
| **Finish guard** | `scripts/stop_hook.py` | Checks open Steak Pi todo items and Antigravity's own `update_steps` plan before stopping (bounded to 3 nudges; respects `continuationActive` and `STEAK_ANTIGRAVITY_FINISH_GUARD=0`). |
| **Quota auto-resume** | `lib/auto_resume.py` + `scripts/auto_resume_waiter.py` | Enabled by default inside UltraTerm: on a confirmed quota-exhaustion `Stop` (`ERROR`), waits strictly past the server-reported reset time plus a conservative safety buffer (`>= 60s`, default `65s` + `0..25s` jitter) and issues one identity-bound `utp send` resume. No remote API polling or persistent daemons (one bounded single-shot waiter checking local files/PID every 30s); cancels on user interaction, `HOLD`, session exit, or opt-out (`STEAK_ANTIGRAVITY_AUTO_RESUME=0`). |
| **USAP delegation guard** | `scripts/delegation_guard.py` | Steers `invoke_subagent` to USAP when active inside UltraTerm (`STEAK_ANTIGRAVITY_ALLOW_NATIVE_SUBAGENTS=1` overrides) while leaving explicit Antigravity `/swarm` tools (`swarm`, `post_message`, `read_board`, `swarm_wait`) unblocked. |
| **Live pane subagent counts** | `lib/pane_activity.py` + `scripts/antigravity_statusline.py` + lifecycle hooks | Publishes strictly non-PII, PID-bound per-pane active subagent/swarm counts to `~/.ultraterm/antigravity/panes/<tmux-session>.json` (`0600` in `0700` dir, `O_NOFOLLOW`) using only official `statusLine` JSON and `hooks.json` lifecycle events so UltraTerm displays live subagent counts on Antigravity panes with zero binary wrapping or network calls. |
| **Quota dial snapshots (Gemini + Claude/GPT + AI credits)** | `scripts/antigravity_statusline.py` | Writes the non-PII `~/.ultraterm/antigravity/usage.json` snapshot (`0600` in `0700` dir): the Gemini five-hour/weekly windows, the separate Claude/GPT bucket as an optional `claude` block, and the remaining AI credits when reported. `--refresh` rewrites it from a bounded `agy -p /usage` (+ `/credits`) run when the interactive statusLine has not fired, so UltraTerm's dials stay current during headless/ACP use. |

## USAP Overview & Native `/swarm` Coexistence

- **Zero-conflict `/swarm` coexistence**: The `PreToolUse` delegation guard matches only `invoke_subagent` and explicitly allows Antigravity's native `/swarm` board tools (`swarm`, `post_message`, `read_board`, `swarm_wait`). Ordinary UltraTerm turns automatically delegate via USAP (`ultraterm_subagents` / `ultraterm_hub`), while explicit user `/swarm` sessions work without interference.
- **Background-by-default USAP & reactive wakeup**: Antigravity cancels any MCP tool call after about 3 minutes, so `ultraterm_subagents` defaults to `background: true` (an explicit `background: false` is respected) and `ultraterm_hub` `wait` is capped at 120s (`timeoutMs <= 120000`). The parent keeps doing parallel work while workers run, `PreInvocation` injects `complete` / `stall` / `route_hop` pointers, and when idle the parent runs `steak-antigravity usap-wait <runId> [--timeout <seconds>]` as an async shell command (`WaitMsBeforeAsync=500`). It resolves this session's `usap-events/<pid>.jsonl` through the same ancestor-PID and owner/no-symlink checks as `PreInvocation`, reports an already-finished run at once, and exits `0` on `complete` or a new `stall` (`124` on timeout, default 1800s).
- **Deterministic live Overview & metadata-only event pointers**: `lib/usap-bridge.mjs` passes Steak Pi's USAP tool schemas through (adding only the Antigravity `background` default and wait-cap guidance), formats optional run/task metadata in deterministic Overview rows when present (DAG awaiting state, route hops, worktree branch/path, and active-task stall indicators), and writes strictly metadata-only `{ kind, runIds, taskCount, doneCount, failedCount, at }` pointers to `usap-events/<pid>.jsonl` from completion subscriptions, progress updates, and `tools/call` run snapshots for `PreInvocation` delivery. Worker output is never elevated into hook system messages.

## Quota Auto-Resume

When an interactive `agy` session inside UltraTerm stops on a quota/capacity limit (`terminationReason: ERROR`), `steak-antigravity` reads the official server-reported reset time (from the error payload's ISO timestamp or `Resets in <duration>`, or from a fresh official `statusLine` snapshot in `~/.ultraterm/antigravity/usage.json` when the error confirms quota exhaustion without an inline time) and spawns one bounded, single-shot detached waiter (`scripts/auto_resume_waiter.py`).

- **Strict post-reset wait**: Never fires before `resetAt + buffer` (`buffer >= 60s`, default `65s`) plus random jitter (default `0..25s`). Never polls remote APIs, bypasses limits, rotates accounts, or installs LaunchAgents/persistent daemons (the single-shot waiter sleeps locally up to `maxWaitSeconds` checking local state/PID every 30s, then exits immediately after firing or cancelling).
- **Sanctioned delivery & local checks**: Delivers via identity-bound `utp send --id <terminalId> --expected-id <terminalId>` only for top-level interactive UltraTerm sessions (nested `agy` processes, child/swarm conversations, and non-UltraTerm runs skip cleanly). When `ANTIGRAVITY_LS_ADDRESS` (loopback only) and `ANTIGRAVITY_CSRF_TOKEN` are present in memory, also checks Antigravity CLI's built-in `conversations` skill local API (`product.v1.ConversationService/GetConversation`, with HTTP proxies and redirects disabled; optional via `STEAK_ANTIGRAVITY_AUTO_RESUME_CHECK_LS=0`). State transitions from `scheduled` to `firing` under a file lock before `utp send` runs, so a concurrent `PreInvocation` in that brief sub-second send window cannot cancel an already-dispatched send.
- **Automatic cancellation**: Cancels immediately on manual user activity (`PreInvocation`, transcript growth, or `ConversationService/GetConversation` activity), `/new` (`SessionStart` in the same pane), `USER_CANCELED`, session exit, non-quota `ERROR` stops, waits exceeding `maxWaitSeconds` (default `21600s` / 6 hours), retry cap (`maxRetries`, default `3`), or any active operator `HOLD`:
  - `STEAK_ANTIGRAVITY_HOLD=1` or `ULTRATERM_HOLD=1`
  - Latest user/transcript input starting with `HOLD`, `STOP`, or `PAUSE`
  - Hold handoff marker file at `~/.cache/agent-hold/<conversationId>/hold-handoff.md` or (when `ULTRATERM_JOB_ID` or `UT_COORDINATOR_JOB_ID` is set) `~/.cache/ut-coordinator/<jobId>/hold-handoff.md`
- **Opt-out & configuration**:
  - Disable via `STEAK_ANTIGRAVITY_AUTO_RESUME=0` or `~/.steak-antigravity/config.json`:
    ```json
    {
      "autoResume": {
        "enabled": false,
        "bufferSeconds": 65,
        "jitterMaxSeconds": 25,
        "maxWaitSeconds": 21600,
        "maxRetries": 3
      }
    }
    ```
  - Optional environment overrides: `STEAK_ANTIGRAVITY_AUTO_RESUME_BUFFER_SEC` (min `60`), `STEAK_ANTIGRAVITY_AUTO_RESUME_JITTER_SEC`, `STEAK_ANTIGRAVITY_AUTO_RESUME_MAX_WAIT_SEC`, `STEAK_ANTIGRAVITY_AUTO_RESUME_MAX_RETRIES`, `STEAK_ANTIGRAVITY_AUTO_RESUME_PROMPT`, `STEAK_ANTIGRAVITY_AUTO_RESUME_CHECK_LS=0`.
  - Inspect or cancel pending timers: `steak-antigravity doctor` or `steak-antigravity auto-resume [status|cancel]`.

## Install

**macOS / Linux:**

```sh
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh
```

**Windows (PowerShell):**

```powershell
irm https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.ps1 | iex
```

The installer downloads `steak-antigravity.tar.gz` and `SHA256SUMS`, verifies SHA-256 fail-closed before touching disk, swaps atomically into `~/.local/share/steak-antigravity` (`%LOCALAPPDATA%\steak-antigravity` on Windows), installs the `steak-antigravity` CLI into `~/.local/bin`, and runs `steak-antigravity install` to register hooks, skills, and MCP with Antigravity CLI. Re-running upgrades atomically.

### Installer Options & Checksum Verification

Pass flags with `sh -s -- ...` (or environment variables `STEAK_ANTIGRAVITY_VERSION`, `STEAK_ANTIGRAVITY_HOME`, `STEAK_ANTIGRAVITY_BIN_DIR`):

```sh
# Pin a version, preview without touching disk, or skip Antigravity wiring
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh -s -- --version v0.4.0 --dry-run
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh -s -- --no-wire --dir ~/.local/share/steak-antigravity --bin-dir ~/.local/bin

# Verify release assets manually before running
curl -fsSLO https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh
curl -fsSLO https://github.com/michael-berardi/steak-antigravity/releases/latest/download/SHA256SUMS
grep '  install\.sh$' SHA256SUMS | shasum -a 256 -c -
sh install.sh
```

### Uninstall

```sh
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh -s -- --uninstall
```

```powershell
$env:STEAK_ANTIGRAVITY_UNINSTALL = '1'; irm https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.ps1 | iex; Remove-Item Env:STEAK_ANTIGRAVITY_UNINSTALL
```

### Local Clone / Direct Plugin Install

```sh
git clone https://github.com/michael-berardi/steak-antigravity.git
cd steak-antigravity
python3 -I -B ./bin/steak-antigravity install
steak-antigravity doctor
```

Or install directly via Antigravity CLI:

```sh
agy plugin install /path/to/steak-antigravity
```

If Steak Antigravity improved your `agy` workflow, starring the repo helps other Antigravity CLI users find it. Rough edges → [open an issue](https://github.com/michael-berardi/steak-antigravity/issues).

## Provider Neutrality

`steak-antigravity` carries no built-in model IDs, provider preferences, fallback chains,
paid-route grants, or operator/client names. All model routing lives exclusively
in the operator's own `~/.config/ultraterm/routing.json`. A dedicated unit test
(`test/steak-antigravity.test.mjs`) enforces this invariant.

## Updates

When a newer release is out, the agy status line shows a one-line notice and
`steak-antigravity update` installs it (checksum-verified, with rollback).
Automatic updates stay off until you run `steak-antigravity update --auto on`.
See [docs/updates.md](docs/updates.md).

## Privacy

No telemetry, analytics, crash reports or install IDs.
The plugin's only internet request of its own is one anonymous daily check of its public GitHub release record (no IDs, versions or usage data); turn it off with `STEAK_ANTIGRAVITY_NO_UPDATE_CHECK=1`.
USAP model traffic goes only to the provider you configured; quota auto-resume makes one loopback-only local check.
Local state is small, owner-only (`0600`/`0700`) and bounded; idle hook state is swept within 7 days.
Every local write, its retention bound and how to delete it: [PRIVACY.md](PRIVACY.md).

## Testing

```sh
npm test
./scripts/build-release.sh
./scripts/test-install.sh
```

---

**Works well with** [Steak Pi](https://github.com/michael-berardi/steak-pi) (Pi subagents & plans) · [USAP](https://github.com/michael-berardi/ultraterm-subagent-protocol) (delegation skill) · [UTP](https://github.com/michael-berardi/ultraterm-protocol) (terminal IPC) · [All projects →](https://github.com/michael-berardi)

Part of [Pareto Cybernetics](https://paretocybernetics.com/projects/steak-antigravity/): free, private, open-source tools for working with AI agents.
