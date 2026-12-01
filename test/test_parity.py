"""Steak Pi parity hooks: memory, work rules, delegation nudge, route notice, write-requires-read."""
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))
sys.path.insert(0, str(ROOT / "scripts"))
import parity  # noqa: E402
import session_start  # noqa: E402
import ui_transcript_sync  # noqa: E402

CONV = "conv-parity-1"


def clean_env(**extra: str) -> dict:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("ULTRATERM_", "STEAK_ANTIGRAVITY_", "STEAK_PI_", "RETEX_", "PI_CODING_AGENT_DIR"))
        and k not in ("TMUX", "TMUX_PANE", "PLUGIN_DATA", "ULTRADREAM_IN_DREAM")
    }
    env.update(extra)
    return env


def post_tool(name: str, args: dict | None = None, *, cwd: str = "/", conv: str = CONV, **extra) -> dict:
    return {"conversationId": conv, "cwd": cwd, "toolCall": {"name": name, "args": args or {}}, **extra}


class TmpCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="steak-antigravity-parity-")).resolve()
        self.data = self.tmp / "data"
        self.data.mkdir(mode=0o700)
        self.env: dict = {}

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def state(self, conv: str = CONV) -> dict:
        return json.loads((self.data / "parity" / f"{parity.conversation_key(conv)}.json").read_text())


class TestWorkRules(unittest.TestCase):
    def test_default_text_matches_steak_pi_and_includes_file_rule(self) -> None:
        text = parity.session_rules_message({})
        self.assertTrue(text.startswith("Work rules:\n- Be economical with steps."))
        self.assertIn("- Final reply: a few short lines saying what changed and how you checked it.", text)
        self.assertIn(parity.FILE_RULE, text)
        self.assertNotIn(parity.BRIEF_RULE, text)
        self.assertEqual(len(parity.WORK_RULES.split("\n")), 7)

    def test_switches_honour_plugin_name_first_then_steak_pi_name(self) -> None:
        self.assertEqual(parity.work_rules_text({"STEAK_ANTIGRAVITY_WORK_RULES": "off"}), "")
        self.assertEqual(parity.work_rules_text({"STEAK_PI_WORK_RULES": "No"}), "")
        self.assertEqual(
            parity.work_rules_text({"STEAK_PI_WORK_RULES": "off", "STEAK_ANTIGRAVITY_WORK_RULES": "on"}),
            parity.WORK_RULES,
        )
        self.assertEqual(parity.work_rules_text({"STEAK_ANTIGRAVITY_WORK_RULES_TEXT": "  Custom rules  "}), "Custom rules")
        self.assertEqual(parity.work_rules_text({"STEAK_PI_WORK_RULES_TEXT": "Pi rules"}), "Pi rules")
        brief = parity.work_rules_text({"STEAK_ANTIGRAVITY_WORK_RULES_BRIEF": "1"})
        self.assertEqual(brief.split("\n")[:2], ["Work rules:", parity.BRIEF_RULE])
        self.assertNotIn(parity.BRIEF_RULE, parity.work_rules_text({"STEAK_PI_WORK_RULES_BRIEF": "1", "STEAK_ANTIGRAVITY_WORK_RULES_BRIEF": "0"}))
        only_file_rule = parity.session_rules_message({"STEAK_ANTIGRAVITY_WORK_RULES": "off"})
        self.assertEqual(only_file_rule, parity.FILE_RULE)
        self.assertEqual(parity.session_rules_message({"STEAK_ANTIGRAVITY_WORK_RULES": "0", "STEAK_PI_WRITE_GUARD": "off"}), "")

    def test_wording_is_provider_neutral_and_uses_antigravity_tool_names(self) -> None:
        text = parity.session_rules_message({})
        self.assertIn("read_file", parity.FILE_RULE)
        self.assertNotRegex(text, re.compile(r"claude|gemini|gpt|openai|anthropic", re.I))


