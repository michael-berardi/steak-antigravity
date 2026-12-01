"""Shared helpers for Steak Antigravity (Antigravity CLI plugin for UltraTerm & Steak Pi).

Provider-neutral: carries no hardcoded model names, provider preferences, or
operator-specific paths. All configuration resolves from standard UltraTerm,
Pi, Steak Pi, and Antigravity locations or explicit environment overrides.
"""
from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

HOME = Path.home()
UTP = HOME / ".ultraterm/bin/utp"
RETEX = HOME / ".ultraterm/bin/retex"
PI_AGENT_DIR = Path(os.environ.get("PI_CODING_AGENT_DIR") or (HOME / ".pi/agent")).expanduser()
SHARED_SKILLS = HOME / ".config/agents/skills"
SESSION_NAME = re.compile(r"^ultraterm-matrix-([1-9][0-9]{0,7})$")
AGENT_SESSION_NAME = re.compile(r"^ultraterm-agent-[0-9a-f]{12}$")
PANE_ID = re.compile(r"^%[0-9]+$")
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.I)

_pinned_socket: str | None = None

# Bounded lifetime for idle plugin-owned local state (verify notes/counters, UI cursors).
LOCAL_DATA_MAX_AGE_SECONDS = 7 * 24 * 3600
# Kept as the note-specific alias used by the verify and UI-notice paths.
PENDING_NOTE_MAX_AGE_SECONDS = LOCAL_DATA_MAX_AGE_SECONDS


def plugin_data_dir() -> Path:
    configured = os.environ.get("PLUGIN_DATA", "").strip()
    if configured:
        return Path(configured).expanduser()
    return HOME / ".steak-antigravity/data"


def run(args: list[str], timeout: float = 2.0) -> subprocess.CompletedProcess | None:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.SubprocessError):
        return None


def tmux_binary() -> str:
    return os.environ.get("TMUX_BIN") or "tmux"


def tmux_command(*args: str) -> list[str]:
    pin = ["-S", _pinned_socket, "-f", "/dev/null"] if _pinned_socket else []
    return [tmux_binary(), *pin, *args]


def is_ancestor(pid: int, depth: int = 16) -> bool:
    current = os.getpid()
    for _ in range(depth):
        result = run(["ps", "-o", "ppid=", "-p", str(current)])
        if not result or result.returncode != 0 or not result.stdout.strip().isdigit():
            return False
        current = int(result.stdout.strip())
        if current == pid:
            return True
        if current <= 1:
            return False
    return False


def pane_from_session() -> tuple[str | None, str]:
    session = os.environ.get("ULTRATERM_TMUX_SESSION", "")
    socket_path = os.environ.get("ULTRATERM_TMUX_SOCKET", "")
    if not (SESSION_NAME.fullmatch(session) or AGENT_SESSION_NAME.fullmatch(session)):
        return None, f"ULTRATERM_TMUX_SESSION {session!r} is not an UltraTerm session name"
    if not socket_path.startswith("/") or "\0" in socket_path:
        return None, "ULTRATERM_TMUX_SOCKET is not an absolute path"
    try:
        info = os.lstat(socket_path)
    except OSError as error:
        return None, f"ULTRATERM_TMUX_SOCKET unreadable ({error.strerror or error})"
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        return None, "ULTRATERM_TMUX_SOCKET is not a unix socket owned by this user"
    result = run(
        [
            tmux_binary(),
            "-S",
            socket_path,
            "-f",
            "/dev/null",
            "list-panes",
            "-s",
            "-t",
            f"={session}:",
            "-F",
            "#{session_name}|#{pane_id}|#{pane_pid}|#{pane_dead}",
        ],
        timeout=1.5,
    )
    if not result or result.returncode != 0:
        return None, f"tmux could not list panes of session {session}"
    rows = [line.split("|") for line in result.stdout.splitlines() if line]
    if len(rows) != 1:
        return None, f"session {session} has {len(rows)} panes"
    fields = rows[0]
    if len(fields) != 4 or fields[0] != session or not PANE_ID.fullmatch(fields[1]) or not fields[2].isdigit():
        return None, "unexpected tmux pane record"
    if fields[3] != "0":
        return None, f"pane of session {session} is dead"
    if not is_ancestor(int(fields[2])):
        return None, f"pane {fields[1]} is not an ancestor of this process"
    return fields[1], ""


