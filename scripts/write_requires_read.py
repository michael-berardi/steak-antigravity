#!/usr/bin/env python3
"""PreToolUse guard: never overwrite an existing file this conversation has not read (Steak Pi parity).

Mirrors Steak Pi's write-requires-read extension. `write_file` / `write_to_file` replace a whole
file; an agent that never saw an existing file (a failed probe read as "missing") would destroy it
silently. The guard denies such a write with a message telling the agent to read the file first.
Creating a new file is always allowed, and so are edit tools. Files the agent read (`read_file`,
`view_file`, or a successful `cat`/`head`/`tail`/... shell command naming them) or wrote/edited
earlier in the conversation count as read; the PostToolUse hook (`ui_transcript_sync.py
--event post-tool`) records them in `<plugin data>/parity/<conversation>.json`.

`STEAK_ANTIGRAVITY_WRITE_GUARD=off` (or Steak Pi's `STEAK_PI_WRITE_GUARD=off`) switches it off.
Fails open: a missing helper or unreadable state allows the call and names the cause on stderr.
Runs after `owned_paths_guard.py` on the same matcher; neither affects the other's decision.
"""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))


def main() -> None:
    if os.environ.get("STEAK_PI_ACP_HOST") == "1":
        print(json.dumps({"decision": "allow"}))
        return
    decision = {"decision": "allow"}
    try:
        import parity
        import ut_common

        decision = parity.evaluate_write(ut_common.read_hook_stdin())
    except Exception as exc:  # fail open: this guard must never block or crash the agent
        sys.stderr.write(f"[steak-antigravity] write-requires-read guard skipped ({type(exc).__name__}: {exc})\n")
        decision = {"decision": "allow"}
    print(json.dumps(decision))


if __name__ == "__main__":
    main()
