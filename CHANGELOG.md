# Changelog

## 0.6.7 - 2027-01-02

### Changed
- Rebuilt native release binaries on Clack 0.12.0.

## 0.6.6 - 2027-01-02

### Changed
- Rebuilt native release binaries on Clack 0.11.0.

## 0.6.5 - 2027-01-01

### Changed
- Rebuilt native release binaries on Clack 0.10.13 (fixing borrowed-view use-after-free in `splitn`/`rsplitn` and view-returning calls).

## 0.6.4 - 2026-12-29

### Changed
- Rebuilt native release binaries on Clack 0.10.12.

## 0.6.3 - 2026-12-29

### Fixed
- Replace closure-inlined test helpers with concrete `HarnessEnv` / `pre_invocation_messages_core` so `--strict` release builds verify cleanly with zero unproved obligations.

## 0.6.2 - 2026-12-29

### Fixed
- **Harness detection precedence (`src/parity.cl`)**: explicit `ULTRATERM_HARNESS` (including `gauss`) now takes precedence over ambient Antigravity/AGY environment markers when determining active harness identity, preventing misidentification inside Gauss sessions.
- Rebuilt with Clack 0.10.11.

## 0.6.1 - 2026-12-28

### Changed
- Rebuilt with Clack 0.10.10. Commands, hooks and the MCP server work as before.
- The macOS programs are signed with a Developer ID.

## 0.6.0 - 2026-12-26

### Changed
- Rewritten in Clack: one native program replaces the Python scripts and the Node USAP bridge. Python, Node and Steak Pi are no longer needed to run the plugin.
- Hooks and the MCP server start `steak-antigravity` by name, so its folder must be on `PATH`.
- Releases ship one archive per platform (macOS and Linux, arm64 and x86_64).
- USAP workers are command-line programs named by `<cli>/<model>` routes; other programs are added under `workerCommands` in `routing.json`.

### Removed
- USAP: fallback to the next route after a failed worker, worktrees, stall and route-hop events, route-availability notices and stale-bridge warnings.
- The Windows installer.
- Updates through npm or Homebrew, and the automatic-update log.

## 0.5.12 - 2026-12-25

### Changed
- SessionStart operator rules now prefer `~/.config/gauss/AGENTS.md` over `~/.pi/agent/AGENTS.md` when present.

## 0.5.10 - 2026-12-24

### Fixed
- Closing the USAP MCP server (end of input, SIGTERM, SIGINT, SIGHUP) now stops the workers before the bridge exits (bounded, about 5 seconds). Before, they kept running and editing.
- A refused or failed dispatch is returned as a tool error (`isError: true`), and `background: false` no longer reports a refused dispatch as a run in the background.
- A worker with no named model follows `claude-code/…` steps of the operator's chain, using Steak Pi's own Claude Code provider. Needs a Steak Pi whose workers can run such a route; otherwise the steps are skipped and the bridge logs why.

## 0.5.9 - 2026-12-11

### Added
- Track the Gemini subscription's separate Claude/GPT quota bucket: `scripts/antigravity_statusline.py` now writes an optional `claude` block (`fiveHour` / `sevenDay` from the `3p-5h` / `3p-weekly` buckets) next to the Gemini windows, plus an optional `credits` number (remaining AI credits when `agy -p /credits` reports them). `schemaVersion` stays 1: both keys are additive, so an older reader keeps working.
- Add `antigravity_statusline.py --refresh`: a bounded, non-interactive `agy -p /usage --output-format json` (+ `/credits`) run that rewrites the same snapshot when the interactive statusLine has not run (headless/ACP use). It spends no quota, has no other network use, writes nothing on failure, and exits non-zero then. UltraTerm runs it when its local snapshot is stale.

### Changed
- The snapshot is still written when only the Claude/GPT bucket is known (the Gemini windows stay `null`).

## 0.5.8 - 2026-12-08

