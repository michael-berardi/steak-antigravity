#!/usr/bin/env python3
"""Official Antigravity CLI statusLine snapshot writer for UltraTerm usage dials.

Reads the JSON statusLine payload that `agy` pipes to stdin and atomically writes
a non-PII quota snapshot to `~/.ultraterm/antigravity/usage.json`:

  {
    "schemaVersion": 1,
    "source": "antigravity-statusline",
    "capturedAt": <int epoch seconds>,
    "available": true,
    "fiveHour": { "usedPercent": <0..100>, "resetsAt": <int epoch seconds|null> } | null,
    "sevenDay": { "usedPercent": <0..100>, "resetsAt": <int epoch seconds|null> } | null,
    "claude": { "fiveHour": <window|null>, "sevenDay": <window|null> },   (optional)
    "credits": <number>                                                   (optional)
  }

The Gemini subscription also meters Claude/GPT models in a SEPARATE quota
bucket (`3p-5h` / `3p-weekly`), so the snapshot carries it as an optional
`claude` block next to the Gemini windows, and the optional `credits` number is
the account's remaining AI credits when `agy` reports them. Both keys are
additive: an older reader that only knows fiveHour/sevenDay keeps working.

`--refresh` rewrites the same snapshot from a bounded, non-interactive
`agy -p /usage --output-format json` (+ `/credits`) run instead of stdin. It is
for readers (UltraTerm) that need a fresh snapshot when the interactive
statusLine has not run for a while; it spends no quota and has no other
network use. On failure it writes nothing and exits non-zero.

Design & honesty rules:
- Prints nothing to stdout (so `stack_with_default: true` keeps Antigravity's
  default status bar clean) except a one-line update notice, see docs/updates.md.
- Never touches Google auth, never writes PII (email, cwd, transcript_path,
  conversation_id are discarded). Its only network use is the detached daily
  update check in lib/update_check.py.
- When `agy` has not loaded quota yet (e.g., `agent_state: "authenticating"`),
  exits 0 without overwriting an existing snapshot.
- Refuses symlinks, non-owner directories, and unsafe permissions.
"""
from __future__ import annotations

import argparse
import datetime as dt
import errno
import json
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))
import ut_common  # noqa: E402
import pane_activity  # noqa: E402
import update_check  # noqa: E402

MAX_STDIN_BYTES = 4 * 1024 * 1024
MAX_AGY_OUTPUT_BYTES = 1024 * 1024
AGY_TIMEOUT_SECONDS = 60
AGY_CREDITS_TIMEOUT_SECONDS = 30
SCHEMA_VERSION = 1
SNAPSHOT_SOURCE = "antigravity-statusline"
# Bucket ids from `agy -p /usage`: the Gemini group's own windows and the
# separate "Claude and GPT models" group (Claude Opus/Sonnet).
GEMINI_FIVE_HOUR_BUCKET = "gemini-5h"
GEMINI_WEEKLY_BUCKET = "gemini-weekly"
CLAUDE_FIVE_HOUR_BUCKET = "3p-5h"
CLAUDE_WEEKLY_BUCKET = "3p-weekly"
_KNOWN_BUCKETS = (
    GEMINI_FIVE_HOUR_BUCKET,
    GEMINI_WEEKLY_BUCKET,
    CLAUDE_FIVE_HOUR_BUCKET,
    CLAUDE_WEEKLY_BUCKET,
)
_FRAC_RE = re.compile(r"\.(\d+)")


def _parse_iso_epoch_seconds(raw: object) -> int | None:
    if not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text:
        return None
    try:
        def _norm_frac(match: re.Match[str]) -> str:
            return "." + (match.group(1) + "000000")[:6]

        iso = _FRAC_RE.sub(_norm_frac, text, count=1).replace("Z", "+00:00")
        sec = int(dt.datetime.fromisoformat(iso).timestamp())
        return sec if sec > 0 else None
    except (ValueError, OverflowError, OSError):
        return None


def _extract_window(bucket: object) -> dict | None:
    if not isinstance(bucket, dict):
        return None
    rem = bucket.get("remaining_fraction")
    if isinstance(rem, bool) or not isinstance(rem, (int, float)):
        return None
    rem_f = float(rem)
    if not math.isfinite(rem_f):
        return None
    rem_clamped = min(1.0, max(0.0, rem_f))
    used_percent = round((1.0 - rem_clamped) * 100.0, 4)
    resets_at = _parse_iso_epoch_seconds(bucket.get("reset_time"))
    return {
        "usedPercent": used_percent,
        "resetsAt": resets_at,
    }


