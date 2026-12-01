"""Steak Pi session parity for Steak Antigravity hooks (Python stdlib only, provider-neutral).

Gives an Antigravity session what a Steak Pi session receives, through Antigravity's hook surface:

- UltraTerm memory pack at SessionStart: the same `retex memory context` call UltraTerm's Pi
  memory extension makes, wrapped the same way, with the propose-a-lesson rule.
- Work rules and the write-requires-read file rule at SessionStart.
- Delegation nudge: after many tool calls in a row without a USAP dispatch, one reminder on the
  next PreInvocation.
- Route availability notice written by the USAP bridge, injected on PreInvocation when fresh and
  changed.
- Write-requires-read: PostToolUse records files the agent read, wrote or edited; a PreToolUse
  guard refuses to overwrite an existing file that was not read in this conversation.

Everything fails open: a missing helper, unreadable state or slow subprocess never blocks the agent,
and every failure names its cause on stderr. Per-conversation state is one small owner-only JSON
file under `<plugin data>/parity/`, swept after 7 idle days.
"""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
from collections.abc import Callable, Iterable, Mapping
from pathlib import Path

import ut_common

PREFIX = "[steak-antigravity]"
_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_O_NONBLOCK = getattr(os, "O_NONBLOCK", 0)
_FALSY = re.compile(r"^(?:0|off|false|no)$", re.I)
_TRUTHY = re.compile(r"^(?:1|true|on|yes)$", re.I)


def warn(message: str) -> None:
    try:
        sys.stderr.write(f"{PREFIX} {message}\n")
    except (OSError, ValueError):
        pass


def env_value(env: Mapping[str, str], name: str) -> str:
    """`STEAK_ANTIGRAVITY_<name>` wins when set; otherwise Steak Pi's `STEAK_PI_<name>` applies."""
    own = env.get(f"STEAK_ANTIGRAVITY_{name}")
    if isinstance(own, str) and own.strip():
        return own
    other = env.get(f"STEAK_PI_{name}")
    return other if isinstance(other, str) else ""


def switched_off(env: Mapping[str, str], name: str) -> bool:
    return bool(_FALSY.match(env_value(env, name).strip()))


# ---------------------------------------------------------------------------------------------
# Work rules (Steak Pi extensions/work-rules.ts) and the file rule (extensions/write-requires-read.ts)
# ---------------------------------------------------------------------------------------------

BRIEF_RULE = (
    "- Keep your reasoning short: pick the next step and take it. Do not restate the task, and do not "
    "narrate between tool calls."
)
WORK_RULES = "\n".join(
    [
        "Work rules:",
        "- Be economical with steps. Send independent tool calls together in one step (several reads, or "
        "several checks, at once) instead of one per step.",
        "- Gather context once. Do not re-read a file you just read or wrote, and do not list a directory twice.",
        "- For large files and logs, search or compute with a command instead of reading the whole file.",
        "- After a change, check it once: run the project's tests or check script when one exists, otherwise run "
        "the changed code. If it fails, fix it and run again. Report failures as failures.",
        "- A request with several parts is done only when every part is done. Change only what was asked.",
        "- Final reply: a few short lines saying what changed and how you checked it.",
    ]
)
FILE_RULE = (
    "Files: a failed command is not proof a file is missing. Use read_file or `test -e` to check, and never "
    "replace a file you have not read. To add to a file, append (`>>`) or use an edit tool."
)
MAX_CUSTOM_RULES_CHARS = 16_000


def work_rules_text(env: Mapping[str, str] = os.environ) -> str:
    """Same switches as Steak Pi: `..._WORK_RULES=off` drops the rules, `..._WORK_RULES_TEXT` replaces
    them, `..._WORK_RULES_BRIEF=1` adds the short-reasoning line (Antigravity has no light shape, so the
    brief line is only on when asked for)."""
    if switched_off(env, "WORK_RULES"):
        return ""
    custom = env_value(env, "WORK_RULES_TEXT").strip()
    if custom:
        return custom[:MAX_CUSTOM_RULES_CHARS]
    if _TRUTHY.match(env_value(env, "WORK_RULES_BRIEF").strip()):
        head, *rest = WORK_RULES.split("\n")
        return "\n".join([head, BRIEF_RULE, *rest])
    return WORK_RULES