### Changed
- Tighten `rules/AGENTS.md` (~52% smaller per-turn operating contract) while preserving every USAP, `/swarm`, UTP, verification, finish-guard, auto-resume, UI-mode, and write-guard rule.

## 0.5.7 - 2026-12-03

### Fixed
- Materialize the USAP host Pi session file (`~/.pi/agent/sessions/...`), session map (`usap/<session>.json`), and parent-PID map (`usap/by-pid/<pid>.json`) lazily in `lib/usap-bridge.mjs` — only on the first `ultraterm_subagents` dispatch or state-mutating `ultraterm_hub` action (`resume`, `cancel`, `send`, `redirect`, `record-outcome`) — so Antigravity panes that never dispatch a subagent leave no empty Pi session files behind while keeping checkpoint identity, telemetry, and resumed-session recovery intact.

## 0.5.6 - 2026-12-01

### Fixed
- Suppress the nested `steak-antigravity` USAP MCP bridge and duplicate lifecycle hooks whenever `STEAK_PI_ACP_HOST=1` is set (when `agy acp` is hosted inside Steak Pi as a model provider). Steak Pi already hosts USAP natively over its loopback `pi-tools` MCP bridge, so disabling the nested copy eliminates spurious `"Allow agy to MCP Tool ultraterm_hub?"` prompts, ensures subagents stay visible in Steak Pi's UI, and removes redundant Node/hook startup overhead per ACP session.

## 0.5.5 - 2026-12-01

### Fixed
- Call `modelRegistry.refresh()` during USAP bridge startup (non-fatal on error) so dynamic-catalog extensions such as Steak Pi's `agy` provider populate their authenticated models before the first `ultraterm_subagents` dispatch.

## 0.5.4 - 2026-12-01

### Added
- Load Steak Pi's `extensions/agy/index.ts` alongside `extensions/ultraterm-subagents.ts` in the USAP bridge when present so Antigravity panes can dispatch `agy/<model>` and `harness: "agy"` USAP subagents directly through Steak Pi's ACP bridge.
- Document `agy/<model>` / `harness: "agy"` USAP dispatch and `requireImages: true` visual-review routing in `skills/ultraterm-subagent-protocol/SKILL.md`.

## 0.5.3 - 2026-11-30

- **Steak Pi session parity hooks (`lib/parity.py`, `scripts/session_start.py`, `scripts/ui_transcript_sync.py`, `scripts/write_requires_read.py`, `hooks.json`):**
  - Inject the UltraTerm memory pack (`retex memory context`, 4 s timeout, 8000 budget, with the propose-a-lesson rule) and Steak Pi work/file rules at `SessionStart` (env opt-outs under `STEAK_ANTIGRAVITY_*` and `STEAK_PI_*`).
  - Raise the `SessionStart` shared-rules cap from 48 KB characters to 96 KB on a UTF-8 byte boundary with a visible truncation notice and stderr warning.
  - Add `write-requires-read` (`PreToolUse` on write/edit tools + `PostToolUse` read tracking in bounded 7-day-swept per-conversation state) so overwriting an existing unread file is refused with a named reason.
  - Add the delegation nudge on `PreInvocation` after 40 consecutive non-USAP tool calls (reset on USAP or `/swarm` use) and inject the fresh, changed USAP route-availability line from `<data>/usap-route-notice/<pid>.json`.
  - Ship `skills/ultraterm-subagent-protocol/SKILL.md` adapted for Antigravity's MCP surface and 3-minute tool deadline.
