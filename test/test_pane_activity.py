import fcntl
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))
import pane_activity  # noqa: E402


class TestPaneActivity(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="steak-antigravity-pane-"))
        self.panes_dir = self.tmp / "ultraterm" / "antigravity" / "panes"
        self.data_dir = self.tmp / "data"
        self.data_dir.mkdir(mode=0o700)

    def tearDown(self) -> None:
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def _read_public(self, session: str = "ultraterm-matrix-1") -> dict:
        return json.loads((self.panes_dir / f"{session}.json").read_text(encoding="utf-8"))

    def test_statusline_publishes_non_pii_subagent_counts_and_permissions(self) -> None:
        payload = {
            "email": "private-user@example.com",
            "cwd": "/private/secret/project",
            "conversation_id": "9081fd43-39a1-4356-839f-58a20906c2a3",
            "conversation_title": "Secret client title",
            "transcript_path": "/private/transcript.jsonl",
            "agent_state": "working",
            "task_count": 2,
            "subagents": [
                {"name": "secret-worker-1", "role": "worker", "status": "running"},
                {"name": "secret-worker-2", "role": "worker", "status": "running"},
                {"name": "secret-worker-3", "role": "verifier", "status": "completed"},
            ],
        }
        ok = pane_activity.record_statusline(
            payload,
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=1_795_665_000,
        )
        self.assertTrue(ok)
        out = self.panes_dir / "ultraterm-matrix-1.json"
        self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.panes_dir.stat().st_mode), 0o700)
        raw = out.read_text(encoding="utf-8")
        for forbidden in (
            "private-user@example.com",
            "/private/secret/project",
            "9081fd43-39a1-4356-839f-58a20906c2a3",
            "Secret client title",
            "secret-worker-1",
        ):
            self.assertNotIn(forbidden, raw)
        snap = json.loads(raw)
        self.assertEqual(snap["schemaVersion"], 1)
        self.assertEqual(snap["source"], "antigravity-statusline")
        self.assertEqual(snap["pid"], 47084)
        self.assertEqual(snap["capturedAt"], 1_795_665_000)
        self.assertEqual(snap["activeSubagents"], 2)
        self.assertEqual(snap["inactiveSubagents"], 1)
        self.assertEqual(snap["taskCount"], 2)
        self.assertEqual(snap["agentState"], "working")

    def test_pane_ownership_gate_refuses_foreign_nested_processes(self) -> None:
        # When first non-shell ancestor != tmux pane_pid, resolve_owned_pane_pid refuses
        # and neither overwrites nor resets the live pane's state.
        coord = "coord-1"
        t0 = 1_795_665_000
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": coord, "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0,
            )
        )
        with (
            mock.patch.object(pane_activity, "_pane_pid_for_current_pane", return_value=47084),
            mock.patch.object(pane_activity.os, "getppid", return_value=99999),
            mock.patch.object(pane_activity, "_process_row", return_value=(47084, "node")),
        ):
            self.assertIsNone(pane_activity.resolve_owned_pane_pid())
            self.assertFalse(
                pane_activity.record_hook_event(
                    "pre-invocation",
                    {"conversationId": "nested-test"},
                    tmux_session="ultraterm-matrix-1",
                    panes_dir=self.panes_dir,
                    data_dir=self.data_dir,
                    now_seconds=t0 + 5,
                )
            )
        # Live pane snapshot remains untouched with real agy PID.
        snap = self._read_public()
        self.assertEqual(snap["pid"], 47084)
        self.assertEqual(snap["activeSubagents"], 1)

        # Direct child of shell -> agy pane_pid succeeds.
        with (
            mock.patch.object(pane_activity, "_pane_pid_for_current_pane", return_value=47084),
            mock.patch.object(pane_activity.os, "getppid", return_value=55000),
            mock.patch.object(pane_activity, "_process_row", return_value=(47084, "sh")),
        ):
            self.assertEqual(pane_activity.resolve_owned_pane_pid(), 47084)

    def test_swarm_child_hooks_track_per_child_active_and_inactive_across_turns(self) -> None:
        coord = "9081fd43-39a1-4356-839f-58a20906c2a3"
        w1 = "63ff5a20-03b5-4dcc-9ee9-134b625ef7dc"
        w2 = "d4b97781-2102-4c34-8997-cb181fd39ce2"
        t0 = 1_795_665_000

        pane_activity.record_statusline(
            {"conversation_id": coord, "agent_state": "idle"},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0,
        )
        # 1 worker × 5 turns (pre-inv -> post-tool swarm_wait -> post-inv -> stop)
        # must report inactive=1 (per distinct child), NEVER 10, and post-invocation
        # after swarm_wait/stop must NEVER resurrect a phantom active child.
        for turn in range(5):
            base = t0 + turn * 20
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": w1},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=base + 1,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 1)
            self.assertEqual(self._read_public()["inactiveSubagents"], 0)
            pane_activity.record_hook_event(
                "post-tool",
                {"conversationId": w1, "toolCall": {"name": "swarm_wait"}},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=base + 2,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 0)
            self.assertEqual(self._read_public()["inactiveSubagents"], 1)
            # post-invocation arriving after swarm_wait is refresh-only (no resurrection).
            pane_activity.record_hook_event(
                "post-invocation",
                {"conversationId": w1},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=base + 3,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 0)
            pane_activity.record_hook_event(
                "stop",
                {"conversationId": w1},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=base + 4,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 0)
            self.assertEqual(self._read_public()["inactiveSubagents"], 1)

        # Second distinct child finishes -> inactive becomes 2.
        pane_activity.record_hook_event(
            "pre-invocation",
            {"conversationId": w2},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 200,
        )
        self.assertEqual(self._read_public()["activeSubagents"], 1)
        self.assertEqual(self._read_public()["inactiveSubagents"], 1)
        pane_activity.record_hook_event(
            "stop",
            {"conversationId": w2},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 210,
        )
        self.assertEqual(self._read_public()["activeSubagents"], 0)
        self.assertEqual(self._read_public()["inactiveSubagents"], 2)

        # Private state must not contain raw conversation IDs either.
        priv_raw = (self.data_dir / "pane-activity" / "pid-47084.json").read_text(encoding="utf-8")
        for raw_id in (coord, w1, w2):
            self.assertNotIn(raw_id, priv_raw)

    def test_unpinned_coordinator_fails_closed_and_ui_transcript_repins_on_new(self) -> None:
        t0 = 1_795_665_000
        # Mid-session upgrade before statusLine/session-start: unknown pre-invocation
        # must NOT be counted as a child.
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ULTRATERM_UI_SESSION_ID", None)
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": "coord-unpinned"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 0)

        # statusLine with only session_id (no conversation_id) does NOT pin a mismatched id.
        pane_activity.record_statusline(
            {"session_id": "non-conv-session", "agent_state": "idle"},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 1,
        )
        priv = json.loads((self.data_dir / "pane-activity" / "pid-47084.json").read_text(encoding="utf-8"))
        self.assertEqual(priv["coordinatorHash"], "")

        # UI transcript state pins coordinator AND re-pins on /new (clearing old leases).
        ui_id = "11111111-2222-3333-4444-555555555555"
        ui_dir = self.data_dir / "ui-transcript-state"
        ui_dir.mkdir(mode=0o700, exist_ok=True)
        ui_state_path = ui_dir / f"{ui_id}.json"
        ui_state_path.write_text(json.dumps({"conversationId": "coord-v1"}), encoding="utf-8")
        with mock.patch.dict(os.environ, {"ULTRATERM_UI_SESSION_ID": ui_id}):
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": "worker-old"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 2,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 1)
            # /new switches ui-transcript-state to coord-v2 on session-start -> re-pins & clears old leases.
            ui_state_path.write_text(json.dumps({"conversationId": "coord-v2"}), encoding="utf-8")
            pane_activity.record_hook_event(
                "session-start",
                {"conversationId": "coord-v2"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 3,
            )
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": "coord-v2"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 4,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 0)
            self.assertEqual(self._read_public()["agentState"], "working")

    def test_statusline_pin_ignores_rotating_ui_transcript_state(self) -> None:
        # Regression test for R2-1: when statusLine pins coordinator, UI transcript
        # state rotating to a child conversation must NOT re-pin or wipe active workers.
        t0 = 1_795_665_000
        ui_id = "22222222-3333-4444-5555-666666666666"
        ui_dir = self.data_dir / "ui-transcript-state"
        ui_dir.mkdir(mode=0o700, exist_ok=True)
        ui_state_path = ui_dir / f"{ui_id}.json"
        ui_state_path.write_text(json.dumps({"conversationId": "coord"}), encoding="utf-8")
        with mock.patch.dict(os.environ, {"ULTRATERM_UI_SESSION_ID": ui_id}):
            pane_activity.record_statusline(
                {"conversation_id": "coord", "agent_state": "idle"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0,
            )
            # Worker 1 starts, and ui_transcript_sync rotates ui-transcript-state to w1.
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": "w1"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 1,
            )
            ui_state_path.write_text(json.dumps({"conversationId": "w1"}), encoding="utf-8")
            # Worker 2 starts: must see 2 active (w1 + w2), NOT wipe w1 or re-pin to w1.
            pane_activity.record_hook_event(
                "pre-invocation",
                {"conversationId": "w2"},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 2,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 2)
            # Coordinator tool call keeps active=2 (never counts coord as child).
            pane_activity.record_hook_event(
                "post-tool",
                {"conversationId": "coord", "toolCall": {"name": "read_file"}},
                tmux_session="ultraterm-matrix-1",
                agy_pid=47084,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 3,
            )
            self.assertEqual(self._read_public()["activeSubagents"], 2)

    def test_preserves_preexisting_ancestor_mode_and_sweeps_dead_pane_files(self) -> None:
        # R2-2: pre-existing ancestor dir keeps its mode (e.g. 0755) while leaf is 0700.
        ancestor = self.tmp / "preexisting"
        ancestor.mkdir(mode=0o755)
        os.chmod(ancestor, 0o755)
        leaf = ancestor / "panes"
        self.assertTrue(pane_activity._ensure_private_dir(leaf, trusted_root=self.tmp))
        self.assertEqual(stat.S_IMODE(ancestor.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(leaf.stat().st_mode), 0o700)

        # R2-3: dead-pid pane snapshots are pruned on session-start while live ones remain.
        dead = leaf / "ultraterm-agent-dead00000001.json"
        live = leaf / "ultraterm-matrix-1.json"
        dead.write_text(json.dumps({"pid": 2_147_483_647, "activeSubagents": 1}), encoding="utf-8")
        live.write_text(json.dumps({"pid": os.getpid(), "activeSubagents": 1}), encoding="utf-8")
        removed = pane_activity.sweep_dead_pane_files(leaf)
        self.assertEqual(removed, 1)
        self.assertFalse(dead.exists())
        self.assertTrue(live.exists())

    def test_child_stop_decrements_statusline_by_one_not_to_zero(self) -> None:
        coord = "coord-1111"
        w1 = "worker-1"
        t0 = 1_795_665_000
        # statusLine reports 3 running subagents; 1 hooked child starts and stops -> drops to 2, not 0.
        pane_activity.record_statusline(
            {
                "conversation_id": coord,
                "subagents": [
                    {"status": "running"},
                    {"status": "running"},
                    {"status": "running"},
                ],
            },
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0,
        )
        pane_activity.record_hook_event(
            "pre-invocation",
            {"conversationId": w1},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 1,
        )
        self.assertEqual(self._read_public()["activeSubagents"], 3)
        pane_activity.record_hook_event(
            "stop",
            {"conversationId": w1},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 5,
        )
        self.assertEqual(self._read_public()["activeSubagents"], 2)

        # Duplicate stop for an already-inactive child does not decrement again.
        pane_activity.record_hook_event(
            "stop",
            {"conversationId": w1},
            tmux_session="ultraterm-matrix-1",
            agy_pid=47084,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 6,
        )
        self.assertEqual(self._read_public()["activeSubagents"], 2)

    def test_stale_leases_lock_timeout_and_symlink_ancestor_refusals(self) -> None:
        t0 = 1_795_665_000
        # Crashed child lease expires after CHILD_LEASE_TTL_SECS.
        pane_activity.record_statusline(
            {"conversation_id": "c1"},
            tmux_session="ultraterm-matrix-2",
            agy_pid=100,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0,
        )
        pane_activity.record_hook_event(
            "pre-invocation",
            {"conversationId": "crashed"},
            tmux_session="ultraterm-matrix-2",
            agy_pid=100,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 1,
        )
        self.assertEqual(self._read_public("ultraterm-matrix-2")["activeSubagents"], 1)
        pane_activity.record_hook_event(
            "pre-invocation",
            {"conversationId": "c1"},
            tmux_session="ultraterm-matrix-2",
            agy_pid=100,
            panes_dir=self.panes_dir,
            data_dir=self.data_dir,
            now_seconds=t0 + 1 + pane_activity.CHILD_LEASE_TTL_SECS + 1,
        )
        self.assertEqual(self._read_public("ultraterm-matrix-2")["activeSubagents"], 0)

        # Non-blocking lock times out cleanly instead of hanging.
        lock_file = self.data_dir / "pane-activity" / "pid-100.lock"
        with open(lock_file, "wb") as held:
            fcntl.flock(held.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                with pane_activity._state_lock(lock_file, trusted_root=self.data_dir, timeout=0.05) as acquired:
                    self.assertFalse(acquired)
            finally:
                fcntl.flock(held.fileno(), fcntl.LOCK_UN)

        # Symlink target AND symlink ancestor dir are both refused.
        victim = self.tmp / "victim.json"
        victim.write_text("KEEP", encoding="utf-8")
        link = self.panes_dir / "ultraterm-matrix-3.json"
        link.symlink_to(victim)
        self.assertFalse(
            pane_activity.record_statusline(
                {"conversation_id": "c1", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-3",
                agy_pid=100,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 10,
            )
        )
        self.assertEqual(victim.read_text(encoding="utf-8"), "KEEP")

        sym_parent = self.tmp / "sym-parent"
        real_dir = self.tmp / "real-dir"
        real_dir.mkdir(mode=0o700)
        sym_parent.symlink_to(real_dir)
        self.assertFalse(
            pane_activity._ensure_private_dir(sym_parent / "panes", trusted_root=self.tmp)
        )

        # Stale own .tmp files are swept while fresh ones remain.
        stale_tmp = self.panes_dir / ".usage.json.1.tmp"
        fresh_tmp = self.panes_dir / ".usage.json.2.tmp"
        stale_tmp.write_text("old", encoding="utf-8")
        fresh_tmp.write_text("new", encoding="utf-8")
        old_time = t0 - pane_activity.STALE_TMP_AGE_SECS - 10
        os.utime(stale_tmp, (old_time, old_time))
        pane_activity.sweep_stale_temp_files(self.panes_dir, now=float(t0))
        self.assertFalse(stale_tmp.exists())
        self.assertTrue(fresh_tmp.exists())

    def test_statusline_cli_writes_usage_first_and_pane_activity_isolated(self) -> None:
        usage_out = self.tmp / "usage.json"
        # Strip tmux/ULTRATERM env so pane ownership gate refuses cleanly outside real pane,
        # while usage.json STILL succeeds first.
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("ULTRATERM_") and k not in ("TMUX", "TMUX_PANE")
        }
        env["HOME"] = str(self.tmp)
        env["PLUGIN_DATA"] = str(self.data_dir)
        payload = {
            "conversation_id": "conv-7",
            "agent_state": "working",
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.9, "reset_time": "2026-11-26T12:00:00Z"},
            },
        }
        res = subprocess.run(
            [
                sys.executable,
                "-I",
                "-B",
                str(ROOT / "scripts/antigravity_statusline.py"),
                "--output",
                str(usage_out),
                "--pane-dir",
                str(self.panes_dir),
            ],
            input=json.dumps(payload),
            text=True,
            capture_output=True,
            env=env,
            check=True,
        )
        self.assertEqual(res.stdout, "")
        self.assertTrue(usage_out.is_file())
        self.assertFalse((self.panes_dir / "ultraterm-matrix-7.json").exists())

    def test_slot_renumbering_collision_isolates_two_live_panes_and_preserves_child_maps(self) -> None:
        # Pane A (pid 50001) started in slot 5 (stale env ULTRATERM_TMUX_SESSION=ultraterm-matrix-5)
        # and moved to slot 4. Pane B (pid 50002) now occupies slot 5.
        t0 = 1_795_665_000
        with (
            mock.patch.dict(os.environ, {"ULTRATERM_TMUX_SESSION": "ultraterm-matrix-5"}, clear=False),
            mock.patch.object(pane_activity, "_verify_pane_pid_ancestry", return_value=True),
        ):
            with mock.patch.object(
                pane_activity, "_pane_identity_for_current_pane", return_value=(50001, "ultraterm-matrix-4")
            ):
                self.assertTrue(
                    pane_activity.record_statusline(
                        {"conversation_id": "coord-a", "agent_state": "idle", "subagents": [{"status": "running"}]},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0,
                    )
                )
                self.assertTrue(
                    pane_activity.record_hook_event(
                        "pre-invocation",
                        {"conversationId": "worker-a1"},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0 + 1,
                    )
                )
            with mock.patch.object(
                pane_activity, "_pane_identity_for_current_pane", return_value=(50002, "ultraterm-matrix-5")
            ):
                self.assertTrue(
                    pane_activity.record_statusline(
                        {
                            "conversation_id": "coord-b",
                            "agent_state": "idle",
                            "subagents": [{"status": "running"}] * 22,
                        },
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0 + 2,
                    )
                )
                self.assertTrue(
                    pane_activity.record_hook_event(
                        "pre-invocation",
                        {"conversationId": "worker-b1"},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0 + 3,
                    )
                )

        snap_a = self._read_public("ultraterm-matrix-4")
        snap_b = self._read_public("ultraterm-matrix-5")
        self.assertEqual(snap_a["pid"], 50001)
        self.assertEqual(snap_a["activeSubagents"], 1)
        self.assertEqual(snap_b["pid"], 50002)
        self.assertEqual(snap_b["activeSubagents"], 22)
        priv_a = json.loads((self.data_dir / "pane-activity" / "pid-50001.json").read_text(encoding="utf-8"))
        priv_b = json.loads((self.data_dir / "pane-activity" / "pid-50002.json").read_text(encoding="utf-8"))
        self.assertEqual(len(priv_a["activeChildren"]), 1)
        self.assertEqual(len(priv_b["activeChildren"]), 1)

    def test_renumber_cleanup_unlinks_own_old_slot_but_never_foreign_occupant(self) -> None:
        t0 = 1_795_665_000
        # Pane A starts on slot 5.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-a", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-5",
                agy_pid=60001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0,
            )
        )
        self.assertTrue((self.panes_dir / "ultraterm-matrix-5.json").exists())

        # Pane A moves to slot 4 while slot 5 still holds A's pid -> old 5.json is cleaned up.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-a", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-4",
                agy_pid=60001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 5,
            )
        )
        self.assertFalse((self.panes_dir / "ultraterm-matrix-5.json").exists())
        self.assertEqual(self._read_public("ultraterm-matrix-4")["pid"], 60001)

        # Pane B takes slot 4 before Pane A moves to slot 3 -> Pane A must NOT unlink Pane B's 4.json.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-b", "subagents": [{"status": "running"}] * 3},
                tmux_session="ultraterm-matrix-4",
                agy_pid=60002,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 10,
            )
        )
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-a", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-3",
                agy_pid=60001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 12,
            )
        )
        self.assertTrue((self.panes_dir / "ultraterm-matrix-4.json").exists())
        self.assertEqual(self._read_public("ultraterm-matrix-4")["pid"], 60002)
        self.assertEqual(self._read_public("ultraterm-matrix-4")["activeSubagents"], 3)
        self.assertEqual(self._read_public("ultraterm-matrix-3")["pid"], 60001)

    def test_concurrent_two_process_writers_preserve_child_maps_without_deadlock(self) -> None:
        worker_code = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import pane_activity