def write_guard_enabled(env: Mapping[str, str] = os.environ) -> bool:
    return not switched_off(env, "WRITE_GUARD")


def delegation_nudge_enabled(env: Mapping[str, str] = os.environ) -> bool:
    return not switched_off(env, "DELEGATION_NUDGE")


def session_rules_message(env: Mapping[str, str] = os.environ) -> str:
    parts = []
    rules = work_rules_text(env)
    if rules:
        parts.append(rules)
    if write_guard_enabled(env):
        parts.append(FILE_RULE)
    return "\n\n".join(parts)


# ---------------------------------------------------------------------------------------------
# UltraTerm memory (UltraTerm's extensions/ultraterm-memory.ts)
# ---------------------------------------------------------------------------------------------

MEMORY_HEADING = "UltraTerm memory"
MEMORY_HARNESS = "antigravity"
MEMORY_DEFAULT_BUDGET = 6000
MEMORY_MAX_BUDGET = 8000
MEMORY_TIMEOUT_SECONDS = 4.0
MEMORY_MAX_OUTPUT_BYTES = 64 * 1024
MEMORY_SETTINGS_MAX_BYTES = 65_536
MEMORY_MAX_MESSAGE_CHARS = 12_000


def memory_vault(home: Path) -> Path:
    return home / ".ultraterm/memory"


def memory_settings(home: Path, env: Mapping[str, str] = os.environ) -> dict | None:
    """`~/.config/ultraterm/memory.json` (or ULTRATERM_MEMORY_CONFIG); None when `"enabled": false`."""
    raw_path = (env.get("ULTRATERM_MEMORY_CONFIG") or "").strip()
    path = Path(raw_path).expanduser() if raw_path else home / ".config/ultraterm/memory.json"
    value: object = {}
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK)
        st = os.fstat(fd)
        if (
            not stat.S_ISREG(st.st_mode)
            or st.st_size > MEMORY_SETTINGS_MAX_BYTES
            or st.st_mode & 0o022
            or st.st_uid != os.getuid()
        ):
            raise ValueError("not a private regular file of at most 64 KiB")
        chunks = []
        size = 0
        while size <= MEMORY_SETTINGS_MAX_BYTES:
            chunk = os.read(fd, MEMORY_SETTINGS_MAX_BYTES + 1 - size)
            if not chunk:
                break
            chunks.append(chunk)
            size += len(chunk)
        if size > MEMORY_SETTINGS_MAX_BYTES:
            raise ValueError("larger than 64 KiB")
        value = json.loads(b"".join(chunks).decode("utf-8"))
    except FileNotFoundError:
        value = {}
    except (OSError, ValueError, UnicodeDecodeError) as exc:
        warn(f"UltraTerm memory settings {path} ignored ({exc}); using defaults")
        value = {}
    finally:
        if fd >= 0:
            os.close(fd)
    settings = value if isinstance(value, dict) else {}
    return None if settings.get("enabled") is False else settings


def _canonical(path: str) -> str:
    """Resolve existing ancestors too: the vault need not exist yet. A dangling link, loop or
    unreadable ancestor raises (and then is not evidence of separation)."""
    try:
        os.stat(path)
        return os.path.realpath(path)
    except FileNotFoundError:
        try:
            os.lstat(path)
        except FileNotFoundError:
            pass
        else:
            raise ValueError(f"dangling link {path}")
        parent = os.path.dirname(path)
        if parent == path:
            raise
        return os.path.join(_canonical(parent), os.path.basename(path))


def generic_vault_separated(home: Path) -> bool:
    try:
        generic = _canonical(str(memory_vault(home)))
        private = _canonical(str(home / ".ultraterm/vocabulary-memory"))
    except (OSError, ValueError):
        return False

    def contains(a: str, b: str) -> bool:
        tail = os.path.relpath(b, a)
        return tail == "." or (not os.path.isabs(tail) and tail != ".." and not tail.startswith("../"))

    return not contains(generic, private) and not contains(private, generic)