- **USAP bridge hardening & runtime alignment (`lib/usap-bridge.mjs`, `lib/ut_common.py`, `scripts/usap_mcp.py`, `bin/steak-antigravity`):**
  - Enforce a hard ~150 s deadline on every `tools/call` (covering cold start) so calls never hit Antigravity's 3-minute MCP cancellation; clamp `ultraterm_hub` `wait` to remaining budget; honor explicit `background: false` as a bounded foreground wait that returns the live `runId` without cancelling the wave; consume late results/rejections cleanly while preserving event pointers.
  - Validate `ultraterm_subagents` and `ultraterm_hub` arguments against their published tool schemas before execution, turning malformed calls into named corrective errors (`MissingTasks`, `MissingRunId`, `InvalidHubAction`, `UnknownArgument`) with valid actions read at runtime.
  - Resolve the Pi SDK and Steak Pi package from the managed `~/.ultraterm/bin/steak-pi` launcher (validated inside `~/.ultraterm/runtime`, owned, no symlinks) with fallback to `active-pi.json` and `STEAK_ANTIGRAVITY_PI_SDK` override; surface `PiRuntimeMismatch` in `doctor`.
  - Detect stale long-lived bridges (`usap-bridges/<pid>.json`, mtime-cached `plugin.json` check) in `doctor` (`StaleBridge`) and append a one-line notice on tool results after an upgrade without restarting anything automatically.
  - Publish Steak Pi's `USAP route availability` line from the hosted extension's `before_agent_start` hook to `usap-route-notice/<parentPid>.json` (atomic `0600`/`0700`, 2 KB cap, refreshed at start, after USAP calls, and every 5 minutes, removed on exit).
- **Update check cache (`lib/update_check.py`):**
  - Refresh the daily cache early (once per installed version) when cached `latest` lags behind the installed version, record the installed version after a successful update, and report `latest: max(cached, installed)` plus `checkedAt` and `stale` in `doctor`.
- Document all new local state files (`parity/`, `usap-route-notice/`, `usap-bridges/`) in `PRIVACY.md` and add comprehensive unit/stdio/installer test coverage (`test/test_parity.py`, `test/usap-bridge-deadline.test.mjs`, `test/test_bridge_runtime.py`, `test/test_update_check.py`).

## 0.5.2 - 2026-11-30

- Run USAP subagents in the background by default in Antigravity (`lib/usap-bridge.mjs`):
  - Antigravity hard-cancels MCP tool calls after ~3 minutes, which aborted foreground USAP waves mid-flight and blocked the parent. `applyAntigravityDefaults()` now defaults `ultraterm_subagents` to `background: true` on `tools/call` (explicit `background: false`/`true` is respected) and clamps `ultraterm_hub` `wait` `timeoutMs` to `MAX_HUB_WAIT_MS` (120 s, also the default).
  - `adaptToolForAntigravity()` advertises `background.default: true` in the `tools/list` schema and adds concise guidance: keep doing parallel work, rely on `PreInvocation` `complete`/`stall`/`route_hop` pointers, and when idle run `steak-antigravity usap-wait <runId>` as an async shell command (`WaitMsBeforeAsync=500`); the hub description documents the 120 s wait cap and prefers non-blocking `status`.
  - Background starts with a known safe run ID get a one-line `usap-wait <runId>` reminder.
- Add `steak-antigravity usap-wait <runId> [--timeout <seconds>] [--events-file <path>]` (`scripts/usap_wait.py`): resolves the session's `usap-events/<pid>.jsonl` via the `PreInvocation` ancestor-PID walk with owner, private-directory and no-symlink checks (`O_NOFOLLOW`), scans existing lines first so an already-completed run returns at once, then polls every 0.5 s. Exits `0` with `USAP complete: <runId> (...)` or on a new `USAP stall: <runId> (...)`, `124` on timeout (default 1800 s), and `2` on an invalid run ID or unsafe/unknown events file. Prints only run IDs and counts, never worker output.
- Document background-by-default USAP, parallel parent work, `PreInvocation` pointers and `usap-wait` in `rules/AGENTS.md`, the skill, and the README.
- Add tests for the defaults, the hub wait clamp, the schema/description adapter, the reminder, the stdio bridge (`test/steak-antigravity.test.mjs`) and the waiter (`test/test_usap_wait.py`).

## 0.5.1 - 2026-11-30