class TestMemory(TmpCase):
    def make_home(self, *, settings: dict | None = None) -> Path:
        home = self.tmp / "home"
        (home / ".ultraterm/memory/.retex").mkdir(parents=True)
        if settings is not None:
            cfg = home / ".config/ultraterm/memory.json"
            cfg.parent.mkdir(parents=True)
            cfg.write_text(json.dumps(settings))
            os.chmod(cfg, 0o600)
        return home

    def fake_retex(self, body: str) -> tuple[Path, Path]:
        args_file = self.tmp / "retex-args.txt"
        script = self.tmp / "bin" / "retex"
        script.parent.mkdir(exist_ok=True)
        script.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" > '{args_file}'\n{body}\n")
        script.chmod(0o755)
        return script, args_file

    def test_runs_same_context_command_and_wraps_pack_with_propose_rule(self) -> None:
        home = self.make_home(settings={"budget": 99999, "project": "MyProj"})
        retex, args_file = self.fake_retex("printf '## UltraTerm memory\\n\\n- [global/x] keep tests green\\n'")
        msg = parity.memory_message(str(self.tmp / "repo"), env={}, home=home, retex=str(retex))
        self.assertTrue(msg.startswith("<ultraterm-memory>\n## UltraTerm memory\n\n- [global/x] keep tests green\n\n"))
        self.assertTrue(msg.endswith("\n</ultraterm-memory>"))
        self.assertIn(f"`{retex} memory propose --op add --vault {home / '.ultraterm/memory'} --lean --json", msg)
        self.assertIn("Never promote, reject or retire without the operator's explicit instruction.", msg)
        args = args_file.read_text().splitlines()
        self.assertEqual(
            args,
            [
                "memory", "context", "--budget", "8000", "--harness", parity.MEMORY_HARNESS,
                "--heading", "UltraTerm memory", "--vault", str(home / ".ultraterm/memory"), "--project", "myproj",
            ],
        )

    def test_default_budget_and_cwd_project(self) -> None:
        args = parity.memory_context_args({}, "/work/Some-Repo", Path("/h"))
        self.assertEqual(args[2:4], ["--budget", "6000"])
        self.assertEqual(args[-2:], ["--project", "some-repo"])
        self.assertNotIn("--project", parity.memory_context_args({}, "/", Path("/h")))

    def test_skips_silently_when_retex_absent_disabled_or_vault_missing(self) -> None:
        home = self.make_home()
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("RETEX_BIN", None)
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertIsNone(parity.memory_message(str(self.tmp), env={}, home=home))
            self.assertEqual(err.getvalue(), "")
        retex, _ = self.fake_retex("echo pack")
        self.assertIsNone(parity.memory_message(str(self.tmp), env={"STEAK_ANTIGRAVITY_MEMORY": "off"}, home=home, retex=str(retex)))
        self.assertIsNone(parity.memory_message(str(self.tmp), env={"ULTRADREAM_IN_DREAM": "1"}, home=home, retex=str(retex)))
        disabled = self.make_home_variant("disabled", {"enabled": False})
        self.assertIsNone(parity.memory_message(str(self.tmp), env={}, home=disabled, retex=str(retex)))
        no_vault = self.tmp / "no-vault-home"
        no_vault.mkdir()
        self.assertIsNone(parity.memory_message(str(self.tmp), env={}, home=no_vault, retex=str(retex)))

    def make_home_variant(self, name: str, settings: dict) -> Path:
        home = self.tmp / name
        (home / ".ultraterm/memory/.retex").mkdir(parents=True)
        cfg = home / ".config/ultraterm/memory.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps(settings))
        os.chmod(cfg, 0o600)
        return home

    def test_vault_inside_private_vocabulary_vault_is_refused(self) -> None:
        home = self.tmp / "nested"
        (home / ".ultraterm/vocabulary-memory").mkdir(parents=True)
        (home / ".ultraterm/memory").symlink_to(home / ".ultraterm/vocabulary-memory")
        (home / ".ultraterm/vocabulary-memory/.retex").mkdir()
        retex, _ = self.fake_retex("echo pack")
        self.assertFalse(parity.generic_vault_separated(home))
        self.assertIsNone(parity.memory_message(str(self.tmp), env={}, home=home, retex=str(retex)))

    def test_timeout_and_failure_name_cause_and_still_inject_propose_rule(self) -> None:
        home = self.make_home()
        slow, _ = self.fake_retex("sleep 5")
        err = io.StringIO()
        started = time.monotonic()
        with redirect_stderr(err):
            msg = parity.memory_message(str(self.tmp), env={}, home=home, retex=str(slow), timeout=0.3)
        self.assertLess(time.monotonic() - started, 3)
        self.assertIn("timed out after 0.3s", err.getvalue())
        self.assertTrue(msg.startswith("<ultraterm-memory>\n## UltraTerm memory\n\nWhen the operator corrects you"))

        failing, _ = self.fake_retex("echo 'vault locked' >&2; exit 3")
        err = io.StringIO()
        with redirect_stderr(err):
            msg = parity.memory_message(str(self.tmp), env={}, home=home, retex=str(failing))
        self.assertIn("exited 3: vault locked", err.getvalue())
        self.assertIn("When the operator corrects you", msg)

        huge, _ = self.fake_retex("python3 -c \"print('x' * 9000)\"")
        err = io.StringIO()
        with redirect_stderr(err):
            msg = parity.memory_message(str(self.tmp), env={}, home=home, retex=str(huge))
        self.assertIn("exceeds 8000", err.getvalue())
        self.assertNotIn("x" * 100, msg)
        self.assertLessEqual(len(msg), parity.MEMORY_MAX_MESSAGE_CHARS)

    def test_unsafe_settings_file_is_named_and_ignored(self) -> None:
        home = self.make_home(settings={"enabled": False})
        os.chmod(home / ".config/ultraterm/memory.json", 0o666)
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(parity.memory_settings(home, {}), {})
        self.assertIn("memory settings", err.getvalue())