def memory_context_args(config: Mapping, cwd: str, home: Path) -> list[str]:
    requested = config.get("budget")
    budget = (
        requested
        if isinstance(requested, (int, float)) and not isinstance(requested, bool) and requested > 0
        else MEMORY_DEFAULT_BUDGET
    )
    args = [
        "memory",
        "context",
        "--budget",
        str(int(min(MEMORY_MAX_BUDGET, budget))),
        "--harness",
        MEMORY_HARNESS,
        "--heading",
        MEMORY_HEADING,
        "--vault",
        str(memory_vault(home)),
    ]
    project_raw = config.get("project")
    project = (project_raw if isinstance(project_raw, str) else os.path.basename(cwd.rstrip("/") or "/")).lower()
    if project and project != "/":
        args += ["--project", project]
    return args


def memory_propose_rule(retex: str, home: Path) -> str:
    vault = memory_vault(home)
    return (
        "When the operator corrects you or states a durable rule, propose it: "
        f"`{retex} memory propose --op add --vault {vault} --lean --json "
        '\'{"key":"global/<slug>","kind":"correction","title":"<one-line rule>","body":"<why, how to apply>",'
        '"evidence":["operator:<YYYY-MM-DD>"],"certainty":"observed"}\'` '
        "(kind: correction|gotcha|decision|procedure|preference; key scope global or project-<name>; "
        "reinforce an existing one with `--op upvote --key <key> --evidence operator:<date>`). "
        "Never promote, reject or retire without the operator's explicit instruction."
    )


def _run_bounded(argv: list[str], timeout: float, cwd: str | None) -> tuple[int | None, bytes, bytes, str]:
    """Run argv in its own process group; returns (returncode, stdout, stderr, failure cause)."""
    try:
        child = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=cwd if cwd and os.path.isdir(cwd) else None,
            start_new_session=True,
        )
    except OSError as exc:
        return None, b"", b"", f"could not start {argv[0]} ({exc.strerror or exc})"
    try:
        out, err = child.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(child.pid, signal.SIGKILL)
        with contextlib.suppress(subprocess.TimeoutExpired, OSError, ValueError):
            child.communicate(timeout=1)
        return None, b"", b"", f"timed out after {timeout:g}s"
    return child.returncode, out or b"", err or b"", ""


def memory_message(
    cwd: str,
    *,
    env: Mapping[str, str] = os.environ,
    home: Path | None = None,
    retex: str | None = None,
    timeout: float = MEMORY_TIMEOUT_SECONDS,
) -> str | None:
    """The UltraTerm memory system message, or None when memory is off, not set up, or retex is absent."""
    # Plugin-only switch: Steak Pi has no memory env switch (memory.json `"enabled": false` covers both).
    if _FALSY.match((env.get("STEAK_ANTIGRAVITY_MEMORY") or "").strip()):
        return None
    if env.get("ULTRADREAM_IN_DREAM") == "1":
        return None
    base = home or ut_common.HOME
    if retex is None:
        retex = ut_common.retex_binary(home)
    if not retex:
        return None
    config = memory_settings(base, env)
    if config is None:
        return None
    if not generic_vault_separated(base) or not (memory_vault(base) / ".retex").exists():
        return None
    code, out, err, cause = _run_bounded([retex, *memory_context_args(config, cwd, base)], timeout, cwd)
    pack = ""
    if cause:
        warn(f"UltraTerm memory unavailable (retex memory context {cause})")
    elif code != 0:
        detail = (err or out).decode("utf-8", "replace").strip()[:200] or "no output"
        warn(f"UltraTerm memory unavailable (retex memory context exited {code}: {detail})")
    elif len(out) > MEMORY_MAX_OUTPUT_BYTES:
        warn(f"UltraTerm memory unavailable (retex memory context printed {len(out)} bytes, over 64 KiB)")
    else:
        pack = out.decode("utf-8", "replace").strip()
        if len(pack) > MEMORY_MAX_BUDGET:
            warn(f"UltraTerm memory pack of {len(pack)} characters exceeds {MEMORY_MAX_BUDGET}; pack skipped")
            pack = ""
    rule = memory_propose_rule(retex, base)
    body = f"{pack}\n\n{rule}" if pack else f"## {MEMORY_HEADING}\n\n{rule}"
    return f"<ultraterm-memory>\n{body}\n</ultraterm-memory>"[:MEMORY_MAX_MESSAGE_CHARS]