def resolve_pane() -> str | None:
    global _pinned_socket
    pane = os.environ.get("TMUX_PANE", "")
    if pane:
        return pane if PANE_ID.fullmatch(pane) else None
    if not (os.environ.get("ULTRATERM_TMUX_SOCKET") and os.environ.get("ULTRATERM_TMUX_SESSION")):
        return None
    pane, _ = pane_from_session()
    if pane is not None:
        _pinned_socket = os.environ["ULTRATERM_TMUX_SOCKET"]
    return pane


def pane_session() -> dict | None:
    pane = resolve_pane()
    if not pane:
        return None
    result = run(
        tmux_command(
            "display-message",
            "-p",
            "-t",
            pane,
            "#{session_name}\t#{pane_id}\t#{pane_tty}\t#{session_attached}",
        )
    )
    if not result or result.returncode != 0:
        return None
    parts = result.stdout.rstrip("\n").split("\t")
    if len(parts) != 4 or parts[1] != pane:
        return None
    match = SESSION_NAME.match(parts[0])
    return {
        "tmuxSession": parts[0],
        "pane": pane,
        "tty": parts[2],
        "attachedClients": int(parts[3]) if parts[3].isdigit() else 0,
        "slot": int(match.group(1)) if match else None,
    }


def utp_terminals() -> list[dict] | None:
    if not os.access(UTP, os.X_OK):
        return None
    result = run([str(UTP), "list"], timeout=3.0)
    if not result or result.returncode != 0:
        return None
    rows = []
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 5 and parts[0].isdigit() and UUID_RE.match(parts[4]):
            rows.append(
                {
                    "slot": int(parts[0]),
                    "title": parts[1],
                    "harness": parts[2],
                    "profile": parts[3],
                    "terminalId": parts[4],
                }
            )
    return rows


def terminal_identity() -> dict:
    pane = pane_session()
    identity: dict = {
        "insideUltraTerm": pane is not None and pane["slot"] is not None,
        "launchSlotEnv": os.environ.get("ULTRATERM_SLOT"),
        "harness": os.environ.get("ULTRATERM_HARNESS_ID"),
        "launchProfile": os.environ.get("ULTRATERM_HARNESS_PROFILE"),
    }
    if not pane:
        return identity
    identity.update(pane)
    rows = utp_terminals()
    if rows is None:
        identity["appCatalog"] = "unavailable"
        return identity
    row = next((r for r in rows if r["slot"] == pane["slot"]), None)
    if row is None:
        identity["appCatalog"] = "not listed"
    else:
        identity["appCatalog"] = "listed"
        identity["terminalId"] = row["terminalId"]
        identity["catalogHarness"] = row["harness"]
        identity["catalogProfile"] = row["profile"]
    return identity


# -- Pi runtime and Steak Pi resolution ------------------------------------------------
# The USAP bridge must load the same Pi SDK and Steak Pi package the managed
# `~/.ultraterm/bin/steak-pi` launcher runs: hosted Steak Pi releases are verified only on
# the runtime that launcher names, and `active-pi.json` can lag behind it.

PI_SDK_ENV = "STEAK_ANTIGRAVITY_PI_SDK"
PI_SDK_REL = Path("node_modules/@earendil-works/pi-coding-agent/dist/index.js")
PI_PACKAGE_REL = Path("node_modules/@earendil-works/pi-coding-agent/package.json")
LAUNCHER_MAX_BYTES = 256 * 1024
SOURCE_ENV = PI_SDK_ENV
SOURCE_LAUNCHER = "steak-pi launcher"
SOURCE_ACTIVE = "active-pi.json"
# The runtime a launcher execs: '<runtime-root>/<runtime>/node_modules/.bin/pi' (quoted or bare).
_LAUNCHER_PI_RE = re.compile(r"""(?:'|"|(?<=\s)|^)(/[^'"\s\0]+?)/node_modules/\.bin/pi(?=['"\s]|$)""", re.M)
# The bundled Steak Pi a launcher passes to its resolver: --ultraterm-resolve '<root>'.
_LAUNCHER_BUNDLE_RE = re.compile(r"""--ultraterm-resolve\s+(?:'([^'\n\0]+)'|"([^"\n\0]+)")""")
_STABLE_VERSION_RE = re.compile(r"^([0-9]+)\.([0-9]+)\.([0-9]+)$")
_GIT_SOURCE_RE = re.compile(r"^(?:git:)?(?:https://)?github\.com/([A-Za-z0-9._-]+)/steak-pi(?:\.git)?(?:@\S+)?$")
_NPM_SOURCE_RE = re.compile(r"^npm:steak-pi(?:@\S+)?$")