- Fix per-pane Antigravity subagent activity collisions after UltraTerm slot renumbering (`lib/pane_activity.py`, `scripts/antigravity_statusline.py`, `scripts/ui_transcript_sync.py`):
  - Resolve live `(pane_pid, session_name)` directly from tmux (`display-message -p "#{pane_pid}\t#{session_name}"`) instead of trusting the launch-time `ULTRATERM_TMUX_SESSION` environment variable, failing closed if tmux is unreachable or returns a non-UltraTerm session name.
  - Key private pane-activity state by owning PID (`pid-<pid>.json` + `pid-<pid>.lock`) with transparent one-release migration from legacy `<tmux-session>.json`, non-nested lock ordering (`pid-<pid>.lock` released before `out-<session>.lock`), and safe cleanup of prior renumbered snapshots only when owned by the same PID.
  - Reap dead-PID `.*.tmp` files immediately on write and sweep dead-PID private state/lock files at `SessionStart`.
  - Prevent child/swarm-worker hooks from rotating `ULTRATERM_UI_TRANSCRIPT_FILE` away from a `statusLine`-pinned foreground coordinator, preserving the pane's UI transcript and sidebar session title.
  - Raise `antigravity_statusline.py`'s `MAX_STDIN_BYTES` bound from 256 KiB to 4 MiB so large swarm payloads (whose `subagents[].role` carries worker briefs) are not silently dropped.

## 0.5.0 - 2026-11-26

- Add update notices and `steak-antigravity update` (update contract v1, `lib/update_check.py`, [docs/updates.md](docs/updates.md)):
  - One anonymous check per 24 h of the public GitHub latest-release record, started from the interactive agy status line or after a CLI command on a terminal, detached and low priority with a 4 s timeout. Never in `SessionStart`, print/headless runs, CI or agent workers. Opt out with `STEAK_ANTIGRAVITY_NO_UPDATE_CHECK=1` or `updates.checkAutomatically: false`.
  - Notice: one status-line line (an hour, at most once a day per version) or two stderr lines after a CLI command on a TTY. `update --skip` hides a version until a newer one.
  - `update` shows the release notes, asks on a TTY, and verifies the downloaded installer against `SHA256SUMS` before running it. `update --check` exits 0/10/1. `--auto on|off|status`: automatic updates are off by default. `--rollback` restores the kept copy. Git checkouts and npm/Homebrew installs are not overwritten.