# ---------------------------------------------------------------------------------------------
# Per-conversation state: <plugin data>/parity/<sha256(conversationId)[:32]>.json (+ .lock)
# ---------------------------------------------------------------------------------------------

STATE_DIRNAME = "parity"
STATE_MAX_BYTES = 1024 * 1024
STATE_MAX_AGE_SECONDS = ut_common.LOCAL_DATA_MAX_AGE_SECONDS
TEMP_MAX_AGE_SECONDS = 3600
SWEEP_MAX_ENTRIES = 4096
LOCK_TIMEOUT_SECONDS = 1.0
MAX_KNOWN_FILES = 512
MAX_PATH_CHARS = 4096
_KEY_RE = re.compile(r"^[0-9a-f]{32}$")


def conversation_key(conversation_id: object) -> str:
    if not isinstance(conversation_id, str) or not conversation_id.strip():
        return ""
    return hashlib.sha256(conversation_id.strip().encode("utf-8")).hexdigest()[:32]


def state_dir(data_dir: Path | None = None, *, create: bool) -> Path | None:
    base = (data_dir or ut_common.plugin_data_dir()) / STATE_DIRNAME
    if create:
        try:
            base.mkdir(parents=True, exist_ok=True, mode=0o700)
        except OSError as exc:
            warn(f"parity state folder {base} unavailable ({exc.strerror or exc})")
            return None
    elif not os.path.lexists(base):
        return None
    ok, reason = ut_common.verify_private_dir(base)
    if not ok:
        warn(f"parity state folder unsafe: {reason}")
        return None
    return base


def load_state(path: Path) -> dict:
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > STATE_MAX_BYTES:
            warn(f"ignored unsafe or oversized parity state {path}")
            return {}
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            parsed = json.loads(handle.read(STATE_MAX_BYTES + 1).decode("utf-8", "replace"))
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, RecursionError) as exc:
        warn(f"ignored unreadable parity state {path} ({exc})")
        return {}
    finally:
        if fd >= 0:
            os.close(fd)
    return parsed if isinstance(parsed, dict) else {}


def save_state(path: Path, state: dict) -> None:
    tmp = path.parent / f".{path.name}.{os.getpid()}.{time.time_ns()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | _O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(state, handle, separators=(",", ":"))
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


@contextlib.contextmanager
def _locked(lock_path: Path, timeout: float = LOCK_TIMEOUT_SECONDS):
    fd = os.open(lock_path, os.O_WRONLY | os.O_CREAT | _O_NOFOLLOW, 0o600)
    try:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"lock {lock_path} busy for {timeout:g}s") from None
                time.sleep(0.01)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def update_state(base: Path, key: str, mutate: Callable[[dict], bool]) -> dict | None:
    """Load, mutate under the per-conversation lock, and save when `mutate` reports a change."""
    path = base / f"{key}.json"
    try:
        with _locked(base / f"{key}.lock"):
            state = load_state(path)
            if mutate(state):
                state["updatedAt"] = int(time.time())
                save_state(path, state)
            return state
    except (OSError, TimeoutError) as exc:
        warn(f"parity state update failed for {path.name} ({exc})")
        return None


def _lock_is_free(path: Path) -> bool:
    try:
        fd = os.open(path, os.O_WRONLY | _O_NOFOLLOW)
    except OSError:
        return True
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def sweep_stale_state(data_dir: Path | None = None, now: float | None = None) -> int:
    """Drop conversation state idle for 7 days, its lock, and crashed-hook temps older than 1 hour."""
    base = state_dir(data_dir, create=False)
    if base is None:
        return 0
    ref = time.time() if now is None else now
    removed = 0
    try:
        with os.scandir(base) as entries:
            names = [entry.name for _, entry in zip(range(SWEEP_MAX_ENTRIES), entries)]
    except OSError:
        return 0
    for name in names:
        path = base / name
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            continue
        if name.startswith(".") and name.endswith(".tmp"):
            if ref - st.st_mtime >= TEMP_MAX_AGE_SECONDS:
                with contextlib.suppress(OSError):
                    os.unlink(path)
                    removed += 1
            continue
        stem, dot, suffix = name.partition(".")
        if not _KEY_RE.fullmatch(stem) or suffix not in ("json", "lock") or ref - st.st_mtime < STATE_MAX_AGE_SECONDS:
            continue
        if suffix == "json" and not _lock_is_free(base / f"{stem}.lock"):
            continue
        with contextlib.suppress(OSError):
            os.unlink(path)
            removed += 1
    return removed