def _runtime_root(home: Path | None = None) -> Path:
    return (home or HOME) / ".ultraterm/runtime"


def _home_of(home: Path | None) -> Path:
    return home or HOME


def _read_small_text(path: Path, limit: int = LAUNCHER_MAX_BYTES) -> str:
    """Read a regular, user-owned, not group/world-writable file of at most `limit` bytes."""
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise OSError(f"{path} is not a regular file")
    if st.st_uid != os.getuid():
        raise OSError(f"{path} is not owned by this user")
    if st.st_mode & 0o022:
        raise OSError(f"{path} is group- or world-writable")
    if st.st_size > limit:
        raise OSError(f"{path} is larger than {limit} bytes")
    with open(path, "rb") as handle:
        return handle.read(limit + 1).decode("utf-8", "replace")


def _stable_version(value: object) -> tuple[int, int, int] | None:
    match = _STABLE_VERSION_RE.fullmatch(value.strip()) if isinstance(value, str) else None
    return (int(match[1]), int(match[2]), int(match[3])) if match else None


def _package_version(path: Path) -> str | None:
    try:
        version = json.loads(path.read_text(encoding="utf-8")).get("version")
    except (OSError, ValueError, AttributeError):
        return None
    return version.strip() if isinstance(version, str) and version.strip() else None


def validate_pi_runtime(candidate: str | Path, home: Path | None = None) -> tuple[Path | None, str]:
    """A runtime directory is usable only when it is a real, user-owned directory directly
    inside ~/.ultraterm/runtime (after resolving symlinks) that holds the Pi SDK entry."""
    raw = str(candidate)
    if not raw or "\0" in raw or any(ord(ch) < 32 for ch in raw):
        return None, "runtime path is empty or has control characters"
    path = Path(raw)
    if not path.is_absolute() or ".." in path.parts:
        return None, f"runtime path {raw} is not an absolute path without '..'"
    if not path.name.startswith("pi-"):
        return None, f"runtime directory {path.name} is not a pi-* runtime"
    root = _runtime_root(home)
    try:
        real_root = Path(os.path.realpath(root))
        root_st = os.stat(real_root)
        st = os.lstat(path)
    except OSError as exc:
        return None, f"runtime {raw} is unreadable ({exc.strerror or exc})"
    if not stat.S_ISDIR(root_st.st_mode) or root_st.st_uid != os.getuid():
        return None, f"{root} is not a directory owned by this user"
    if stat.S_ISLNK(st.st_mode):
        return None, f"runtime {raw} is a symlink"
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        return None, f"runtime {raw} is not a directory owned by this user"
    real = Path(os.path.realpath(path))
    if real.parent != real_root:
        return None, f"runtime {raw} resolves outside {root}"
    entry = real / PI_SDK_REL
    try:
        entry_real = Path(os.path.realpath(entry))
        entry_st = os.stat(entry_real)
    except OSError:
        return None, f"runtime {raw} has no {PI_SDK_REL}"
    if not stat.S_ISREG(entry_st.st_mode) or real not in entry_real.parents:
        return None, f"runtime {raw} has no regular {PI_SDK_REL} inside it"
    return real, ""


def launcher_runtime(home: Path | None = None) -> tuple[str | None, str]:
    """The Pi runtime directory the managed steak-pi launcher execs (unvalidated), or why not."""
    launcher = _home_of(home) / ".ultraterm/bin/steak-pi"
    if not os.path.lexists(launcher):
        return None, f"{launcher} does not exist"
    try:
        text = _read_small_text(launcher)
    except OSError as exc:
        return None, f"cannot read {launcher}: {exc}"
    found: list[str] = []
    for match in _LAUNCHER_PI_RE.finditer(text):
        if match.group(1) not in found:
            found.append(match.group(1))
    if not found:
        return None, f"{launcher} names no <runtime>/node_modules/.bin/pi"
    if len(found) > 1:
        return None, f"{launcher} names {len(found)} different Pi runtimes"
    return found[0], ""


