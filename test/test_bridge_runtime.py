"""Tests for Pi runtime and Steak Pi resolution, mismatch reporting, and live bridge records."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))

import ut_common  # noqa: E402


def _load_cli_module():
    loader = importlib.machinery.SourceFileLoader("steak_antigravity_cli", str(ROOT / "bin/steak-antigravity"))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def _make_pi_runtime(home: Path, name: str, version: str = "1.0.4", *, include_sdk: bool = True) -> Path:
    runtime = home / ".ultraterm/runtime" / name
    pkg_dir = runtime / "node_modules/@earendil-works/pi-coding-agent"
    (pkg_dir / "dist").mkdir(parents=True, exist_ok=True)
    (runtime / "node_modules/.bin").mkdir(parents=True, exist_ok=True)
    (runtime / "node_modules/.bin/pi").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    (runtime / "node_modules/.bin/pi").chmod(0o755)
    (pkg_dir / "package.json").write_text(
        json.dumps({"name": "@earendil-works/pi-coding-agent", "version": version}),
        encoding="utf-8",
    )
    if include_sdk:
        (pkg_dir / "dist/index.js").write_text("export {};\n", encoding="utf-8")
    return runtime


def _make_steak_pi_package(root: Path, version: str = "0.47.1", *, include_policy: bool = True) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "package.json").write_text(
        json.dumps({"name": "steak-pi", "version": version}),
        encoding="utf-8",
    )
    if include_policy:
        ext = root / "extensions"
        ext.mkdir(parents=True, exist_ok=True)
        (ext / "model-route-policy.ts").write_text("export default function() {}\n", encoding="utf-8")
    return root


def _write_launcher(home: Path, pi_runtime: Path | str, steak_bundle: Path | str | None = None, *, mode: int = 0o700) -> Path:
    bin_dir = home / ".ultraterm/bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    launcher = bin_dir / "steak-pi"
    lines = ["#!/bin/sh", "# Managed by UltraTerm: steak-pi"]
    if steak_bundle is not None:
        lines.append(f"extension=$(node -e '' -- --ultraterm-resolve '{steak_bundle}/extensions/model-route-policy.ts')")
    lines.append(f"exec '{pi_runtime}/node_modules/.bin/pi' \"$@\"")
    launcher.write_text("\n".join(lines) + "\n", encoding="utf-8")
    launcher.chmod(mode)
    return launcher


def _write_active_pi(home: Path, runtime_name: str, version: str = "1.0.0") -> Path:
    rt = home / ".ultraterm/runtime"
    rt.mkdir(parents=True, exist_ok=True)
    path = rt / "active-pi.json"
    path.write_text(
        json.dumps({"schemaVersion": 1, "activeVersion": version, "runtime": runtime_name}),
        encoding="utf-8",
    )
    path.chmod(0o600)
    return path


class BridgeRuntimeResolutionTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="steak-agy-rt-")
        self.home = Path(self._tmp.name)
        self._env_backup = dict(os.environ)
        for key in ("STEAK_ANTIGRAVITY_PI_SDK", "ULTRATERM_STEAK_PI_ROOT", "HOMEBREW_PREFIX"):
            os.environ.pop(key, None)

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self._env_backup)
        self._tmp.cleanup()

    def test_launcher_wins_over_stale_active_pi_and_flags_mismatch(self) -> None:
        _make_pi_runtime(self.home, "pi-1.0.0", "1.0.0")
        rt_104 = _make_pi_runtime(self.home, "pi-1.0.4-ut-r1-abcdef", "1.0.4")
        _write_active_pi(self.home, "pi-1.0.0", "1.0.0")
        _write_launcher(self.home, rt_104)

        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_LAUNCHER)
        self.assertEqual(info["runtime"], "pi-1.0.4-ut-r1-abcdef")
        self.assertEqual(info["version"], "1.0.4")
        self.assertEqual(info["entry"], Path(os.path.realpath(rt_104)) / ut_common.PI_SDK_REL)
        self.assertEqual(info["launcherRuntime"], "pi-1.0.4-ut-r1-abcdef")
        self.assertEqual(info["activeRuntime"], "pi-1.0.0")
        self.assertTrue(info["mismatch"])
        self.assertEqual(info["errors"], [])

        cli = _load_cli_module()
        warnings = cli.runtime_warnings(info, [])
        self.assertTrue(any("PiRuntimeMismatch:" in w and "pi-1.0.0" in w and "pi-1.0.4-ut-r1-abcdef" in w for w in warnings))

    def test_matching_launcher_and_active_pi_report_no_mismatch(self) -> None:
        rt_104 = _make_pi_runtime(self.home, "pi-1.0.4-ut-r1-abcdef", "1.0.4")
        _write_active_pi(self.home, "pi-1.0.4-ut-r1-abcdef", "1.0.4")
        _write_launcher(self.home, rt_104)

        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_LAUNCHER)
        self.assertEqual(info["version"], "1.0.4")
        self.assertFalse(info["mismatch"])
        self.assertEqual(info["errors"], [])

    def test_falls_back_to_active_pi_when_launcher_missing_or_invalid(self) -> None:
        rt_100 = _make_pi_runtime(self.home, "pi-1.0.0", "1.0.0")
        _write_active_pi(self.home, "pi-1.0.0", "1.0.0")

        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertEqual(info["runtime"], "pi-1.0.0")
        self.assertEqual(info["version"], "1.0.0")
        self.assertFalse(info["mismatch"])

        # Launcher pointing to a missing runtime falls back to active-pi.json with an error recorded.
        _write_launcher(self.home, self.home / ".ultraterm/runtime/pi-9.9.9-missing")
        info2 = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info2["source"], ut_common.SOURCE_ACTIVE)
        self.assertEqual(info2["entry"], Path(os.path.realpath(rt_100)) / ut_common.PI_SDK_REL)
        self.assertTrue(any("PiLauncherRuntimeRejected:" in e for e in info2["errors"]))

    def test_hostile_symlinked_and_out_of_tree_paths_are_rejected(self) -> None:
        rt_good = _make_pi_runtime(self.home, "pi-1.0.0", "1.0.0")
        _write_active_pi(self.home, "pi-1.0.0", "1.0.0")

        # 1. Out-of-tree directory even if named pi-*
        outside = self.home / "outside/pi-evil"
        (outside / "node_modules/@earendil-works/pi-coding-agent/dist").mkdir(parents=True)
        (outside / "node_modules/@earendil-works/pi-coding-agent/dist/index.js").write_text("", encoding="utf-8")
        _write_launcher(self.home, outside)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("PiLauncherRuntimeRejected:" in e and "outside" in e for e in info["errors"]))

        # 2. Symlink inside ~/.ultraterm/runtime pointing outside
        link_rt = self.home / ".ultraterm/runtime/pi-link"
        link_rt.symlink_to(outside)
        _write_launcher(self.home, link_rt)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("symlink" in e for e in info["errors"]))

        # 3. Traversal with '..'
        _write_launcher(self.home, f"{self.home}/.ultraterm/runtime/../outside/pi-evil")
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any(".." in e for e in info["errors"]))

        # 4. Symlinked SDK index.js escaping runtime directory
        escape_rt = _make_pi_runtime(self.home, "pi-1.0.4-escape", "1.0.4", include_sdk=False)
        escape_target = self.home / "outside/evil.js"
        escape_target.write_text("export {};\n", encoding="utf-8")
        (escape_rt / ut_common.PI_SDK_REL).symlink_to(escape_target)
        _write_launcher(self.home, escape_rt)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("PiLauncherRuntimeRejected:" in e for e in info["errors"]))

        # 5. Group-writable launcher script refused
        _write_launcher(self.home, rt_good, mode=0o775)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("PiLauncherUnreadable:" in e and "writable" in e for e in info["errors"]))

        # 6. Non-pi-* directory inside runtime refused
        non_pi = self.home / ".ultraterm/runtime/other-1.0.4"
        (non_pi / "node_modules/@earendil-works/pi-coding-agent/dist").mkdir(parents=True)
        (non_pi / "node_modules/@earendil-works/pi-coding-agent/dist/index.js").write_text("", encoding="utf-8")
        _write_launcher(self.home, non_pi)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("not a pi-* runtime" in e for e in info["errors"]))

        # 7. Symlinked launcher itself refused
        real_script = self.home / "outside/launcher.sh"
        real_script.write_text(f"#!/bin/sh\nexec '{rt_good}/node_modules/.bin/pi'\n", encoding="utf-8")
        launcher = self.home / ".ultraterm/bin/steak-pi"
        launcher.unlink()
        launcher.symlink_to(real_script)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ACTIVE)
        self.assertTrue(any("PiLauncherUnreadable:" in e for e in info["errors"]))

    def test_env_override_accepts_file_or_runtime_dir_and_rejects_bad_path(self) -> None:
        custom = self.home / "custom-pi"
        pkg_dir = custom / "node_modules/@earendil-works/pi-coding-agent"
        (pkg_dir / "dist").mkdir(parents=True)
        (pkg_dir / "package.json").write_text(json.dumps({"version": "2.0.0"}), encoding="utf-8")
        sdk_file = pkg_dir / "dist/index.js"
        sdk_file.write_text("export {};\n", encoding="utf-8")

        os.environ[ut_common.PI_SDK_ENV] = str(sdk_file)
        info = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info["source"], ut_common.SOURCE_ENV)
        self.assertEqual(info["entry"], sdk_file)
        self.assertEqual(info["version"], "2.0.0")

        os.environ[ut_common.PI_SDK_ENV] = str(custom)
        info_dir = ut_common.resolve_pi_sdk(self.home)
        self.assertEqual(info_dir["source"], ut_common.SOURCE_ENV)
        self.assertEqual(info_dir["entry"], sdk_file)
        self.assertEqual(info_dir["version"], "2.0.0")

        os.environ[ut_common.PI_SDK_ENV] = str(self.home / "nonexistent/index.js")
        info_bad = ut_common.resolve_pi_sdk(self.home)
        self.assertIsNone(info_bad["entry"])
        self.assertTrue(any("PiSdkOverrideInvalid:" in e for e in info_bad["errors"]))

    def test_resolve_steak_pi_follows_launcher_bundle_and_explicit_pins(self) -> None:
        rt_104 = _make_pi_runtime(self.home, "pi-1.0.4-ut-r1-abcdef", "1.0.4")
        bundled = _make_steak_pi_package(
            self.home / ".ultraterm/runtime/steak-pi-bundle-abc/node_modules/steak-pi",
            "0.47.1",
        )
        _write_launcher(self.home, rt_104, steak_bundle=bundled)

        # No settings pins and no newer brew -> launcher bundle wins.
        os.environ["HOMEBREW_PREFIX"] = str(self.home / "empty-brew")
        info = ut_common.resolve_steak_pi(self.home)
        self.assertEqual(info["root"], Path(os.path.realpath(bundled)))
        self.assertEqual(info["source"], "steak-pi launcher bundle")
        self.assertEqual(info["version"], "0.47.1")

        # Explicit external pin in settings.json wins over launcher bundle (same major).
        external = _make_steak_pi_package(self.home / "dev/steak-pi", "0.47.2")
        settings_dir = self.home / ".pi/agent"
        settings_dir.mkdir(parents=True, exist_ok=True)
        (settings_dir / "settings.json").write_text(
            json.dumps({"packages": [str(external)]}),
            encoding="utf-8",
        )
        info_pin = ut_common.resolve_steak_pi(self.home)
        self.assertEqual(info_pin["root"], Path(os.path.realpath(external)))
        self.assertEqual(info_pin["source"], "settings.json package")
        self.assertEqual(info_pin["version"], "0.47.2")

        # ULTRATERM_STEAK_PI_ROOT overrides everything.
        override_pkg = _make_steak_pi_package(self.home / "override/steak-pi", "0.48.0")
        os.environ["ULTRATERM_STEAK_PI_ROOT"] = str(override_pkg)
        info_ov = ut_common.resolve_steak_pi(self.home)
        self.assertEqual(info_ov["root"], override_pkg.resolve())
        self.assertEqual(info_ov["source"], "ULTRATERM_STEAK_PI_ROOT")

    def test_live_usap_bridges_detects_stale_and_ignores_dead_pids(self) -> None:
        data_dir = self.home / "plugin-data"
        bridge_dir = data_dir / ut_common.BRIDGE_STATE_DIR
        bridge_dir.mkdir(parents=True, mode=0o700)

        plugin_dir = self.home / "plugin"
        plugin_dir.mkdir(parents=True)
        (plugin_dir / "plugin.json").write_text(json.dumps({"name": "steak-antigravity", "version": "0.5.3"}), encoding="utf-8")

        live_pid = os.getpid()
        stale_file = bridge_dir / f"{live_pid}.json"
        stale_file.write_text(
            json.dumps({
                "bridgePid": live_pid,
                "parentPid": 99999,
                "version": "0.5.2",
                "startedAt": int(time.time()),
                "pluginRoot": str(plugin_dir),
            }),
            encoding="utf-8",
        )
        stale_file.chmod(0o600)

        dead_file = bridge_dir / "99999999.json"
        dead_file.write_text(
            json.dumps({
                "bridgePid": 99999999,
                "parentPid": 1,
                "version": "0.5.1",
                "startedAt": int(time.time()),
                "pluginRoot": str(plugin_dir),
            }),
            encoding="utf-8",
        )
        dead_file.chmod(0o600)

        with mock.patch.object(ut_common, "_pid_is_node", side_effect=lambda p: p == live_pid):
            bridges = ut_common.live_usap_bridges(data_dir)
        self.assertEqual(len(bridges), 1)
        self.assertEqual(bridges[0]["pid"], live_pid)
        self.assertEqual(bridges[0]["version"], "0.5.2")
        self.assertEqual(bridges[0]["installedVersion"], "0.5.3")
        self.assertTrue(bridges[0]["stale"])

        cli = _load_cli_module()
        warnings = cli.runtime_warnings({"mismatch": False, "errors": []}, bridges)
        self.assertEqual(len(warnings), 1)
        self.assertIn("StaleBridge:", warnings[0])
        self.assertIn("0.5.2", warnings[0])
        self.assertIn("0.5.3", warnings[0])
        self.assertIn("/new", warnings[0])

    def test_doctor_reports_sdk_source_version_and_mismatch_warning(self) -> None:
        _make_pi_runtime(self.home, "pi-1.0.0", "1.0.0")
        rt_104 = _make_pi_runtime(self.home, "pi-1.0.4-ut-r1-abcdef", "1.0.4")
        bundled = _make_steak_pi_package(
            self.home / ".ultraterm/runtime/steak-pi-bundle-abc/node_modules/steak-pi",
            "0.47.1",
        )
        _write_active_pi(self.home, "pi-1.0.0", "1.0.0")
        _write_launcher(self.home, rt_104, steak_bundle=bundled)

        env = dict(os.environ)
        env["HOME"] = str(self.home)
        env["HOMEBREW_PREFIX"] = str(self.home / "empty-brew")
        env["STEAK_ANTIGRAVITY_NO_UPDATE_CHECK"] = "1"
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "bin/steak-antigravity"), "doctor"],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )
        report = json.loads(res.stdout)
        self.assertEqual(report["piSdkSource"], ut_common.SOURCE_LAUNCHER)
        self.assertEqual(report["piSdkVersion"], "1.0.4")
        self.assertTrue(report["piRuntime"]["mismatch"])
        self.assertEqual(report["piRuntime"]["launcher"], "pi-1.0.4-ut-r1-abcdef")
        self.assertEqual(report["piRuntime"]["activePiJson"], "pi-1.0.0")
        self.assertEqual(report["steakPiVersion"], "0.47.1")
        self.assertIn("PiRuntimeMismatch:", res.stderr)


if __name__ == "__main__":
    unittest.main()