# ---------------------------------------------------------------------------------------------
# Tool classification (Antigravity tool names; MCP calls carry the tool name in their args)
# ---------------------------------------------------------------------------------------------

READ_TOOLS = frozenset({"read_file", "view_file"})
OVERWRITE_TOOLS = frozenset({"write_file", "write_to_file"})
EDIT_TOOLS = frozenset({"edit_file", "replace_file_content", "multi_replace_file_content"})
SHELL_TOOLS = frozenset({"run_command"})
NATIVE_DELEGATION_TOOLS = frozenset({"swarm", "post_message", "read_board", "swarm_wait", "invoke_subagent"})
TARGET_KEYS = ("Path", "path", "file_path", "TargetFile", "AbsolutePath", "FilePath")
COMMAND_KEYS = ("CommandLine", "command", "cmd", "Command")
CWD_KEYS = ("Cwd", "cwd", "WorkingDirectory")
MCP_NAME_KEYS = ("ToolName", "toolName", "tool_name", "Tool", "tool", "Name", "name", "McpToolName")
_USAP_TOOL_RE = re.compile(r"(?:^|[^A-Za-z0-9])(?:ultraterm_subagents|ultraterm_hub)$")
_EXIT_CODE_RE = re.compile(r"exited with code (-?\d+)")


def _decode(value: object) -> object:
    """Antigravity may JSON-encode argument values; unwrap a quoted string once."""
    if isinstance(value, str) and len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def tool_call_parts(payload: object) -> tuple[str, dict]:
    if not isinstance(payload, Mapping):
        return "", {}
    call = payload.get("toolCall")
    if not isinstance(call, Mapping):
        return "", {}
    name = call.get("name")
    args = call.get("args")
    if not isinstance(args, Mapping):
        args = call.get("arguments")
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except ValueError:
            args = {}
    return (name.strip() if isinstance(name, str) else ""), (dict(args) if isinstance(args, Mapping) else {})


def is_usap_dispatch(name: str, args: Mapping) -> bool:
    """A USAP dispatch/hub call (direct or through call_mcp_tool) or native Antigravity delegation."""
    if name in NATIVE_DELEGATION_TOOLS or _USAP_TOOL_RE.search(name):
        return True
    if "mcp" not in name.lower():
        return False
    for key in MCP_NAME_KEYS:
        value = _decode(args.get(key))
        if isinstance(value, str) and len(value) <= 256 and _USAP_TOOL_RE.search(value.strip()):
            return True
    return False


def tool_failed(payload: Mapping) -> bool:
    if payload.get("error") or payload.get("isError"):
        return True
    call = payload.get("toolCall")
    if isinstance(call, Mapping) and (call.get("error") or call.get("isError")):
        return True
    if str(payload.get("status") or "").upper() == "ERROR":
        return True
    for key in ("toolOutput", "output", "result", "toolResult"):
        text = payload.get(key)
        if isinstance(text, str):
            match = _EXIT_CODE_RE.search(text[:4096])
            if match and match.group(1) != "0":
                return True
    return False


def _resolve(cwd: str, raw: str) -> str | None:
    raw = raw.strip()
    if raw.startswith("@"):
        raw = raw[1:]
    if not raw or len(raw) > MAX_PATH_CHARS or "\0" in raw:
        return None
    path = os.path.expanduser(raw)
    if not os.path.isabs(path):
        if not cwd or not os.path.isabs(cwd):
            return None
        path = os.path.join(cwd, path)
    return os.path.normpath(path)


