#!/bin/sh
# Offline installer test for install.sh. Run after scripts/build-release.sh.
# Uses only temporary HOME directories and local file:// release assets (zero network).
# Usage: scripts/test-install.sh [dist-dir]   (default: dist)
set -eu
cd "$(dirname "$0")/.."

pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1" >&2; [ ! -f "${WORK:-}/last.log" ] || cat "$WORK/last.log" >&2; exit 1; }

DIST=$(cd "${1:-dist}" 2>/dev/null && pwd -P) || fail "release dir not found; run scripts/build-release.sh first"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/steak-antigravity-test.XXXXXX") || fail "cannot create temp dir"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_inst() {
  h="$1"; base="$2"; shift 2
  env -i PATH="$PATH" TMPDIR="$WORK" HOME="$h" STEAK_ANTIGRAVITY_BASE_URL="$base" \
    sh "$DIST/install.sh" "$@" >"$WORK/last.log" 2>&1
}

H="$WORK/h"; mkdir -p "$H/.gemini/config" "$H/.gemini/antigravity-cli"
printf '{"entries":[{"path":"/other/plugins"}]}\n' > "$H/.gemini/config/plugins.json"
printf '{"theme":"dark"}\n' > "$H/.gemini/antigravity-cli/settings.json"
T="$H/.local/share/steak-antigravity"

run_inst "$H" "file://$DIST" --dry-run || fail "--dry-run failed"
[ ! -e "$H/.local" ] || fail "--dry-run changed disk"
pass "--dry-run touches nothing"

BAD="$WORK/bad"; cp -R "$DIST" "$BAD"
for f in "$BAD"/*.tar.gz; do printf 'x' >> "$f"; done
if run_inst "$H" "file://$BAD"; then fail "tampered archive accepted"; fi
[ ! -e "$H/.local" ] || fail "tampered archive touched disk"
pass "tampered archive fails closed"

run_inst "$H" "file://$DIST" || fail "install failed"
"$H/.local/bin/steak-antigravity" version >/dev/null || fail "installed program does not run"
grep -q '/other/plugins' "$H/.gemini/config/plugins.json" || fail "unrelated plugin entry lost"
grep -q '"theme": "dark"' "$H/.gemini/antigravity-cli/settings.json" || fail "unrelated setting lost"
grep -q "statusline" "$H/.gemini/antigravity-cli/settings.json" || fail "statusLine not wired"
pass "install wires Antigravity and keeps unrelated settings"

run_inst "$H" "file://$DIST" || fail "reinstall failed"
[ -d "$T.previous" ] || fail "no rollback copy kept"
pass "upgrade keeps one rollback copy"

mkdir -p "$WORK/foreign"; printf '{"name":"other-plugin"}\n' > "$WORK/foreign/plugin.json"
if run_inst "$H" "file://$DIST" --dir "$WORK/foreign"; then fail "foreign plugin dir accepted"; fi
[ -f "$WORK/foreign/plugin.json" ] || fail "foreign plugin dir harmed"
pass "foreign plugin folder is refused"

run_inst "$H" "file://$DIST" --uninstall || fail "uninstall failed"
[ ! -e "$T" ] && [ ! -e "$T.previous" ] && [ ! -e "$H/.local/bin/steak-antigravity" ] || fail "uninstall left files"
if grep -q 'statusline' "$H/.gemini/antigravity-cli/settings.json"; then fail "statusLine left behind"; fi
grep -q '/other/plugins' "$H/.gemini/config/plugins.json" || fail "uninstall removed unrelated entry"
run_inst "$H" "file://$DIST" --uninstall || fail "second uninstall failed"
pass "uninstall is clean and idempotent"