panes_dir = Path(sys.argv[2])
data_dir = Path(sys.argv[3])
pid = int(sys.argv[4])
session = sys.argv[5]
coord = f"coord-{pid}"
t0 = 1_795_665_000
assert pane_activity.record_statusline(
    {"conversation_id": coord, "agent_state": "idle"},
    tmux_session=session, agy_pid=pid, panes_dir=panes_dir, data_dir=data_dir, now_seconds=t0,
)
for i in range(20):
    assert pane_activity.record_hook_event(
        "pre-invocation",
        {"conversationId": f"w-{pid}-{i}"},
        tmux_session=session, agy_pid=pid, panes_dir=panes_dir, data_dir=data_dir, now_seconds=t0 + i + 1,
    )
"""
        p1 = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", worker_code, str(ROOT / "lib"), str(self.panes_dir), str(self.data_dir), "70001", "ultraterm-matrix-4"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        p2 = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", worker_code, str(ROOT / "lib"), str(self.panes_dir), str(self.data_dir), "70002", "ultraterm-matrix-5"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        out1, err1 = p1.communicate(timeout=30)
        out2, err2 = p2.communicate(timeout=30)
        self.assertEqual(p1.returncode, 0, f"p1 failed: {out1} {err1}")
        self.assertEqual(p2.returncode, 0, f"p2 failed: {out2} {err2}")
        self.assertEqual(self._read_public("ultraterm-matrix-4")["activeSubagents"], 20)
        self.assertEqual(self._read_public("ultraterm-matrix-5")["activeSubagents"], 20)
        priv1 = json.loads((self.data_dir / "pane-activity" / "pid-70001.json").read_text(encoding="utf-8"))
        priv2 = json.loads((self.data_dir / "pane-activity" / "pid-70002.json").read_text(encoding="utf-8"))
        self.assertEqual(len(priv1["activeChildren"]), 20)
        self.assertEqual(len(priv2["activeChildren"]), 20)

    def test_tmux_resolution_fails_closed_on_error_or_invalid_session_and_falls_back_only_when_empty(self) -> None:
        t0 = 1_795_665_000
        with (
            mock.patch.dict(os.environ, {"ULTRATERM_TMUX_SESSION": "ultraterm-matrix-5"}, clear=False),
            mock.patch.object(pane_activity.ut_common, "resolve_pane", return_value="%99"),
            mock.patch.object(pane_activity, "_verify_pane_pid_ancestry", return_value=True),
        ):
            # tmux failure -> fail closed (do not write even though env var is valid)
            with mock.patch.object(pane_activity.ut_common, "run", return_value=None):
                self.assertFalse(
                    pane_activity.record_statusline(
                        {"conversation_id": "c1"},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0,
                    )
                )
            self.assertFalse((self.panes_dir / "ultraterm-matrix-5.json").exists())

            # Non-UltraTerm session name -> fail closed
            bad_res = subprocess.CompletedProcess(args=[], returncode=0, stdout="47084\tpersonal-work\n", stderr="")
            with mock.patch.object(pane_activity.ut_common, "run", return_value=bad_res):
                self.assertFalse(
                    pane_activity.record_statusline(
                        {"conversation_id": "c1"},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0,
                    )
                )
            self.assertFalse((self.panes_dir / "ultraterm-matrix-5.json").exists())

            # Valid pane_pid with empty session_name -> falls back to valid env after ancestry check
            empty_sess = subprocess.CompletedProcess(args=[], returncode=0, stdout="47084\t\n", stderr="")
            with mock.patch.object(pane_activity.ut_common, "run", return_value=empty_sess):
                self.assertTrue(
                    pane_activity.record_statusline(
                        {"conversation_id": "c1"},
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t0,
                    )
                )
            self.assertEqual(self._read_public("ultraterm-matrix-5")["pid"], 47084)

    def test_legacy_state_migration_dead_pid_sweeps_and_waiting_subagent_state(self) -> None:
        t0 = 1_795_665_000
        state_dir = self.data_dir / "pane-activity"
        state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Pre-existing legacy state for a live pid migrates cleanly into pid-<pid>.json.
        live_pid = os.getpid()
        legacy = pane_activity._fresh_state(live_pid)
        legacy["coordinatorHash"] = pane_activity._hash_conv_id("coord-legacy")
        legacy["coordinatorPinnedByStatusline"] = True
        legacy["activeChildren"] = {pane_activity._hash_conv_id("w-legacy"): t0}
        (state_dir / "ultraterm-matrix-2.json").write_text(json.dumps(legacy), encoding="utf-8")
        # Corrupt legacy file for another slot never crashes.
        (state_dir / "ultraterm-matrix-8.json").write_text("{corrupt", encoding="utf-8")
        # Dead-PID state + lock files are swept on session-start while live ones remain.
        (state_dir / "pid-2147483647.json").write_text(json.dumps({"pid": 2_147_483_647}), encoding="utf-8")
        (state_dir / "pid-2147483647.lock").write_text("", encoding="utf-8")
        (state_dir / "ultraterm-matrix-9.json").write_text(json.dumps({"pid": 2_147_483_647}), encoding="utf-8")
        (state_dir / "ultraterm-matrix-9.lock").write_text("", encoding="utf-8")

        self.assertTrue(
            pane_activity.record_hook_event(
                "session-start",
                {"conversationId": "w-new"},
                tmux_session="ultraterm-matrix-2",
                agy_pid=live_pid,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 5,
            )
        )
        # Migrated w-legacy + new w-new = 2 active children.
        self.assertEqual(self._read_public("ultraterm-matrix-2")["activeSubagents"], 2)
        self.assertTrue((state_dir / f"pid-{live_pid}.json").exists())
        self.assertFalse((state_dir / "pid-2147483647.json").exists())
        self.assertFalse((state_dir / "pid-2147483647.lock").exists())
        self.assertFalse((state_dir / "ultraterm-matrix-9.json").exists())
        self.assertFalse((state_dir / "ultraterm-matrix-9.lock").exists())

        # Dead-PID temp files are reaped immediately regardless of mtime; live-PID temps stay.
        dead_tmp = self.panes_dir / ".ultraterm-matrix-5.json.2147483647.1796013533211142000.tmp"
        live_tmp = self.panes_dir / f".ultraterm-matrix-5.json.{live_pid}.1796013533211142000.tmp"
        dead_tmp.write_text("dead", encoding="utf-8")
        live_tmp.write_text("live", encoding="utf-8")
        pane_activity.sweep_stale_temp_files(self.panes_dir, now=float(time.time()))
        self.assertFalse(dead_tmp.exists())
        self.assertTrue(live_tmp.exists())

        # Subagent status extraction excludes waiting/idle states if ever reported.
        running, completed = pane_activity._extract_statusline_subagent_counts(
            {
                "subagents": [
                    {"status": "running"},
                    {"status": "running", "state": "waiting"},
                    {"status": "running", "state": "idle"},
                    {"status": "waiting"},
                    {"status": "completed"},
                ]
            }
        )
        self.assertEqual((running, completed), (1, 1))

    def test_child_conversation_cannot_rotate_pinned_coordinator_ui_transcript(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts"))
        import ui_transcript_sync  # noqa: E402

        t0 = 1_795_665_000
        ui_dir = self.tmp / "ui-transcripts"
        ui_dir.mkdir(mode=0o700, parents=True)
        ui_sid = "33333333-4444-5555-6666-777777777777"
        ui_file = ui_dir / f"{ui_sid}.jsonl"
        coord_src = self.tmp / "coord-src.jsonl"
        worker_src = self.tmp / "worker-src.jsonl"
        coord2_src = self.tmp / "coord2-src.jsonl"
        coord_src.write_text(
            json.dumps({"type": "USER_INPUT", "step_index": 0, "content": "Audit my real estate sites"}) + "\n",
            encoding="utf-8",
        )
        worker_src.write_text(
            json.dumps({"type": "USER_INPUT", "step_index": 0, "content": "Worker prompt that must never retitle pane"}) + "\n",
            encoding="utf-8",
        )
        coord2_src.write_text(
            json.dumps({"type": "USER_INPUT", "step_index": 0, "content": "Second coordinator topic"}) + "\n",
            encoding="utf-8",
        )

        # Pin coordinator via statusLine, sync coordinator transcript.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-1", "agent_state": "working"},
                tmux_session="ultraterm-matrix-4",
                agy_pid=80001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0,
            )
        )
        self.assertTrue(
            ui_transcript_sync.sync_transcript(
                ui_file=ui_file,
                ui_session_id=ui_sid,
                conversation_id="coord-1",
                source_transcript=coord_src,
                cwd="/tmp",
                event_name="pre-invocation",
                data_dir=self.data_dir,
                owner_pid=80001,
            )
        )
        before_content = ui_file.read_text(encoding="utf-8")
        self.assertIn("Audit my real estate sites", before_content)

        # Child/worker hook for a different conversationId is refused and does NOT rotate ui_file.
        self.assertFalse(
            ui_transcript_sync.sync_transcript(
                ui_file=ui_file,
                ui_session_id=ui_sid,
                conversation_id="worker-1",
                source_transcript=worker_src,
                cwd="/tmp",
                event_name="pre-invocation",
                data_dir=self.data_dir,
                owner_pid=80001,
            )
        )
        self.assertEqual(ui_file.read_text(encoding="utf-8"), before_content)

        # Real /new updates statusLine coordinator_id -> sync rotates cleanly to coord-2.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-2", "agent_state": "working"},
                tmux_session="ultraterm-matrix-4",
                agy_pid=80001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t0 + 10,
            )
        )
        self.assertTrue(
            ui_transcript_sync.sync_transcript(
                ui_file=ui_file,
                ui_session_id=ui_sid,
                conversation_id="coord-2",
                source_transcript=coord2_src,
                cwd="/tmp",
                event_name="pre-invocation",
                data_dir=self.data_dir,
                owner_pid=80001,
            )
        )
        after_content = ui_file.read_text(encoding="utf-8")
        self.assertIn("Second coordinator topic", after_content)
        self.assertNotIn("Audit my real estate sites", after_content)

    def test_statusline_cli_accepts_large_swarm_payload_above_256kib(self) -> None:
        usage_out = self.tmp / "usage-large.json"
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("ULTRATERM_") and k not in ("TMUX", "TMUX_PANE")
        }
        env["HOME"] = str(self.tmp)
        env["PLUGIN_DATA"] = str(self.data_dir)
        big_brief = "brief " * 2500
        payload = {
            "conversation_id": "conv-large",
            "agent_state": "idle",
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.75, "reset_time": "2026-11-30T12:00:00Z"},
            },
            "subagents": [{"name": f"w-{i}", "role": big_brief, "status": "running"} for i in range(25)],
        }
        raw_payload = json.dumps(payload)
        self.assertGreater(len(raw_payload.encode("utf-8")), 300 * 1024)
        res = subprocess.run(
            [
                sys.executable,
                "-I",
                "-B",
                str(ROOT / "scripts/antigravity_statusline.py"),
                "--output",
                str(usage_out),
                "--pane-dir",
                str(self.panes_dir),
            ],
            input=raw_payload,
            text=True,
            capture_output=True,
            env=env,
            check=True,
        )
        self.assertEqual(res.returncode, 0)
        self.assertTrue(usage_out.is_file())

    def test_same_pid_and_same_slot_contention_plus_failed_publish_retry_and_recursion_guard(self) -> None:
        # 1. Real contention: two processes racing on the SAME PID + SAME slot
        #    (statusLine + hook writers contending on pid-71001.lock & out-ultraterm-matrix-4.lock).
        sl_worker = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import pane_activity
panes_dir, data_dir = Path(sys.argv[2]), Path(sys.argv[3])
t0 = 1_795_665_000
for i in range(25):
    assert pane_activity.record_statusline(
        {"conversation_id": "coord-same", "agent_state": "working", "subagents": [{"status": "running"}]},
        tmux_session="ultraterm-matrix-4", agy_pid=71001, panes_dir=panes_dir, data_dir=data_dir, now_seconds=t0 + i,
    )
"""
        hook_worker = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import pane_activity