class TestRulesTruncation(TmpCase):
    def test_utf8_cut_never_splits_a_character(self) -> None:
        data = "ab€".encode()  # € is 3 bytes
        self.assertEqual(session_start.utf8_cut(data, 3), 2)
        self.assertEqual(session_start.utf8_cut(data, 4), 2)
        self.assertEqual(session_start.utf8_cut(data, 5), 5)
        self.assertEqual(session_start.utf8_cut(data, 2), 2)

    def test_read_rules_small_file_is_unchanged(self) -> None:
        path = self.tmp / "AGENTS.md"
        path.write_text("rule ✓\n", encoding="utf-8")
        self.assertEqual(session_start.read_rules(path), "rule ✓\n")

    def test_large_rules_are_cut_on_byte_boundary_with_visible_notice(self) -> None:
        path = self.tmp / "AGENTS.md"
        body = ("x" * 95_999) + ("é" * 10_000)  # byte 96_000 falls inside a 2-byte character
        path.write_text(body, encoding="utf-8")
        total = len(body.encode("utf-8"))
        err = io.StringIO()
        with redirect_stderr(err):
            text = session_start.read_rules(path)
        line = f"[steak-antigravity] rules truncated: 95999 of {total} bytes shown; read {path} for the rest"
        self.assertTrue(text.endswith("\n\n" + line))
        self.assertIn(line, err.getvalue())
        shown = text[: -len("\n\n" + line)]
        self.assertEqual(len(shown.encode("utf-8")), 95_999)
        self.assertNotIn("�", shown)
        self.assertEqual(session_start.MAX_RULES_BYTES, 96_000)


