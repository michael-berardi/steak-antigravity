---
name: steak-antigravity
description: >-
  How Antigravity CLI (agy) cooperates with UltraTerm, Steak Pi, Steak DSH,
  and Claude Code — pane identity, shared operator rules, shared skills, Retex
  recall, ut-todo progress, UTP inbox messages and receipts, USAP delegation,
  verify-after-edit, owned paths, write-requires-read, work rules, UltraTerm memory,
  delegation nudge, finish guard, and UI Mode transcript sync.
---

# Steak Antigravity workflow

`steak-antigravity` gives Antigravity CLI (`agy`) the same UltraTerm operating surface
that Pi, Steak Pi, Steak DSH, and Claude Code share, using Antigravity's native
plugin mechanisms (`plugin.json`, `mcp_config.json`, `hooks.json`, `rules/`,
and `skills/`).

## Capabilities

- **USAP delegation & native `/swarm` coexistence (`mcp_config.json`, `hooks.json`)**:
  Hosts Steak Pi's `ultraterm-subagents` extension via stdio MCP (`ultraterm_subagents`,
  `ultraterm_hub`), honoring `~/.config/ultraterm/routing.json` and active Pi/Steak Pi
  runtimes. Renders an enriched deterministic live Overview card when optional run/task
  metadata is present (DAG dependencies, route-fallback hops, isolated worktree
  branch/path, and active-task stall indicators) and delivers metadata-only `complete` /
  `stall` / `route_hop` pointers on `PreInvocation` from completion subscriptions,
  progress updates, and `tools/call` run snapshots. `delegation_guard.py` steers
  `invoke_subagent` to USAP inside UltraTerm while leaving explicit Antigravity `/swarm`
  tools (`swarm`, `post_message`, `read_board`, `swarm_wait`) completely unblocked.
- **Background-by-default USAP & reactive wakeup**: `ultraterm_subagents` defaults to
  `background: true` (explicit `background: false` is respected) so no USAP call hits
  Antigravity's ~3-minute MCP tool timeout and you can keep doing parallel work while
  workers run; `ultraterm_hub wait` is capped at 120s. `PreInvocation` surfaces
  `complete` / `stall` / `route_hop` pointers on your next step. When idle, run
  `steak-antigravity usap-wait <runId>` as an async shell command
  (`WaitMsBeforeAsync=500`): it exits `0` with `USAP complete: <runId> (...)` or
  `USAP stall: <runId> (...)` (a run that already finished is reported at once) and
  `124` on `--timeout` (default 1800s). Then inspect with `ultraterm_hub status`.
  The full contract is the `ultraterm-subagent-protocol` skill shipped with this plugin.
- **Delegation nudge & route notice (`PostToolUse` / `PreInvocation`)**: after 40 tool calls in
  a row without a USAP dispatch (`ultraterm_subagents` / `ultraterm_hub` via `call_mcp_tool`, or
  native swarm use), one `[USAP]` reminder arrives on your next step and re-arms after another
  40 (`STEAK_ANTIGRAVITY_DELEGATION_NUDGE=off`). A fresh (under 15 minutes), changed route
  availability notice from the USAP bridge is injected the same way.
- **Work rules & UltraTerm memory (`SessionStart`)**: Steak Pi's work rules and file rule
  (`STEAK_ANTIGRAVITY_WORK_RULES=off|..._TEXT|..._BRIEF=1`, or the `STEAK_PI_` names), plus the
  `retex memory context` pack in `<ultraterm-memory>` with the propose-a-lesson rule when the
  UltraTerm memory vault and `retex` exist (`STEAK_ANTIGRAVITY_MEMORY=off`).
- **Write-requires-read (`PreToolUse` hook)**: refuses `write_file` / `write_to_file` over an
  existing file not read, written or edited in this conversation (`read_file`, `view_file`, or a
  successful `cat`/`head`/`tail`/... shell command count as reads); new files are always allowed
  (`STEAK_ANTIGRAVITY_WRITE_GUARD=off` or `STEAK_PI_WRITE_GUARD=off`).
- **UTP & pane identity (`ut-identity`, `utp`)**: Resolves this pane's live
  tmux session and terminal UUID (`utp list`), checks inbox receipts, and sends
  verified peer messages (`utp message --to N --expected-id UUID "..."`).
- **Todo & finish guard (`ut-todo`, `Stop` hook)**: Tracks multi-step phases in
  Steak Pi's todo store and blocks premature stops while solvable items remain
  open, in that store or in your own latest `update_steps` plan. Mark steps
  `done` as you finish them.
- **Quota auto-resume (`Stop` hook + single-shot waiter)**: Enabled by default
  inside UltraTerm. On a confirmed quota-exhaustion `ERROR` stop, waits strictly
  past the official server-reported reset time plus a `>= 60s` safety buffer
  (default `65s` + `0..25s` jitter) before issuing one identity-bound `utp send`
  resume. Automatically cancels on user interaction, `/new`, `USER_CANCELED`,
  session exit, non-quota errors, or operator `HOLD`. Opt out with
  `STEAK_ANTIGRAVITY_AUTO_RESUME=0` or `~/.steak-antigravity/config.json`.
- **Verify-after-edit (`PostToolUse` hook)**: Runs `.steak-pi/config.json`
  `verify.command` after `write_file` / `edit_file` in trusted repos, debounced
  with bounded output and clean process-group reaping. A failure is shown to you
  as a system message on your next step; fix it before moving on.
- **Owned-paths guard (`PreToolUse` hook)**: When `STEAK_ANTIGRAVITY_OWNED_PATHS` is
  set (colon-separated paths), blocks edits outside the declared scope.
- **UI Mode transcript publisher (`ultraterm.transcript/1`)**: Incrementally
  translates Antigravity's `transcript.jsonl` into `ULTRATERM_UI_TRANSCRIPT_FILE`
  so UltraTerm UI Mode renders live conversation, tool calls, and turn endings.
- **Shared rules & skills**: Injects `~/.pi/agent/AGENTS.md` on `SessionStart` (up to
  96 KB, cut on a UTF-8 boundary with a visible `rules truncated` line naming the file)
  and pairs with `~/.gemini/config/skills.json` pointing to `~/.config/agents/skills`.

## Commands

```sh
steak-antigravity doctor       # Verify plugin, USAP runtime, UTP, Retex, skills, UI Mode, auto-resume
steak-antigravity auto-resume  # Show or cancel pending post-reset quota auto-resume timers
steak-antigravity usap-wait <runId> [--timeout 1800]  # Async wakeup when a background USAP run completes or stalls
steak-antigravity install      # Register steak-antigravity and shared skills in ~/.gemini/config
steak-antigravity status       # Show current pane identity, active runtimes, and wiring
ut-identity            # Print live UltraTerm tmux/terminal identity
ut-todo view           # Inspect active todo plan
utp list               # List UltraTerm terminals and their UUIDs
```