def target_path(args: Mapping, cwd: str, *, scan_values: bool = False) -> str | None:
    for key in TARGET_KEYS:
        value = _decode(args.get(key))
        if isinstance(value, str) and value.strip():
            return _resolve(cwd, value)
    if scan_values:
        # Read tools whose path argument has an unexpected name: take the first value naming a file.
        for value in args.values():
            value = _decode(value)
            if isinstance(value, str) and ("/" in value or os.sep in value) and len(value) <= MAX_PATH_CHARS:
                resolved = _resolve(cwd, value)
                if resolved and os.path.isfile(resolved):
                    return resolved
    return None


_PRINTS_CONTENTS = re.compile(r"(?:^|[\s;&|(`])(?:cat|head|tail|nl|sed|awk|less|more|bat)(?=\s)")
_COMMAND_SPLIT = re.compile(r"[\s;&|()<>`]+")
MAX_SHOWN = 256
MAX_COMMAND_CHARS = 20_000
MAX_COMMAND_TOKENS = 512


def files_shown_by(cwd: str, command: object) -> list[str]:
    """Existing files a contents-printing shell command names (Steak Pi `filesShownBy`)."""
    if (
        not isinstance(command, str)
        or len(command) > MAX_COMMAND_CHARS
        or not cwd
        or not _PRINTS_CONTENTS.search(command)
    ):
        return []
    shown: dict[str, None] = {}
    for raw in _COMMAND_SPLIT.split(command)[:MAX_COMMAND_TOKENS]:
        if len(shown) >= MAX_SHOWN:
            break
        token = raw.strip("\"'")
        if not token or token.startswith("-") or "$" in token or len(token) > 1024:
            continue
        if "*" not in token:
            path = os.path.normpath(os.path.join(cwd, token))
            if os.path.isfile(path):
                shown[path] = None
            continue
        name = os.path.basename(token)
        folder = os.path.dirname(token)
        if "*" in folder or "**" in name:
            continue
        directory = os.path.normpath(os.path.join(cwd, folder or "."))
        pattern = re.compile("^" + "[^/]*".join(re.escape(part) for part in name.split("*")) + "$")
        try:
            entries = sorted(os.listdir(directory))
        except OSError:
            continue
        for entry in entries:
            if len(shown) >= MAX_SHOWN:
                break
            if entry.startswith(".") and not name.startswith("."):
                continue
            path = os.path.join(directory, entry)
            if pattern.match(entry) and os.path.isfile(path):
                shown[path] = None
    return list(shown)


def _realpath(path: str) -> str:
    try:
        return os.path.realpath(path)
    except (OSError, ValueError):
        return path


def _add_known(state: dict, paths: Iterable[str]) -> bool:
    known = [p for p in state.get("known", []) if isinstance(p, str)] if isinstance(state.get("known"), list) else []
    changed = False
    for path in paths:
        real = _realpath(path)
        if len(real) > MAX_PATH_CHARS:
            continue
        if known and known[-1] == real:
            continue
        if real in known:
            known.remove(real)
        known.append(real)
        changed = True
    if changed:
        state["known"] = known[-MAX_KNOWN_FILES:]
    return changed


# ---------------------------------------------------------------------------------------------
# PostToolUse: read tracking and the delegation counter (no subprocesses)
# ---------------------------------------------------------------------------------------------

DELEGATION_NUDGE_AFTER = 40
DELEGATION_NUDGE_TEXT = (
    "[USAP] You have run many tool calls in a row without subagents. If any remaining part is independent of "
    "the rest (another repo or file set, research, a review, a separate fix), dispatch it now with "
    "ultraterm_subagents in one background wave and keep integrating here. If everything left is one tightly "
    "coupled change, continue."
)