class TestSessionStartHook(TmpCase):
    def test_injects_rules_work_rules_and_memory_in_one_run(self) -> None:
        home = self.tmp / "home"
        (home / ".ultraterm/memory/.retex").mkdir(parents=True)
        retex = self.tmp / "retex"
        retex.write_text("#!/bin/sh\nprintf '## UltraTerm memory\\n\\n- [global/y] be brief\\n'\n")
        retex.chmod(0o755)
        pi_dir = self.tmp / "pi"
        pi_dir.mkdir()
        (pi_dir / "AGENTS.md").write_text("# Rules\nx" + "é" * 60_000, encoding="utf-8")  # byte 96_000 splits an é
        env = clean_env(HOME=str(home), PLUGIN_DATA=str(self.data), PI_CODING_AGENT_DIR=str(pi_dir), RETEX_BIN=str(retex))
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "scripts/session_start.py")],
            input=json.dumps({"conversationId": CONV, "cwd": str(self.tmp)}),
            text=True, capture_output=True, env=env, check=True, timeout=30,
        )
        steps = [s["systemMessage"]["systemMessage"] for s in json.loads(res.stdout)["injectSteps"]]
        self.assertIn("rules truncated: 95999 of 120009 bytes shown", steps[0])
        self.assertIn("rules truncated", res.stderr)
        self.assertTrue(steps[1].startswith("Work rules:"))
        self.assertIn(parity.FILE_RULE, steps[1])
        self.assertTrue(steps[2].startswith("<ultraterm-memory>\n## UltraTerm memory\n\n- [global/y] be brief"))

        env_off = {**env, "STEAK_ANTIGRAVITY_WORK_RULES": "off", "STEAK_ANTIGRAVITY_WRITE_GUARD": "off", "STEAK_ANTIGRAVITY_MEMORY": "off"}
        res_off = subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "scripts/session_start.py")],
            input=json.dumps({"conversationId": CONV, "cwd": str(self.tmp)}),
            text=True, capture_output=True, env=env_off, check=True, timeout=30,
        )
        self.assertEqual(len(json.loads(res_off.stdout)["injectSteps"]), 1)

    def test_session_start_fails_open_without_parity_helper(self) -> None:
        copy = self.tmp / "plugin"
        shutil.copytree(ROOT / "lib", copy / "lib")
        shutil.copytree(ROOT / "scripts", copy / "scripts")
        (copy / "lib/parity.py").unlink()
        env = clean_env(HOME=str(self.tmp / "home"), PLUGIN_DATA=str(self.data))
        for script, args in (("session_start.py", []), ("ui_transcript_sync.py", ["--event", "post-tool"]), ("ui_transcript_sync.py", ["--event", "pre-invocation"])):
            res = subprocess.run(
                [sys.executable, "-I", "-B", str(copy / "scripts" / script), *args],
                input=json.dumps(post_tool("read_file", {"Path": "/x"})),
                text=True, capture_output=True, env=env, check=True, timeout=30,
            )
            json.loads(res.stdout)
            self.assertIn("lib/parity.py unavailable", res.stderr)
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(copy / "scripts/write_requires_read.py")],
            input=json.dumps(post_tool("write_file", {"Path": str(ROOT / "README.md")})),
            text=True, capture_output=True, env=env, check=True, timeout=30,
        )
        self.assertEqual(json.loads(res.stdout), {"decision": "allow"})
        self.assertIn("write-requires-read guard skipped", res.stderr)


