import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import usap_wait  # noqa: E402

WAITER = ROOT / "scripts" / "usap_wait.py"
CLI = ROOT / "bin" / "steak-antigravity"


def record(kind: str, run_ids: list[str], task: int = 3, done: int = 2, failed: int = 1, **extra: object) -> str:
    item = {"kind": kind, "runIds": run_ids, "taskCount": task, "doneCount": done, "failedCount": failed, "at": 1}
    item.update(extra)
    return json.dumps(item) + "\n"


class TestUsapWait(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="steak-antigravity-usap-wait-"))
        os.chmod(self.tmp, 0o700)
        self.data_dir = self.tmp / "data"
        self.events_dir = self.data_dir / "usap-events"
        self.events_dir.mkdir(parents=True, mode=0o700)
        self.events = self.events_dir / "4242.jsonl"
        self.procs: list[subprocess.Popen] = []

    def tearDown(self) -> None:
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
            proc.communicate()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def append(self, text: str, path: Path | None = None) -> None:
        target = path or self.events
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as handle:
            handle.write(text)

    def run_main(self, argv: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = usap_wait.main(argv)
        return code, out.getvalue(), err.getvalue()

    def spawn(self, args: list[str], env: dict | None = None, cmd: list[str] | None = None) -> subprocess.Popen:
        proc = subprocess.Popen(
            (cmd or [sys.executable, "-I", "-B", str(WAITER)]) + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env={**os.environ, **(env or {})},
        )
        self.procs.append(proc)
        return proc

    def finish(self, proc: subprocess.Popen, timeout: float = 15) -> tuple[int, str, str]:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err

    def test_invalid_run_id_is_refused(self) -> None:
        for bad in ("bad id", "x" * 65, "run/../../etc", "run;rm"):
            code, out, err = self.run_main([bad, "--events-file", str(self.events), "--timeout", "0"])
            self.assertEqual(code, 2, bad)
            self.assertEqual(out, "")
            self.assertIn("invalid runId", err)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
            usap_wait.main(["run-a", "--timeout", "-1"])
        self.assertEqual(ctx.exception.code, 2)

    def test_already_complete_run_returns_immediately_without_race(self) -> None:
        self.append(record("route_hop", ["run-a"]) + record("complete", ["other", "run-a"]))
        started = time.monotonic()
        code, out, err = self.run_main(["run-a", "--events-file", str(self.events), "--timeout", "30"])
        self.assertEqual(code, 0, err)
        self.assertLess(time.monotonic() - started, 2.0)
        self.assertTrue(out.startswith("USAP complete: run-a (2/3 done, 1 failed)\n"), out)
        self.assertIn("ultraterm_hub status", out)

    def test_async_completion_wakes_the_waiter(self) -> None:
        self.append(record("complete", ["run-other"]) + record("route_hop", ["run-b"]))
        proc = self.spawn(["run-b", "--events-file", str(self.events), "--timeout", "20"])
        time.sleep(1.2)
        self.assertIsNone(proc.poll(), "waiter must keep waiting for its own run")
        self.append('{"kind":"complete","runIds":["run-b"],"taskCount":4,"doneCount":4,"failedCount":0,"at":2}\n')
        started = time.monotonic()
        code, out, err = self.finish(proc)
        self.assertEqual(code, 0, err)
        self.assertLess(time.monotonic() - started, 5.0)
        self.assertTrue(out.startswith("USAP complete: run-b (4/4 done)"), out)

    def test_new_stall_wakes_the_waiter_but_old_stalls_do_not(self) -> None:
        self.append(record("stall", ["run-c"]))
        proc = self.spawn(["run-c", "--events-file", str(self.events), "--timeout", "20"])
        time.sleep(1.2)
        self.assertIsNone(proc.poll(), "a stall surfaced before the waiter started must not wake it")
        self.append(record("stall", ["run-c"], task=2, done=0, failed=0))
        code, out, err = self.finish(proc)
        self.assertEqual(code, 0, err)
        self.assertTrue(out.startswith("USAP stall: run-c (0/2 done)"), out)
        self.assertIn("usap-wait run-c", out)

    def test_complete_beats_stall_in_the_same_batch(self) -> None:
        self.assertEqual(
            usap_wait.match_event(
                [json.loads(record("stall", ["r"])), json.loads(record("complete", ["r"]))], "r"
            )["kind"],
            "complete",
        )
        self.assertIsNone(usap_wait.match_event([json.loads(record("stall", ["r"]))], "r", ("complete",)))
        self.assertIsNone(usap_wait.match_event([{"kind": "complete", "runIds": "r"}], "r"))

    def test_waits_for_the_events_file_to_appear_and_ignores_partial_lines(self) -> None:
        proc = self.spawn(["run-d", "--events-file", str(self.events), "--timeout", "20"])
        time.sleep(1.0)
        self.append("not json\n" + '{"kind":"complete","runIds":["run-d"]')
        time.sleep(1.0)
        self.assertIsNone(proc.poll(), "a partial line must not be consumed")
        self.append(',"taskCount":1,"doneCount":1,"failedCount":0,"at":3}\n')
        code, out, err = self.finish(proc)
        self.assertEqual(code, 0, err)
        self.assertTrue(out.startswith("USAP complete: run-d (1/1 done)"), out)

    def test_timeout_exits_124(self) -> None:
        self.append(record("complete", ["run-other"]))
        started = time.monotonic()
        code, out, err = self.run_main(["run-e", "--events-file", str(self.events), "--timeout", "1"])
        self.assertEqual(code, 124)
        self.assertEqual(out, "")
        self.assertIn("timed out after 1s waiting for USAP run run-e", err)
        self.assertGreaterEqual(time.monotonic() - started, 0.9)

    def test_symlinked_events_file_is_refused(self) -> None:
        real = self.events_dir / "real.jsonl"
        self.append(record("complete", ["run-f"]), real)
        self.events.symlink_to(real)
        code, out, err = self.run_main(["run-f", "--events-file", str(self.events), "--timeout", "1"])
        self.assertEqual(code, 2)
        self.assertEqual(out, "")
        self.assertIn("refusing unsafe USAP events file", err)

    def test_group_writable_events_directory_is_refused(self) -> None:
        self.append(record("complete", ["run-g"]))
        os.chmod(self.events_dir, 0o777)
        try:
            code, out, err = self.run_main(["run-g", "--events-file", str(self.events), "--timeout", "1"])
        finally:
            os.chmod(self.events_dir, 0o700)
        self.assertEqual(code, 2)
        self.assertIn("group- or world-writable", err)

    def test_resolves_session_events_file_through_ancestor_pid(self) -> None:
        by_pid = self.data_dir / "usap" / "by-pid"
        by_pid.mkdir(parents=True, mode=0o700)
        (by_pid / f"{os.getpid()}.json").write_text("{}")
        self.append(record("complete", ["run-h"]), self.events_dir / f"{os.getpid()}.jsonl")
        proc = self.spawn(["run-h", "--timeout", "10"], env={"PLUGIN_DATA": str(self.data_dir)})
        code, out, err = self.finish(proc)
        self.assertEqual(code, 0, err)
        self.assertTrue(out.startswith("USAP complete: run-h"), out)

    def test_unknown_session_exits_2_after_a_bounded_grace(self) -> None:
        proc = self.spawn(["run-i", "--timeout", "0.5"], env={"PLUGIN_DATA": str(self.tmp / "empty")})
        code, out, err = self.finish(proc)
        self.assertEqual(code, 2)
        self.assertIn("no USAP bridge for this Antigravity session", err)

    def test_cli_dispatches_usap_wait(self) -> None:
        self.append(record("complete", ["run-j"]))
        proc = self.spawn(
            ["usap-wait", "run-j", "--events-file", str(self.events), "--timeout", "5"],
            cmd=[sys.executable, "-I", "-B", str(CLI)],
        )
        code, out, err = self.finish(proc)
        self.assertEqual(code, 0, err)
        self.assertTrue(out.startswith("USAP complete: run-j (2/3 done, 1 failed)"), out)
        self.assertEqual(err, "", "usap-wait must not print update notices")


if __name__ == "__main__":
    unittest.main()