- `install.sh` keeps exactly one `<dir>.previous` rollback copy, which the new version removes after its first run (7 days at most). `--uninstall` removes it too.
- No debris: one cache file, a temporary download folder removed on success and failure, an auto-update log under 256 KB, and `uninstall` deletes the cache, log and update settings.
- Privacy:
  - Add `PRIVACY.md`, documenting the anonymous daily update check and its opt-out, every other network flow, installer checks, and every local write with its contents, lifetime, automatic retention bound, and deletion command. The README `## Privacy` section is a few plain lines that link to it.
  - Bound previously unbounded local writes: undelivered verify failure notes, idle `verify/*.json` counters, and idle `ui-transcript-state/<session>.json` cursors (with their locks and crashed-hook temps) are swept after 7 days; live pane cursors and the session being synced are preserved.
  - Set `DO_NOT_TRACK=1`, `HOMEBREW_NO_ANALYTICS=1`, `NEXT_TELEMETRY_DISABLED=1`, and `HF_HUB_DISABLE_TELEMETRY=1` for tools invoked by both installers (restoring the caller's values in PowerShell) and request no tracking from the Pi SDK bridge.
  - Add tests: shipped source carries no telemetry/analytics packages or endpoints (PostHog, Sentry, Segment, Mixpanel, Amplitude, Datadog, Bugsnag, Google Analytics, OpenTelemetry, etc.), the README privacy section stays short while `PRIVACY.md` keeps the details, and the verify-counter, verify-note and UI-cursor sweeps.

## 0.4.1 - 2026-11-26

- Add ToS-safe per-pane live subagent activity publishing for UltraTerm (`lib/pane_activity.py`, `scripts/antigravity_statusline.py`, `scripts/session_start.py`, `scripts/ui_transcript_sync.py`, `scripts/stop_hook.py`):
  - Combines Antigravity CLI's official `statusLine` JSON (`subagents`, `task_count`, `agent_state`, foreground `conversation_id`) with official lifecycle hooks (`SessionStart`, `PreInvocation`, `PostToolUse`, `Stop`) to track live native `/swarm` workers and `invoke_subagent` children in real time — even while the coordinator is idle and `statusLine` does not re-fire.
  - Writes a strictly non-PII, PID-bound per-pane snapshot (`schemaVersion`, `source`, `pid`, `capturedAt`, `activeSubagents`, `inactiveSubagents`, `taskCount`, `agentState`) atomically (`0600` inside `0700`, `O_NOFOLLOW`, owner-verified) to `~/.ultraterm/antigravity/panes/<tmux-session>.json` only inside verified UltraTerm tmux sessions.
  - Reconciles `statusLine` and hook counts via `max` (never double-counting), decrements immediately on `Stop` or `swarm_wait`, prunes stale child leases after 10 minutes, resets on new `agy` PID or `/new` conversation switch, and persists zero PII (only 16-char SHA-256 conversation hashes in private plugin state).
  - Add comprehensive unit tests (`test/test_pane_activity.py`).

## 0.4.0 - 2026-11-26

- Add checksum-verified one-liner installers (`install.sh` for macOS/Linux POSIX `sh`, `install.ps1` for Windows PowerShell 5.1/7+):
  - Downloads `steak-antigravity.tar.gz` and `SHA256SUMS` over HTTPS (`--proto '=https' --tlsv1.2` / `--https-only`, plus `file://` for offline testing) and verifies SHA-256 fail-closed before touching disk.
  - Rejects path-traversal archive entries, symlinks, git checkouts, foreign plugin directories, and unmanaged directories; stages and swaps atomically with unpredictable temp directories into `${STEAK_ANTIGRAVITY_HOME:-$HOME/.local/share/steak-antigravity}` (or `%LOCALAPPDATA%\steak-antigravity` on Windows) with automatic rollback on swap failure or interruption.
  - Installs/updates the `steak-antigravity` CLI launcher in `${STEAK_ANTIGRAVITY_BIN_DIR:-$HOME/.local/bin}` without clobbering unrelated user files, wires Antigravity CLI (`steak-antigravity install`) unless `--no-wire`, checks Python/Node/`agy`/`PATH` prerequisites, and supports `--version`, `--dir`, `--bin-dir`, `--dry-run`, `--no-wire`, `--uninstall`, and `STEAK_ANTIGRAVITY_BASE_URL` for offline testing.
- Update `bin/steak-antigravity` to honor `STEAK_ANTIGRAVITY_BIN_DIR`, replace CLI symlinks atomically, and only remove symlinks pointing to its own installation on `uninstall`.
- Add deterministic release bundle builder (`scripts/build-release.sh`) producing `dist/steak-antigravity.tar.gz` (0 symlinks, 0 `node_modules`, includes `VERSION` + `COMMIT`), `install.sh`, `install.ps1`, and self-verified `SHA256SUMS` while refusing repo subdirectories or non-empty unrelated output folders.
- Add zero-network offline installer test suite (`scripts/test-install.sh`) covering dry-run, fresh install, idempotent upgrade, tampered/missing/malformed/short/duplicate checksum rejection, traversal/absolute/symlink/`.git` archive rejection, non-HTTPS refusal, foreign-plugin and unsafe-dir refusal, swap-failure rollback, `--no-wire`, custom dirs, clean `--uninstall`, and `install.ps1` checks (`pwsh` when available).

## 0.3.0 - 2026-11-25

- Zero-conflict native `/swarm` coexistence (`scripts/delegation_guard.py`, `rules/AGENTS.md`,
  `skills/steak-antigravity/SKILL.md`):
  - Reinforced the existing `hooks.json` `PreToolUse` `invoke_subagent` matcher with an explicit
    tool-name check inside `scripts/delegation_guard.py` that allows native Antigravity `/swarm`
    tools (`swarm`, `post_message`, `read_board`, `swarm_wait`) and safely treats non-object hook
    inputs as `{}` without crashing, while continuing to steer `invoke_subagent` to USAP inside
    UltraTerm.
- Enriched deterministic live USAP Overview (`lib/usap-bridge.mjs`):
  - Upgraded `formatRunView(run)` to gracefully render optional run/task metadata fields when
    present (`dependsOn` / `awaitingDependencies`, `routeFallbacks` / `reviewFallback`,
    `worktree` / `worktreeBranch` / `worktreePath`, `stalled` / `stalledTasks` / `lastProgressAt`
    on active tasks) while leaving compact output unchanged when absent.
- Structured metadata-only USAP event pointers (`lib/usap-bridge.mjs`,
  `scripts/ui_transcript_sync.py`):
  - Extended `usap-events/<pid>.jsonl` with strictly metadata-only
    `{ kind: "complete" | "stall" | "route_hop", runIds, taskCount, doneCount, failedCount, at }`
    records (never carrying untrusted worker output, errors, or free-form text), aligned run-ID
    validation (`^[A-Za-z0-9._:-]{1,64}$`) across writer and reader, emitted `complete` events on
    completion subscriptions and `stall` / `route_hop` events when observed on bridge progress
    updates or `tools/call` run snapshots, and formatted per-run pointers on `PreInvocation`.

## 0.2.0 - 2026-11-25

- Add ToS-safe default quota auto-resume (`lib/auto_resume.py`, `scripts/auto_resume_waiter.py`):
  - Detects official quota-exhaustion reset signals on `Stop` (`terminationReason: ERROR`) by
    parsing server-reported reset timestamps (`quota_resets` / ISO-8601) and durations
    (`Resets in XhYmZs`), falling back to a fresh official `statusLine` snapshot
    (`~/.ultraterm/antigravity/usage.json`) only when the error confirms quota exhaustion without
    an inline timestamp.
  - Strictly waits past the official reset time plus a mandatory safety buffer (`>= 60s`, default
    `65s`) and small jitter (default `0..25s`) before issuing one identity-bound UltraTerm
    `utp send --id <uuid> --expected-id <uuid>` resume — zero remote API polling, zero limit
    evasion, no persistent daemons or LaunchAgents (one bounded single-shot waiter checking local
    state/PID files every 30s).
  - Cancels automatically on user interaction (`PreInvocation`, transcript growth, or Antigravity
    CLI's built-in `conversations` skill local `ConversationService/GetConversation` API with
    proxies and redirects disabled, optional via `STEAK_ANTIGRAVITY_AUTO_RESUME_CHECK_LS=0`),
    `SessionStart` (`/new` in the same pane), `USER_CANCELED`, session exit, non-quota `ERROR`
    stops, operator `HOLD`, weekly/excessive wait caps (default `6h`), or retry cap exhaustion
    (default `3` consecutive attempts).
  - Enabled by default with explicit opt-out via `STEAK_ANTIGRAVITY_AUTO_RESUME=0` or
    `~/.steak-antigravity/config.json` (`{"autoResume": {"enabled": false}}`).
- Surface `autoResume` config, transport readiness, and pending timers in `steak-antigravity doctor`
  and add `steak-antigravity auto-resume [status|cancel [conversationId]]`.

## 0.1.5 - 2026-11-25

- Finish guard now reads Antigravity's own plan (the latest `update_steps` call in the
  conversation transcript) as well as the Steak Pi todo store, so `agy` no longer stops
  with open native steps. Checked live: the Stop hook made `agy` finish an open step.