class TestDelegationNudge(TmpCase):
    def run_calls(self, count: int, name: str = "run_command", args: dict | None = None, env: dict | None = None) -> None:
        for _ in range(count):
            parity.record_post_tool(post_tool(name, args), env=env or {}, data_dir=self.data)

    def messages(self, env: dict | None = None, **kwargs) -> list[str]:
        kwargs.setdefault("usap_ready", lambda: True)
        return parity.pre_invocation_messages(CONV, env=env or {}, data_dir=self.data, **kwargs)

    def test_nudges_once_after_threshold_and_rearms_after_another_full_threshold(self) -> None:
        self.run_calls(parity.DELEGATION_NUDGE_AFTER - 1)
        self.assertEqual(self.messages(), [])
        self.run_calls(1)
        self.assertEqual(self.messages(), [parity.DELEGATION_NUDGE_TEXT])
        self.assertEqual(self.messages(), [])
        self.run_calls(parity.DELEGATION_NUDGE_AFTER - 1)
        self.assertEqual(self.messages(), [])
        self.run_calls(1)
        self.assertEqual(self.messages(), [parity.DELEGATION_NUDGE_TEXT])
        self.assertIn("dispatch it now with ultraterm_subagents in one background wave", parity.DELEGATION_NUDGE_TEXT)
        st = os.stat(self.data / "parity" / f"{parity.conversation_key(CONV)}.json")
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(self.data / "parity").st_mode), 0o700)

    def test_usap_dispatch_and_native_swarm_reset_the_counter(self) -> None:
        for name, args in (
            ("call_mcp_tool", {"ServerName": "steak-antigravity_usap", "ToolName": "ultraterm_subagents"}),
            ("call_mcp_tool", {"ServerName": '"steak-antigravity_usap"', "ToolName": '"ultraterm_hub"'}),
            ("mcp_steak-antigravity_usap_ultraterm_subagents", {}),
            ("swarm", {}),
            ("swarm_wait", {}),
        ):
            with self.subTest(name=name, args=args):
                self.run_calls(parity.DELEGATION_NUDGE_AFTER - 1)
                self.run_calls(1, name, args)
                self.assertEqual(self.state()["serialCalls"], 0)
                self.run_calls(1)
                self.assertEqual(self.messages(), [])
                self.run_calls(parity.DELEGATION_NUDGE_AFTER)  # leave a pending nudge, then dispatch
                self.run_calls(1, name, args)
                self.assertEqual(self.messages(), [], "a dispatch before delivery cancels the pending nudge")
                self.run_calls(1, name, args)
        self.assertFalse(parity.is_usap_dispatch("call_mcp_tool", {"ToolName": "other_tool", "Prompt": "use ultraterm_subagents"}))
        self.assertFalse(parity.is_usap_dispatch("run_command", {"CommandLine": "echo ultraterm_subagents"}))

    def test_off_switch_writes_no_state_and_injects_nothing(self) -> None:
        env = {"STEAK_ANTIGRAVITY_DELEGATION_NUDGE": "off", "STEAK_ANTIGRAVITY_WRITE_GUARD": "off"}
        self.run_calls(parity.DELEGATION_NUDGE_AFTER + 1, env=env)
        self.assertFalse((self.data / "parity").exists())
        self.run_calls(parity.DELEGATION_NUDGE_AFTER)
        self.assertEqual(self.messages(env={"STEAK_PI_DELEGATION_NUDGE": "off"}), [])
        self.assertTrue(self.state()["nudgePending"], "a disabled nudge is left pending, not consumed")

    def test_child_conversations_and_missing_usap_runtime_suppress_the_nudge(self) -> None:
        self.run_calls(parity.DELEGATION_NUDGE_AFTER)
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(self.messages(is_child_conversation=lambda conv: True), [])
        self.assertIn("child conversation", err.getvalue())
        self.run_calls(parity.DELEGATION_NUDGE_AFTER)
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(self.messages(usap_ready=lambda: False), [])
        self.assertIn("USAP runtime unavailable", err.getvalue())
        self.assertFalse(self.state()["nudgePending"])

    def test_post_tool_runs_no_subprocess_and_stays_fast(self) -> None:
        target = self.tmp / "a.txt"
        target.write_text("a")
        with mock.patch("subprocess.Popen", side_effect=AssertionError("no subprocess")), mock.patch(
            "subprocess.run", side_effect=AssertionError("no subprocess")
        ):
            started = time.perf_counter()
            for i in range(100):
                parity.record_post_tool(post_tool("read_file", {"Path": str(target)}), env={}, data_dir=self.data)
                parity.record_post_tool(post_tool("run_command", {"CommandLine": f"cat {target}"}, cwd=str(self.tmp)), env={}, data_dir=self.data)
            per_call_ms = (time.perf_counter() - started) * 1000 / 200
        self.assertLess(per_call_ms, 25, f"PostToolUse parity work took {per_call_ms:.2f} ms per call")

    def test_end_to_end_post_tool_then_pre_invocation(self) -> None:
        env = clean_env(HOME=str(self.tmp / "home"), PLUGIN_DATA=str(self.data))
        for _ in range(parity.DELEGATION_NUDGE_AFTER):
            parity.record_post_tool(post_tool("run_command"), env={}, data_dir=self.data)
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "scripts/ui_transcript_sync.py"), "--event", "post-tool"],
            input=json.dumps(post_tool("run_command")), text=True, capture_output=True, env=env, check=True, timeout=30,
        )
        self.assertEqual(res.stdout.strip(), "{}")
        self.assertTrue(self.state()["nudgePending"])
        self.assertEqual(self.state()["serialCalls"], 1)