def resolve_pi_sdk(home: Path | None = None) -> dict:
    """Pick the Pi SDK entry: STEAK_ANTIGRAVITY_PI_SDK, else the runtime the steak-pi launcher
    runs, else active-pi.json. Reports the source, version, and any launcher/active mismatch."""
    root = _runtime_root(home)
    info: dict = {"entry": None, "source": None, "runtime": None, "version": None,
                  "launcherRuntime": None, "activeRuntime": None, "mismatch": False, "errors": []}

    raw_launcher, launcher_error = launcher_runtime(home)
    launcher_dir: Path | None = None
    if raw_launcher:
        info["launcherRuntime"] = Path(raw_launcher).name
        launcher_dir, why = validate_pi_runtime(raw_launcher, home)
        if not launcher_dir:
            info["errors"].append(f"PiLauncherRuntimeRejected: {why}")
    elif os.path.lexists(_home_of(home) / ".ultraterm/bin/steak-pi"):
        info["errors"].append(f"PiLauncherUnreadable: {launcher_error}")

    active_dir: Path | None = None
    active_path = root / "active-pi.json"
    try:
        active = json.loads(_read_small_text(active_path, 64 * 1024))
        runtime = active.get("runtime") if isinstance(active, dict) else None
        if isinstance(runtime, str) and runtime and "/" not in runtime and runtime not in (".", ".."):
            info["activeRuntime"] = runtime
            active_dir, why = validate_pi_runtime(root / runtime, home)
            if not active_dir:
                info["errors"].append(f"ActivePiRuntimeRejected: {why}")
        else:
            info["errors"].append(f"ActivePiRuntimeInvalid: {active_path} names no runtime directory")
    except FileNotFoundError:
        pass
    except (OSError, ValueError) as exc:
        info["errors"].append(f"ActivePiUnreadable: {active_path}: {exc}")

    if info["launcherRuntime"] and info["activeRuntime"] and info["launcherRuntime"] != info["activeRuntime"]:
        info["mismatch"] = True

    override = os.environ.get(PI_SDK_ENV, "").strip()
    if override:
        candidate = Path(override).expanduser()
        if candidate.is_dir():
            candidate = candidate / PI_SDK_REL
        if candidate.is_absolute() and candidate.is_file():
            info.update(entry=candidate, source=SOURCE_ENV, runtime=None)
            info["version"] = _package_version(candidate.parent.parent / "package.json")
        else:
            info["errors"].append(f"PiSdkOverrideInvalid: {PI_SDK_ENV}={override} is not a Pi SDK entry file or runtime directory")
        return info

    for chosen, source in ((launcher_dir, SOURCE_LAUNCHER), (active_dir, SOURCE_ACTIVE)):
        if chosen:
            info.update(entry=chosen / PI_SDK_REL, source=source, runtime=chosen.name,
                        version=_package_version(chosen / PI_PACKAGE_REL))
            return info
    if not info["errors"]:
        info["errors"].append(f"NoPiRuntime: neither ~/.ultraterm/bin/steak-pi nor {active_path} names a Pi runtime")
    return info


def pi_sdk_entry(home: Path | None = None) -> Path | None:
    return resolve_pi_sdk(home)["entry"]