panes_dir, data_dir = Path(sys.argv[2]), Path(sys.argv[3])
t0 = 1_795_665_000
for i in range(25):
    assert pane_activity.record_hook_event(
        "pre-invocation",
        {"conversationId": f"child-{i}"},
        tmux_session="ultraterm-matrix-4", agy_pid=71001, panes_dir=panes_dir, data_dir=data_dir, now_seconds=t0 + i,
    )
"""
        # Pin coordinator first so early hook iterations are never treated as unpinned.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-same", "agent_state": "idle"},
                tmux_session="ultraterm-matrix-4",
                agy_pid=71001,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=1_795_664_999,
            )
        )
        p_sl = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", sl_worker, str(ROOT / "lib"), str(self.panes_dir), str(self.data_dir)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        p_hk = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", hook_worker, str(ROOT / "lib"), str(self.panes_dir), str(self.data_dir)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        o1, e1 = p_sl.communicate(timeout=30)
        o2, e2 = p_hk.communicate(timeout=30)
        self.assertEqual(p_sl.returncode, 0, f"sl failed: {o1} {e1}")
        self.assertEqual(p_hk.returncode, 0, f"hk failed: {o2} {e2}")
        priv = json.loads((self.data_dir / "pane-activity" / "pid-71001.json").read_text(encoding="utf-8"))
        self.assertEqual(len(priv["activeChildren"]), 25)
        self.assertEqual(self._read_public("ultraterm-matrix-4")["activeSubagents"], 25)

        # 2. Failed publish lock does NOT advance lastPublishedSession; next call retries cleanup.
        t1 = 1_795_666_000
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-move", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-5",
                agy_pid=71002,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t1,
            )
        )
        self.assertTrue((self.panes_dir / "ultraterm-matrix-5.json").exists())
        out_lock = self.data_dir / "pane-activity" / "out-ultraterm-matrix-3.lock"
        out_lock.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with open(out_lock, "wb") as held:
            fcntl.flock(held.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                with mock.patch.object(pane_activity, "LOCK_TIMEOUT_SECS", 0.04):
                    ok = pane_activity.record_statusline(
                        {"conversation_id": "coord-move", "subagents": [{"status": "running"}]},
                        tmux_session="ultraterm-matrix-3",
                        agy_pid=71002,
                        panes_dir=self.panes_dir,
                        data_dir=self.data_dir,
                        now_seconds=t1 + 5,
                    )
                self.assertFalse(ok)
            finally:
                fcntl.flock(held.fileno(), fcntl.LOCK_UN)
        priv_move = json.loads((self.data_dir / "pane-activity" / "pid-71002.json").read_text(encoding="utf-8"))
        self.assertEqual(priv_move["lastPublishedSession"], "ultraterm-matrix-5")
        self.assertTrue((self.panes_dir / "ultraterm-matrix-5.json").exists())

        # Next call after lock releases succeeds, advances lastPublishedSession, and cleans old 5.json.
        self.assertTrue(
            pane_activity.record_statusline(
                {"conversation_id": "coord-move", "subagents": [{"status": "running"}]},
                tmux_session="ultraterm-matrix-3",
                agy_pid=71002,
                panes_dir=self.panes_dir,
                data_dir=self.data_dir,
                now_seconds=t1 + 10,
            )
        )
        self.assertFalse((self.panes_dir / "ultraterm-matrix-5.json").exists())
        self.assertEqual(self._read_public("ultraterm-matrix-3")["pid"], 71002)
        priv_move2 = json.loads((self.data_dir / "pane-activity" / "pid-71002.json").read_text(encoding="utf-8"))
        self.assertEqual(priv_move2["lastPublishedSession"], "ultraterm-matrix-3")

        # 3. Deeply nested JSON (RecursionError) in private state fails closed cleanly.
        deep_path = self.data_dir / "pane-activity" / "deep.json"
        deep_path.write_text("[" * 5000 + "]" * 5000, encoding="utf-8")
        self.assertEqual(pane_activity._read_private_json(deep_path), {})


if __name__ == "__main__":
    unittest.main()