class TestRouteNotice(TmpCase):
    def write_notice(self, pid: int, text: str, at: float | None = None) -> Path:
        folder = self.data / "usap-route-notice"
        folder.mkdir(mode=0o700, exist_ok=True)
        path = folder / f"{pid}.json"
        path.write_text(json.dumps({"at": time.time() if at is None else at, "text": text}))
        os.chmod(path, 0o600)
        return path

    def messages(self, ancestors=lambda: [111, 4242]) -> list[str]:
        return parity.pre_invocation_messages(
            CONV,
            env={},
            data_dir=self.data,
            route_notice=lambda: parity.read_route_notice(self.data, ancestors),
        )

    def test_fresh_notice_injected_once_per_distinct_text(self) -> None:
        self.write_notice(4242, "[USAP routes] worker chain: tier-a up; tier-b COOLING until 14:00")
        self.assertEqual(self.messages(), ["[USAP routes] worker chain: tier-a up; tier-b COOLING until 14:00"])
        self.assertEqual(self.messages(), [])
        self.write_notice(4242, "[USAP routes] worker chain: tier-a up; tier-b up")
        self.assertEqual(self.messages(), ["[USAP routes] worker chain: tier-a up; tier-b up"])
        self.assertEqual(parity.pre_invocation_messages("other-conv", env={}, data_dir=self.data,
                         route_notice=lambda: parity.read_route_notice(self.data, lambda: [4242])),
                         ["[USAP routes] worker chain: tier-a up; tier-b up"])

    def test_stale_foreign_pid_symlink_and_missing_notices_inject_nothing(self) -> None:
        calls = []

        def ancestors():
            calls.append(1)
            return [4242]

        self.assertIsNone(parity.read_route_notice(self.data, ancestors))
        self.assertEqual(calls, [], "no notice folder: no process lookups")
        self.write_notice(4242, "stale", at=time.time() - 16 * 60)
        self.assertEqual(self.messages(), [])
        self.write_notice(4242, "millis", at=time.time() * 1000)
        self.assertEqual(parity.read_route_notice(self.data, lambda: [4242]), "millis")
        (self.data / "usap-route-notice" / "4242.json").unlink()
        self.write_notice(9999, "sibling session")
        self.assertEqual(self.messages(), [])
        target = self.tmp / "elsewhere.json"
        target.write_text(json.dumps({"at": time.time(), "text": "via symlink"}))
        (self.data / "usap-route-notice" / "4242.json").symlink_to(target)
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(self.messages(), [])
        self.assertIn("route notice", err.getvalue())

    def test_malformed_notice_is_named_and_control_characters_are_stripped(self) -> None:
        path = self.write_notice(4242, "x")
        path.write_text("[1, 2]")
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertIsNone(parity.read_route_notice(self.data, lambda: [4242]))
        self.assertIn("not a JSON object", err.getvalue())
        self.write_notice(4242, "line\x1b[31m one\nline two" + "y" * 5000)
        text = parity.read_route_notice(self.data, lambda: [4242])
        self.assertTrue(text.startswith("line[31m one\nline two"))
        self.assertEqual(len(text), parity.ROUTE_NOTICE_MAX_CHARS)

    def test_pre_invocation_hook_injects_notice_for_ancestor_pid(self) -> None:
        self.write_notice(os.getpid(), "[USAP routes] all routes up")
        env = clean_env(HOME=str(self.tmp / "home"), PLUGIN_DATA=str(self.data))
        payload = json.dumps({"conversationId": CONV, "cwd": str(self.tmp)})
        cmd = [sys.executable, "-I", "-B", str(ROOT / "scripts/ui_transcript_sync.py"), "--event", "pre-invocation"]
        first = json.loads(subprocess.run(cmd, input=payload, text=True, capture_output=True, env=env, check=True, timeout=30).stdout)
        self.assertEqual([s["systemMessage"]["systemMessage"] for s in first["injectSteps"]], ["[USAP routes] all routes up"])
        second = json.loads(subprocess.run(cmd, input=payload, text=True, capture_output=True, env=env, check=True, timeout=30).stdout)
        self.assertEqual(second["injectSteps"], [])