def _steak_package(root: Path) -> tuple[str | None, str]:
    """(version, "") for a complete Steak Pi package root, else (None, why) — mirrors the
    managed launcher's own package check."""
    try:
        manifest = json.loads((root / "package.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return None, f"{root}/package.json unreadable ({exc})"
    if not isinstance(manifest, dict) or manifest.get("name") != "steak-pi":
        return None, f"{root} is not a steak-pi package"
    version = manifest.get("version")
    if not _stable_version(version):
        return None, f"{root} has no stable x.y.z version"
    if not (root / "extensions/model-route-policy.ts").is_file():
        return None, f"{root} is an incomplete Steak Pi package"
    return str(version), ""


def _inside(path: Path, root: Path) -> bool:
    try:
        rel = Path(os.path.realpath(path)).relative_to(Path(os.path.realpath(root)))
    except ValueError:
        return False
    return str(rel) not in ("", ".")


def _settings_pins(home: Path | None) -> tuple[list[dict], list[str]]:
    agent_dir = _home_of(home) / ".pi/agent" if home else PI_AGENT_DIR
    settings_path = agent_dir / "settings.json"
    errors: list[str] = []
    try:
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return [], errors
    except (OSError, ValueError) as exc:
        return [], [f"PiSettingsUnreadable: {settings_path}: {exc}"]
    packages = settings.get("packages") if isinstance(settings, dict) else None
    if not isinstance(packages, list):
        return [], errors
    try:
        settings_home = Path(os.path.realpath(settings_path)).parent
    except OSError:
        settings_home = agent_dir
    runtime = _runtime_root(home)
    pins: dict[str, dict] = {}
    for entry in packages:
        source = entry if isinstance(entry, str) else entry.get("source") if isinstance(entry, dict) else None
        if not isinstance(source, str):
            continue
        git = _GIT_SOURCE_RE.fullmatch(source)
        if git:
            root = agent_dir / "git/github.com" / git.group(1) / "steak-pi"
        elif _NPM_SOURCE_RE.fullmatch(source):
            root = agent_dir / "npm/node_modules/steak-pi"
        elif source.startswith(("/", "./", "../", "~/")):
            root = _home_of(home) / source[2:] if source.startswith("~/") else (settings_home / source)
            try:
                if json.loads((root / "package.json").read_text(encoding="utf-8")).get("name") != "steak-pi":
                    continue
            except (OSError, ValueError, AttributeError):
                continue
        else:
            continue
        version, why = _steak_package(root)
        if not version:
            errors.append(f"SteakPiPinRejected: {why}")
            continue
        canonical = Path(os.path.realpath(root))
        owned = _inside(canonical, runtime)
        if isinstance(entry, dict) and any(key in entry for key in ("extensions", "skills", "themes", "prompts")):
            if not owned:
                errors.append(f"SteakPiPinFiltered: {source} has resource filters the managed launcher refuses")
            continue
        known = pins.get(str(canonical))
        if not known or _stable_version(version) > _stable_version(known["version"]):
            pins[str(canonical)] = {"root": canonical, "version": version, "owned": owned}
    return list(pins.values()), errors


def _brew_steak_pi(bundled_version: str) -> Path | None:
    prefixes = [os.environ["HOMEBREW_PREFIX"]] if os.environ.get("HOMEBREW_PREFIX") else ["/opt/homebrew", "/usr/local"]
    bundled = _stable_version(bundled_version)
    for prefix in prefixes:
        root = Path(prefix) / "opt/steak-pi/libexec"
        version, _ = _steak_package(root)
        if not version or not bundled:
            continue
        if not (root / "node_modules/@earendil-works/pi-coding-agent/package.json").exists():
            continue
        parsed = _stable_version(version)
        if parsed[0] != bundled[0] or parsed <= bundled:
            continue
        return Path(os.path.realpath(root))
    return None


def resolve_steak_pi(home: Path | None = None) -> dict:
    """The Steak Pi package root the managed steak-pi launcher loads (its bundled tree,
    explicit settings.json pins, current owned pins, or a strictly newer brew release),
    with ULTRATERM_STEAK_PI_ROOT first and the legacy discovery as the last resort."""
    info: dict = {"root": None, "source": None, "version": None, "errors": []}
    override = os.environ.get("ULTRATERM_STEAK_PI_ROOT", "").strip()
    if override:
        root = Path(override).expanduser().resolve()
        try:
            if json.loads((root / "package.json").read_text()).get("name") == "steak-pi":
                info.update(root=root, source="ULTRATERM_STEAK_PI_ROOT", version=_package_version(root / "package.json"))
                return info
        except (OSError, ValueError, AttributeError):
            pass
        info["errors"].append(f"SteakPiOverrideInvalid: ULTRATERM_STEAK_PI_ROOT={override} is not a steak-pi package")

    bundled: Path | None = None
    bundled_version: str | None = None
    launcher = _home_of(home) / ".ultraterm/bin/steak-pi"
    if os.path.lexists(launcher):
        try:
            match = _LAUNCHER_BUNDLE_RE.search(_read_small_text(launcher))
        except OSError as exc:
            match = None
            info["errors"].append(f"PiLauncherUnreadable: cannot read {launcher}: {exc}")
        if match:
            candidate = Path(match.group(1) or match.group(2))
            if candidate.name == "model-route-policy.ts":
                candidate = candidate.parent.parent
            version, why = _steak_package(candidate) if candidate.is_absolute() else (None, "not absolute")
            if version and _inside(candidate, _runtime_root(home)):
                bundled, bundled_version = Path(os.path.realpath(candidate)), version
            else:
                info["errors"].append(f"SteakPiBundleRejected: {candidate}: {why or 'outside ~/.ultraterm/runtime'}")

    pins, pin_errors = _settings_pins(home)
    info["errors"].extend(pin_errors)
    if bundled:
        explicit = [pin for pin in pins if not pin["owned"]]
        current = [pin for pin in pins if pin["owned"] and _stable_version(pin["version"]) >= _stable_version(bundled_version)]
        bundled_major = _stable_version(bundled_version)[0]
        incompatible = [pin for pin in explicit if _stable_version(pin["version"])[0] != bundled_major]
        if incompatible:
            info["errors"].append(f"SteakPiMajorMismatch: {incompatible[0]['root']} is {incompatible[0]['version']}, bundled is {bundled_version}")
            return info
        candidates = explicit or current
        if len(candidates) > 1:
            info["errors"].append("MultipleSteakPiPackages: settings.json pins more than one distinct Steak Pi package")
            return info
        if candidates:
            chosen, source = candidates[0]["root"], "settings.json package"
        elif pins:
            chosen, source = bundled, "steak-pi launcher bundle"
        else:
            brew = _brew_steak_pi(bundled_version)
            chosen, source = (brew, "Homebrew steak-pi") if brew else (bundled, "steak-pi launcher bundle")
        info.update(root=chosen, source=source, version=_package_version(chosen / "package.json"))
        return info

    # No managed launcher to mirror: explicit pins, then the newest owned runtime tree.
    candidates = [pin["root"] for pin in pins]
    try:
        candidates.extend(sorted(_runtime_root(home).glob("steak-pi-*/node_modules/steak-pi"),
                                 key=lambda p: p.stat().st_mtime, reverse=True))
    except OSError:
        pass
    for root in candidates:
        try:
            if json.loads((root / "package.json").read_text()).get("name") == "steak-pi":
                info.update(root=root, source="settings.json package" if root in [p["root"] for p in pins] else "runtime discovery",
                            version=_package_version(root / "package.json"))
                return info
        except (OSError, ValueError, AttributeError):
            continue
    if not info["errors"]:
        info["errors"].append("SteakPiNotFound: no steak-pi launcher bundle, settings.json package, or runtime tree")
    return info


def steak_pi_root(home: Path | None = None) -> Path | None:
    return resolve_steak_pi(home)["root"]


# -- USAP bridge records (written by lib/usap-bridge.mjs) ------------------------------

BRIDGE_STATE_DIR = "usap-bridges"


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def _pid_is_node(pid: int) -> bool:
    result = run(["ps", "-o", "comm=", "-p", str(pid)])
    return bool(result and result.returncode == 0 and "node" in Path(result.stdout.strip()).name.lower())


def live_usap_bridges(data_dir: Path | None = None) -> list[dict]:
    """Live bridges from <data>/usap-bridges/<pid>.json with the version each was started with
    and the version now installed at its plugin root (`stale` when they differ)."""
    base = (data_dir or plugin_data_dir()) / BRIDGE_STATE_DIR
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return []
    bridges = []
    for name in names[:256]:
        stem = name[:-5] if name.endswith(".json") else ""
        if not stem.isdigit():
            continue
        pid = int(stem)
        if not _pid_alive(pid) or not _pid_is_node(pid):
            continue
        try:
            record = json.loads(_read_small_text(base / name, 4096))
        except (OSError, ValueError):
            continue
        if not isinstance(record, dict) or record.get("bridgePid") != pid:
            continue
        version = record.get("version") if isinstance(record.get("version"), str) else None
        plugin_root = record.get("pluginRoot") if isinstance(record.get("pluginRoot"), str) else None
        installed = _package_version(Path(plugin_root) / "plugin.json") if plugin_root and plugin_root.startswith("/") else None
        bridges.append({
            "pid": pid,
            "parentPid": record.get("parentPid") if isinstance(record.get("parentPid"), int) else None,
            "version": version,
            "installedVersion": installed,
            "startedAt": record.get("startedAt") if isinstance(record.get("startedAt"), int) else None,
            "pluginRoot": plugin_root,
            "stale": bool(version and installed and version != installed),
        })
    return bridges


def retex_binary(home: Path | None = None) -> str | None:
    configured = os.environ.get("RETEX_BIN", "").strip()
    if configured and os.access(configured, os.X_OK):
        return configured
    candidate = (home or HOME) / ".ultraterm/bin/retex"
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return str(candidate)
    return None


def verify_private_dir(path: Path) -> tuple[bool, str]:
    """Validate that path is a real directory owned by this user with no group/other write bits."""
    try:
        st = os.lstat(path)
    except OSError as exc:
        return False, f"{path} does not exist or is unreadable: {exc}"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return False, f"{path} is not a real directory"
    if st.st_uid != os.getuid():
        return False, f"{path} is not owned by current user"
    if st.st_mode & 0o022:
        return False, f"{path} is group- or world-writable"
    return True, ""


def read_hook_stdin() -> dict:
    try:
        raw = sys.stdin.read()
        return json.loads(raw) if raw.strip() else {}
    except ValueError:
        return {}