def record_post_tool(
    payload: object,
    *,
    env: Mapping[str, str] = os.environ,
    data_dir: Path | None = None,
) -> None:
    if not isinstance(payload, Mapping):
        return
    key = conversation_key(payload.get("conversationId"))
    if not key:
        return
    track_reads = write_guard_enabled(env)
    count_calls = delegation_nudge_enabled(env)
    if not track_reads and not count_calls:
        return
    name, args = tool_call_parts(payload)
    raw_cwd = payload.get("cwd")
    cwd = raw_cwd if isinstance(raw_cwd, str) else ""
    seen: list[str] = []
    if track_reads and name and not tool_failed(payload):
        if name in READ_TOOLS or name in OVERWRITE_TOOLS or name in EDIT_TOOLS:
            path = target_path(args, cwd, scan_values=name in READ_TOOLS)
            if path:
                seen.append(path)
        elif name in SHELL_TOOLS:
            command = next((_decode(args.get(k)) for k in COMMAND_KEYS if isinstance(args.get(k), str)), None)
            run_cwd = next((_decode(args.get(k)) for k in CWD_KEYS if isinstance(args.get(k), str)), None)
            base_cwd = run_cwd if isinstance(run_cwd, str) and os.path.isabs(run_cwd) else cwd
            seen.extend(files_shown_by(base_cwd, command))
    if not seen and not count_calls:
        return
    dispatch = count_calls and is_usap_dispatch(name, args)
    base = state_dir(data_dir, create=True)
    if base is None:
        return

    def mutate(state: dict) -> bool:
        changed = _add_known(state, seen) if seen else False
        if count_calls:
            if dispatch:
                state["serialCalls"] = 0
                state["nudgePending"] = False
            else:
                serial = state.get("serialCalls")
                serial = serial + 1 if isinstance(serial, int) and not isinstance(serial, bool) and serial >= 0 else 1
                if serial >= DELEGATION_NUDGE_AFTER:
                    state["nudgePending"] = True
                    serial = 0
                state["serialCalls"] = serial
            changed = True
        return changed

    update_state(base, key, mutate)


# ---------------------------------------------------------------------------------------------
# PreToolUse: write-requires-read
# ---------------------------------------------------------------------------------------------


def evaluate_write(
    payload: object,
    *,
    env: Mapping[str, str] = os.environ,
    data_dir: Path | None = None,
) -> dict:
    allow = {"decision": "allow"}
    if not write_guard_enabled(env) or not isinstance(payload, Mapping):
        return allow
    name, args = tool_call_parts(payload)
    if name not in OVERWRITE_TOOLS:
        return allow
    raw_cwd = payload.get("cwd")
    cwd = raw_cwd if isinstance(raw_cwd, str) else ""
    target = target_path(args, cwd)
    if not target:
        warn(f"write-requires-read: no resolvable target path in {name} arguments; allowed")
        return allow
    if not os.path.exists(target) or os.path.isdir(target):
        return allow
    key = conversation_key(payload.get("conversationId"))
    if not key:
        warn("write-requires-read: hook payload has no conversationId; allowed")
        return allow
    base = state_dir(data_dir, create=False)
    known = load_state(base / f"{key}.json").get("known") if base is not None else None
    if isinstance(known, list) and _realpath(target) in known:
        return allow
    return {
        "decision": "deny",
        "reason": (
            f"steak-antigravity write-requires-read: {target} already exists and has not been read in this "
            "conversation. Read it first (read_file), then use an edit tool to change it, or write it only after "
            "reading it. The operator can set STEAK_ANTIGRAVITY_WRITE_GUARD=off to disable this guard."
        ),
    }


# ---------------------------------------------------------------------------------------------
# PreInvocation: route availability notice and the delegation nudge
# ---------------------------------------------------------------------------------------------

ROUTE_NOTICE_DIRNAME = "usap-route-notice"
ROUTE_NOTICE_MAX_AGE_SECONDS = 15 * 60
ROUTE_NOTICE_MAX_BYTES = 16 * 1024
ROUTE_NOTICE_MAX_CHARS = 4096  # the bridge already bounds the text to 2 KB of UTF-8
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")