class TestWriteRequiresRead(TmpCase):
    def setUp(self) -> None:
        super().setUp()
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        self.existing = self.repo / "existing.py"
        self.existing.write_text("print('keep me')\n")

    def decide(self, name: str, path: str, env: dict | None = None, conv: str = CONV) -> dict:
        return parity.evaluate_write(post_tool(name, {"TargetFile": path, "CodeContent": "x"}, cwd=str(self.repo), conv=conv), env=env or {}, data_dir=self.data)

    def record(self, name: str, args: dict, **extra) -> None:
        parity.record_post_tool(post_tool(name, args, cwd=str(self.repo), **extra), env={}, data_dir=self.data)

    def test_denies_overwrite_of_unread_existing_file_and_allows_new_files(self) -> None:
        denied = self.decide("write_to_file", str(self.existing))
        self.assertEqual(denied["decision"], "deny")
        self.assertIn(f"{self.existing} already exists and has not been read in this conversation", denied["reason"])
        self.assertIn("Read it first (read_file)", denied["reason"])
        self.assertEqual(self.decide("write_file", "existing.py")["decision"], "deny", "relative paths resolve against cwd")
        self.assertEqual(self.decide("write_to_file", str(self.repo / "new.py")), {"decision": "allow"})
        for edit_tool in ("edit_file", "replace_file_content", "multi_replace_file_content"):
            self.assertEqual(self.decide(edit_tool, str(self.existing)), {"decision": "allow"})

    def test_reads_writes_and_contents_printing_commands_count_as_read(self) -> None:
        self.record("read_file", {"AbsolutePath": str(self.existing)})
        self.assertEqual(self.decide("write_to_file", str(self.existing)), {"decision": "allow"})
        self.assertEqual(self.decide("write_to_file", str(self.existing), conv="other-conv")["decision"], "deny")

        second = self.repo / "second.py"
        second.write_text("x")
        self.record("replace_file_content", {"TargetFile": '"' + str(second) + '"'})
        self.assertEqual(self.decide("write_file", str(second)), {"decision": "allow"})

        third = self.repo / "third.md"
        third.write_text("x")
        self.record("run_command", {"CommandLine": "ls third.md", "Cwd": str(self.repo)})
        self.assertEqual(self.decide("write_file", str(third))["decision"], "deny", "listing is not reading")
        self.record("run_command", {"CommandLine": "cat third.md", "Cwd": str(self.repo)}, error="exit status 1")
        self.assertEqual(self.decide("write_file", str(third))["decision"], "deny", "a failed command is not reading")
        self.record("run_command", {"CommandLine": "head -n 5 *.md | tail -1", "Cwd": str(self.repo)})
        self.assertEqual(self.decide("write_file", str(third)), {"decision": "allow"})

        fourth = self.repo / "fourth.txt"
        fourth.write_text("x")
        self.record("read_file", {"Unexpected": str(fourth)})
        self.assertEqual(self.decide("write_file", str(fourth)), {"decision": "allow"}, "read path under an unknown key")
        self.record("read_file", {"Path": str(self.repo / "fifth.txt")}, error="not found")
        self.assertNotIn(str(self.repo / "fifth.txt"), self.state().get("known", []))

    def test_symlinked_paths_normalise_to_realpath(self) -> None:
        link = self.tmp / "link-repo"
        link.symlink_to(self.repo)
        self.record("read_file", {"Path": str(link / "existing.py")})
        self.assertEqual(self.decide("write_file", str(self.existing)), {"decision": "allow"})

    def test_off_switch_missing_conversation_and_bounded_state(self) -> None:
        self.assertEqual(self.decide("write_file", str(self.existing), env={"STEAK_ANTIGRAVITY_WRITE_GUARD": "off"}), {"decision": "allow"})
        self.assertEqual(self.decide("write_file", str(self.existing), env={"STEAK_PI_WRITE_GUARD": "off"}), {"decision": "allow"})
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(self.decide("write_file", str(self.existing), conv=""), {"decision": "allow"})
        self.assertIn("no conversationId", err.getvalue())
        for i in range(parity.MAX_KNOWN_FILES + 20):
            p = self.repo / f"f{i}.txt"
            self.record("write_to_file", {"TargetFile": str(p)})
        known = self.state()["known"]
        self.assertEqual(len(known), parity.MAX_KNOWN_FILES)
        self.assertEqual(known[-1], str(self.repo / f"f{parity.MAX_KNOWN_FILES + 19}.txt"))

    def test_hooks_json_runs_both_guards_in_order_end_to_end(self) -> None:
        hooks = json.loads((ROOT / "hooks.json").read_text())
        rule = hooks["steak-antigravity-guards"]["PreToolUse"][0]
        self.assertEqual(rule["matcher"], "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content")
        commands = [h["command"] for h in rule["hooks"]]
        self.assertIn("owned_paths_guard.py", commands[0])
        self.assertIn("write_requires_read.py", commands[1])
        self.assertTrue(all(h["timeout"] <= 5 for h in rule["hooks"]))
        env = clean_env(HOME=str(self.tmp / "home"), PLUGIN_DATA=str(self.data), PLUGIN_ROOT=str(ROOT))
        payload = post_tool("write_file", {"Path": str(self.existing)}, cwd=str(self.repo))

        def run(cmd: str, data: dict) -> dict:
            res = subprocess.run(["/bin/sh", "-c", cmd], input=json.dumps(data), text=True, capture_output=True, env=env, check=True, timeout=30)
            return json.loads(res.stdout or "{}")

        self.assertEqual(run(commands[0], payload), {"decision": "allow"})
        self.assertEqual(run(commands[1], payload)["decision"], "deny")
        post_cmd = next(
            h["command"]
            for r in hooks["steak-antigravity-verify"]["PostToolUse"]
            if r["matcher"] == "*"
            for h in r["hooks"]
        )
        run(post_cmd, post_tool("view_file", {"AbsolutePath": str(self.existing)}, cwd=str(self.repo)))
        self.assertEqual(run(commands[1], payload), {"decision": "allow"})