- Verify-after-edit failures now reach the agent: `PostToolUse` output is discarded by
  `agy`, so the failure is queued and injected on the next `PreInvocation`. After
  `failLimit` consecutive failures verify pauses for 5 minutes instead of for the rest
  of the conversation.
- UI Mode: a nested `agy` started from a tool call no longer writes into the pane's
  transcript (`NestedPublisherRefused`); tool results drop Antigravity's
  `Created At:`/`Completed At:` bookkeeping lines.
- `install` writes absolute skill paths (Antigravity rejects `~`), migrates the old `~`
  entry, removes the stale `steak-agy_usap` MCP cache, refuses to overwrite a
  `plugins.json`/`skills.json` it cannot parse, and writes them atomically; `uninstall`
  removes only this checkout's entry; `doctor` reports both problems.
- USAP bridge: non-object JSON-RPC lines get `-32600` instead of crashing the server;
  a cancel that arrives before startup finishes is honoured and a cancelled request
  gets no result; no progress after the final reply; shutdown never hangs on a stuck
  start; unique temp names and sweep of leftover temp files.
- Delegation guard only steers to USAP when `node` is available too, matching the
  server's own startup checks.
- Hooks no longer crash on corrupt state files; the `UsapNoticeAncestorUnmatched`
  log line is shown only with `STEAK_ANTIGRAVITY_DEBUG=1`.