def _extract_claude(quota: dict) -> dict | None:
    """The separate Claude/GPT bucket as {fiveHour, sevenDay}, or None when absent."""
    five_hour = _extract_window(quota.get(CLAUDE_FIVE_HOUR_BUCKET))
    seven_day = _extract_window(quota.get(CLAUDE_WEEKLY_BUCKET))
    if five_hour is None and seven_day is None:
        return None
    return {"fiveHour": five_hour, "sevenDay": seven_day}


def _extract_credits(value: object) -> int | float | None:
    """Remaining AI credits as a finite, non-negative, bounded number."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    credits = float(value)
    if not math.isfinite(credits) or credits < 0 or credits > 1_000_000_000:
        return None
    return int(credits) if credits.is_integer() else credits


def build_snapshot(
    payload: dict,
    *,
    now_seconds: int | None = None,
    credits: int | float | None = None,
) -> dict | None:
    """Build a validated non-PII usage snapshot from an `agy` statusLine payload.

    Returns None when the payload has no usable quota buckets yet (for example
    during startup authentication), so callers preserve any prior snapshot. The
    `claude` block and `credits` number are additive and only present when known.
    """
    if not isinstance(payload, dict):
        return None
    quota = payload.get("quota")
    if not isinstance(quota, dict):
        return None
    five_hour = _extract_window(quota.get(GEMINI_FIVE_HOUR_BUCKET))
    seven_day = _extract_window(quota.get(GEMINI_WEEKLY_BUCKET))
    claude = _extract_claude(quota)
    if five_hour is None and seven_day is None and claude is None:
        return None
    captured_at = int(time.time()) if now_seconds is None else int(now_seconds)
    snapshot = {
        "schemaVersion": SCHEMA_VERSION,
        "source": SNAPSHOT_SOURCE,
        "capturedAt": captured_at,
        "available": True,
        "fiveHour": five_hour,
        "sevenDay": seven_day,
    }
    if claude is not None:
        snapshot["claude"] = claude
    valid_credits = _extract_credits(credits)
    if valid_credits is not None:
        snapshot["credits"] = valid_credits
    return snapshot


def _ensure_private_dir(path: Path) -> bool:
    try:
        if path.is_symlink():
            return False
        path.mkdir(parents=True, exist_ok=True, mode=0o700)
        if path.is_symlink():
            return False
        os.chmod(path, 0o700)
    except OSError:
        return False
    ok, _ = ut_common.verify_private_dir(path)
    return ok


def write_snapshot(target: Path, snapshot: dict) -> bool:
    """Atomically write snapshot JSON with mode 0600 inside an owner-only 0700 folder."""
    if not target.is_absolute():
        return False
    if not _ensure_private_dir(target.parent):
        return False
    try:
        st = os.lstat(target)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return False
        if st.st_uid != os.getuid() or st.st_nlink != 1:
            return False
    except FileNotFoundError:
        pass
    except OSError:
        return False

    body = (json.dumps(snapshot, separators=(",", ":")) + "\n").encode("utf-8")
    tmp = target.parent / f".{target.name}.{os.getpid()}.{time.time_ns()}.tmp"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(tmp, flags, 0o600)
    except OSError:
        return False
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(body)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, target)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False
    return True


def default_usage_path() -> Path:
    return Path.home() / ".ultraterm" / "antigravity" / "usage.json"


def _agy_executable() -> str | None:
    """The `agy` binary: explicit override, PATH, then the usual per-user bin."""
    override = os.environ.get("STEAK_ANTIGRAVITY_AGY_BIN")
    if override:
        return override if os.path.isfile(override) and os.access(override, os.X_OK) else None
    found = shutil.which("agy")
    if found:
        return found
    fallback = Path.home() / ".local" / "bin" / "agy"
    if fallback.is_file() and os.access(fallback, os.X_OK):
        return str(fallback)
    return None


def _run_agy_json(slash_command: str, timeout: int) -> dict | None:
    """Run one bounded, non-interactive `agy -p <slash_command>` and parse its JSON."""
    agy = _agy_executable()
    if agy is None:
        return None
    try:
        proc = subprocess.run(
            [agy, "-p", slash_command, "--output-format", "json"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0 or len(proc.stdout) > MAX_AGY_OUTPUT_BYTES:
        return None
    try:
        document = json.loads(proc.stdout.decode("utf-8", "replace"))
    except (ValueError, RecursionError):
        return None
    return document if isinstance(document, dict) else None


def _command_data(document: dict | None) -> dict:
    if not isinstance(document, dict):
        return {}
    command = document.get("command")
    if not isinstance(command, dict):
        return {}
    data = command.get("data")
    return data if isinstance(data, dict) else {}


def _quota_from_usage(document: dict | None) -> dict:
    """Map `/usage` groups back onto the statusLine quota bucket ids.

    Known bucket ids are kept as they are. Any other bucket is classified by its
    declared window plus the group name, so a renamed bucket in the Claude/GPT
    group still lands on the Claude keys instead of being silently dropped.
    """
    groups = _command_data(document).get("groups")
    quota: dict = {}
    if not isinstance(groups, list):
        return quota
    for group in groups:
        if not isinstance(group, dict):
            continue
        name = group.get("name")
        lowered = name.lower() if isinstance(name, str) else ""
        buckets = group.get("buckets")
        if not isinstance(buckets, list):
            continue
        for bucket in buckets:
            if not isinstance(bucket, dict):
                continue
            bucket_id = bucket.get("id")
            if isinstance(bucket_id, str) and bucket_id in _KNOWN_BUCKETS:
                quota.setdefault(bucket_id, bucket)
                continue
            window = bucket.get("window")
            suffix = "5h" if window == "5h" else "weekly" if window == "weekly" else None
            if suffix is None:
                continue
            if "claude" in lowered:
                quota.setdefault(f"3p-{suffix}", bucket)
            elif "gemini" in lowered:
                quota.setdefault(f"gemini-{suffix}", bucket)
    return quota


def refresh_snapshot(target: Path) -> int:
    """Rewrite `target` from a bounded `agy -p /usage` (+ `/credits`) run.

    Returns 0 when a snapshot was written, 1 when `agy` was missing, failed or
    reported nothing usable, and 2 when the snapshot could not be written. A
    failed refresh never touches an existing snapshot.
    """
    usage = _run_agy_json("/usage", AGY_TIMEOUT_SECONDS)
    if usage is None:
        return 1
    credits = _extract_credits(
        _command_data(_run_agy_json("/credits", AGY_CREDITS_TIMEOUT_SECONDS)).get("remaining_credits")
    )
    snapshot = build_snapshot({"quota": _quota_from_usage(usage)}, credits=credits)
    if snapshot is None:
        return 1
    return 0 if write_snapshot(target, snapshot) else 2


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", default=None, help="Override snapshot output path (tests only)")
    parser.add_argument("--pane-dir", default=None, help="Override per-pane activity dir (tests only)")
    parser.add_argument(
        "--refresh",
        action="store_true",
        help="Rewrite the snapshot from a bounded `agy -p /usage` run instead of stdin",
    )
    args = parser.parse_args()

    if args.refresh:
        return refresh_snapshot(Path(args.output) if args.output else default_usage_path())

    try:
        raw = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
    except OSError:
        return 0
    if not raw or len(raw) > MAX_STDIN_BYTES:
        return 0
    try:
        payload = json.loads(raw.decode("utf-8", "replace"))
    except (ValueError, RecursionError):
        return 0

    # 1. Write the quota usage snapshot FIRST so pane activity can never delay
    #    or preempt quota updates under agy's 5s statusLine timeout.
    snapshot = build_snapshot(payload)
    if snapshot is not None:
        target = Path(args.output) if args.output else default_usage_path()
        write_snapshot(target, snapshot)
        pane_activity.sweep_stale_temp_files(target.parent)

    # 2. Publish per-pane non-PII subagent/task activity (even when quota is
    #    absent or still authenticating). Skip default $HOME writes during
    #    --output tests unless --pane-dir is explicitly supplied.
    if args.pane_dir or not args.output:
        try:
            pane_activity.record_statusline(
                payload,
                panes_dir=Path(args.pane_dir) if args.pane_dir else None,
            )
        except Exception as exc:
            sys.stderr.write(f"[steak-antigravity] pane activity publish failed: {exc}\n")

    # 3. Update notice in the footer. statusLine only runs in the interactive agy TUI
    #    (never print/headless runs), so this is also where the detached daily check
    #    starts. Off for CI, agent workers and opt-outs; skipped in tests.
    if not (args.output or args.pane_dir):
        try:
            line = update_check.footer_line()
            if line:
                sys.stdout.write(line + "\n")
        except Exception as exc:
            sys.stderr.write(f"[steak-antigravity] update notice failed: {exc}\n")

    return 0


if __name__ == "__main__":
    sys.exit(main())