class TestStateSweep(TmpCase):
    def test_idle_state_locks_and_crashed_temps_are_swept(self) -> None:
        parity.record_post_tool(post_tool("run_command"), env={}, data_dir=self.data)
        parity.record_post_tool(post_tool("run_command", conv="fresh"), env={}, data_dir=self.data)
        base = self.data / "parity"
        old_key = parity.conversation_key(CONV)
        tmp_file = base / f".{old_key}.json.1.2.tmp"
        tmp_file.write_text("{}")
        foreign = base / "notes.txt"
        foreign.write_text("keep")
        old = time.time() - 8 * 24 * 3600
        for path in (base / f"{old_key}.json", base / f"{old_key}.lock", tmp_file, foreign):
            os.utime(path, (old, old))
        removed = parity.sweep_stale_state(self.data)
        self.assertEqual(removed, 3)
        self.assertFalse((base / f"{old_key}.json").exists())
        self.assertTrue((base / f"{parity.conversation_key('fresh')}.json").exists())
        self.assertTrue(foreign.exists())

    def test_unsafe_state_folder_is_refused_with_named_cause(self) -> None:
        (self.data / "parity").mkdir(mode=0o777)
        os.chmod(self.data / "parity", 0o777)
        err = io.StringIO()
        with redirect_stderr(err):
            parity.record_post_tool(post_tool("run_command"), env={}, data_dir=self.data)
        self.assertIn("parity state folder unsafe", err.getvalue())
        self.assertEqual(list((self.data / "parity").iterdir()), [])


class TestUsapSkillAndBundle(unittest.TestCase):
    def test_skill_is_written_for_antigravity_and_provider_neutral(self) -> None:
        text = (ROOT / "skills/ultraterm-subagent-protocol/SKILL.md").read_text(encoding="utf-8")
        self.assertTrue(text.startswith("---\nname: ultraterm-subagent-protocol\n"))
        for needle in (
            "call_mcp_tool",
            "steak-antigravity_usap",
            "background",
            "3 minutes",
            "120",
            "steak-antigravity usap-wait <runId>",
            "routeReason",
            "runId",
        ):
            self.assertIn(needle, text)
        self.assertIn(
            "`list`, `status`, `wait`, `cancel`, `send`, `redirect`, `inbox`, `resume`, `diagnose`, `routes`, `record-outcome`",
            " ".join(text.split()),
        )
        self.assertNotRegex(text, re.compile(r"`(?:abort|result)`"))
        for rx in (r"\bclaude\b", r"\bgemini\b", r"\bgpt-", r"\bopenai\b", r"\banthropic\b", r"\bdeepseek\b", r"\bqwen\b"):
            self.assertNotRegex(text, re.compile(rx, re.I))

    def test_release_scripts_require_and_verify_new_files(self) -> None:
        build = (ROOT / "scripts/build-release.sh").read_text()
        install_test = (ROOT / "scripts/test-install.sh").read_text()
        for rel in ("lib/parity.py", "scripts/write_requires_read.py", "skills/ultraterm-subagent-protocol/SKILL.md"):
            self.assertIn(rel, build)
            self.assertIn(rel, install_test)

    def test_docs_mention_new_behaviours(self) -> None:
        for rel in ("rules/AGENTS.md", "skills/steak-antigravity/SKILL.md"):
            text = (ROOT / rel).read_text(encoding="utf-8")
            for needle in ("STEAK_ANTIGRAVITY_WRITE_GUARD", "STEAK_ANTIGRAVITY_DELEGATION_NUDGE", "ultraterm-subagent-protocol"):
                self.assertIn(needle, text, f"{rel} must mention {needle}")
        privacy = (ROOT / "PRIVACY.md").read_text(encoding="utf-8")
        self.assertIn("parity/<conversation-hash>.json", privacy)
        self.assertIn("usap-route-notice/<pid>.json", privacy)


if __name__ == "__main__":
    unittest.main()