## 0.1.4 - 2026-11-25

- Add `scripts/antigravity_statusline.py`, an official Antigravity CLI `statusLine`
  snapshot writer that records non-PII Gemini 5-hour and weekly quota percentages
  and reset timestamps to `~/.ultraterm/antigravity/usage.json` (`0600`) without
  printing extra lines or touching Google credentials.
- Wire `statusLine` (`stack_with_default: true`) safely in `steak-antigravity install`
  (preserving existing permissions and third-party status lines), clean up on
  `uninstall`, and report status in `doctor`.

## 0.1.3 - 2026-11-25

- Drop inherited operator `TMUX` and `TMUX_PANE` environment variables and prepend
  `~/.ultraterm/bin` to `PATH` before launching the USAP MCP bridge in
  `scripts/usap_mcp.py`, isolating spawned subagent workers from the live terminal
  multiplexer server.
- Add regression test coverage in `test/test_hooks.py`.

## 0.1.2 - 2026-11-25

- Read MCP `serverInfo.version` dynamically from `package.json` in `lib/usap-bridge.mjs`
  and `lib/mcp-unavailable.mjs` instead of hardcoding `0.1.0`.
- Make `bin/steak-antigravity` fail closed with a named error if `package.json` version
  cannot be read, instead of silently falling back to `0.1.0`.
- Add a unit test enforcing version alignment across `package.json`, `plugin.json`,
  `CHANGELOG.md`, and both MCP server modules.

## 0.1.1 - 2026-11-25

- Align `plugin.json` and `package.json` versions (`0.1.1`).

## 0.1.0 - 2026-11-24

- Initial release of `steak-antigravity`, native Antigravity CLI (`agy`) plugin for
  UltraTerm and Steak Pi parity.
- Added provider-neutral USAP stdio MCP bridge (`ultraterm_subagents`,
  `ultraterm_hub`) hosting Steak Pi's USAP extension via headless Pi SDK.
- Added `ultraterm.transcript/1` UI Mode transcript publisher translating
  Antigravity `transcript.jsonl` into append-only Pi session rows with atomic
  rotation on conversation switch.
- Added `SessionStart` shared `~/.pi/agent/AGENTS.md` and pane identity hook,
  `PostToolUse` `.steak-pi/config.json` verify-after-edit hook, `PreToolUse`
  owned-paths and USAP delegation guards, and `Stop` finish guard.
- Added `steak-antigravity` CLI (`doctor`, `install`, `uninstall`, `status`, `identity`)
  and full Node + Python test suites including provider-neutrality enforcement.