def read_route_notice(
    data_dir: Path,
    ancestors: Callable[[], Iterable[int]],
    now: float | None = None,
) -> str | None:
    """Fresh text of `usap-route-notice/<pid>.json` for the nearest ancestor PID that has one.

    `ancestors` is only called when the notice folder holds at least one PID file, so a session
    without a bridge pays one failed directory listing and no process lookups.
    """
    folder = data_dir / ROUTE_NOTICE_DIRNAME
    try:
        names = os.listdir(folder)
    except FileNotFoundError:
        return None
    except OSError as exc:
        warn(f"route notice folder {folder} unreadable ({exc.strerror or exc})")
        return None
    pids = {name[: -len(".json")] for name in names if name.endswith(".json") and name[: -len(".json")].isdigit()}
    if not pids:
        return None
    for pid in ancestors():
        if str(pid) in pids:
            return _read_route_notice_file(folder / f"{pid}.json", time.time() if now is None else now)
    return None


def _read_route_notice_file(path: Path, now: float) -> str | None:
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | _O_NOFOLLOW | _O_NONBLOCK)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            warn(f"ignored unsafe route notice file {path}")
            return None
        if st.st_size > ROUTE_NOTICE_MAX_BYTES:
            warn(f"ignored route notice file {path}: {st.st_size} bytes, over {ROUTE_NOTICE_MAX_BYTES}")
            return None
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            record = json.loads(handle.read(ROUTE_NOTICE_MAX_BYTES + 1).decode("utf-8", "replace"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError, RecursionError) as exc:
        warn(f"ignored unreadable route notice file {path} ({exc})")
        return None
    finally:
        if fd >= 0:
            os.close(fd)
    if not isinstance(record, dict):
        warn(f"ignored route notice file {path}: not a JSON object")
        return None
    at = record.get("at")
    text = record.get("text")
    if isinstance(at, bool) or not isinstance(at, (int, float)) or not isinstance(text, str):
        warn(f"ignored route notice file {path}: needs numeric `at` and string `text`")
        return None
    at_seconds = at / 1000 if at > 1e11 else float(at)
    if now - at_seconds >= ROUTE_NOTICE_MAX_AGE_SECONDS:
        return None
    clean = _CONTROL_RE.sub("", text).strip()
    return clean[:ROUTE_NOTICE_MAX_CHARS] or None


def usap_runtime_ready() -> bool:
    """Same prerequisites as the USAP MCP launcher (scripts/usap_mcp.py)."""
    return (
        shutil.which("node") is not None
        and ut_common.pi_sdk_entry() is not None
        and ut_common.steak_pi_root() is not None
    )


def _text_hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]


def pre_invocation_messages(
    conversation_id: object,
    *,
    env: Mapping[str, str] = os.environ,
    data_dir: Path | None = None,
    route_notice: Callable[[], str | None] | None = None,
    is_child_conversation: Callable[[str], bool] | None = None,
    usap_ready: Callable[[], bool] = usap_runtime_ready,
) -> list[str]:
    key = conversation_key(conversation_id)
    if not key:
        return []
    root = data_dir or ut_common.plugin_data_dir()
    notice = route_notice() if route_notice is not None else None
    nudge_on = delegation_nudge_enabled(env)
    base = state_dir(root, create=notice is not None)
    if base is None:
        return []
    peek = load_state(base / f"{key}.json")
    notice_hash = _text_hash(notice) if notice else ""
    want_notice = bool(notice) and peek.get("routeNoticeHash") != notice_hash
    want_nudge = nudge_on and peek.get("nudgePending") is True
    if not want_notice and not want_nudge:
        return []
    deliver_nudge = False
    if want_nudge:
        if is_child_conversation is not None and is_child_conversation(str(conversation_id)):
            warn("delegation nudge skipped: this is a child conversation")
        elif not usap_ready():
            warn("delegation nudge skipped: USAP runtime unavailable (node, Pi SDK or Steak Pi missing)")
        else:
            deliver_nudge = True
    messages: list[str] = []

    def mutate(state: dict) -> bool:
        changed = False
        if want_notice and state.get("routeNoticeHash") != notice_hash:
            state["routeNoticeHash"] = notice_hash
            messages.append(notice or "")
            changed = True
        if want_nudge and state.get("nudgePending") is True:
            state["nudgePending"] = False
            if deliver_nudge:
                messages.append(DELEGATION_NUDGE_TEXT)
            changed = True
        return changed

    update_state(base, key, mutate)
    return messages
