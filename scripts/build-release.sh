#!/bin/sh
# Builds clean, deterministic release assets for HEAD into <out> (default: dist):
#   steak-antigravity-<os>-<arch>.tar.gz  plugin and program for macOS and Linux (arm64, x86_64)
#   install.sh                checksum-verified one-liner installer
#   SHA256SUMS                SHA-256 checksums of the files above (self-verified)
# Needs clack, a Developer ID Application identity, and Linack or a running Docker. Usage: scripts/build-release.sh [out-dir]
set -eu

cd "$(dirname "$0")/.."
ROOT=$(pwd -P)
OUT="${1-dist}"

die() { printf 'build-release: %s\n' "$*" >&2; exit 1; }

# Refuse any unsafe, symlinked, or non-empty output directory containing unrelated files.
case "$OUT" in
  ""|.|./|/|..|../) die "refusing unsafe output folder '$OUT'" ;;
esac
[ ! -L "$OUT" ] || die "refusing symlinked output folder '$OUT'"
if [ -e "$OUT" ] && [ ! -d "$OUT" ]; then
  die "refusing non-directory output path '$OUT'"
fi
if [ -d "$OUT" ]; then
  out_abs=$(cd "$OUT" && pwd -P)
  [ "$out_abs" != "/" ] || die "refusing '/' as output folder"
  case "$ROOT/" in
    "$out_abs"/*) die "refusing '$OUT' (repo root or ancestor) as output folder" ;;
  esac
  # Inside the repo, only allow dist (or dist/*) so source folders like lib/ or scripts/ can never be targeted.
  case "$out_abs" in
    "$ROOT"/*)
      case "$out_abs" in
        "$ROOT/dist"|"$ROOT/dist"/*) ;;
        *) die "refusing repo subdirectory '$OUT' (inside repo, use dist or dist/<subdir>)" ;;
      esac
      ;;
  esac
  # Refuse any existing directory containing files other than the known release outputs.
  for existing in "$OUT"/* "$OUT"/.[!.]* "$OUT"/..?*; do
    [ -e "$existing" ] || [ -L "$existing" ] || continue
    base=$(basename "$existing")
    case "$base" in
      steak-antigravity-*.tar.gz|install.sh|SHA256SUMS) ;;
      *) die "refusing non-empty output folder '$OUT' containing unrelated entry: $base" ;;
    esac
  done
fi

[ -z "$(git status --porcelain --untracked-files=no)" ] || die "working tree has uncommitted tracked changes; commit first"

COMMIT=$(git rev-parse HEAD)
VERSION=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' plugin.json | head -n 1)
CLACK_VERSION=$(sed -n 's/^version = "\([^"]*\)".*/\1/p' clack.toml | head -n 1)
[ -n "$VERSION" ] || die "could not read version from plugin.json"
[ "$VERSION" = "$CLACK_VERSION" ] || die "plugin.json ($VERSION) != clack.toml ($CLACK_VERSION)"
CLACK="${CLACK_BIN:-$(command -v clack)}" || die "needs clack (or set CLACK_BIN)"

mkdir -p "$OUT"
rm -f "$OUT"/steak-antigravity-*.tar.gz "$OUT/install.sh" "$OUT/SHA256SUMS"

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/steak-antigravity-build.XXXXXX") || die "cannot create temp dir"
cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$STAGE/bundle" "$STAGE/programs"
git archive --format=tar HEAD -- \
  plugin.json hooks.json mcp_config.json \
  LICENSE README.md CHANGELOG.md SECURITY.md PRIVACY.md docs \
  assets rules skills \
  | tar -x -C "$STAGE/bundle" || die "git archive export failed"
for required in hooks.json mcp_config.json plugin.json rules/AGENTS.md \
  skills/steak-antigravity/SKILL.md skills/ultraterm-subagent-protocol/SKILL.md; do
  [ -f "$STAGE/bundle/$required" ] || die "bundle is missing $required (commit it first)"
done
printf '%s\n' "$VERSION" > "$STAGE/bundle/VERSION"
printf '%s\n' "$COMMIT" > "$STAGE/bundle/COMMIT"

# macOS programs are built here; Linux programs (static) in a container.
"$CLACK" build --release --strip --strict --target aarch64-apple-darwin -o "$STAGE/programs/macos-arm64" . || die "macOS arm64 build failed"
"$CLACK" build --release --strip --strict --target x86_64-apple-darwin -o "$STAGE/programs/macos-x86_64" . || die "macOS x86_64 build failed"
# A Developer ID signature for the macOS programs. ALLOW_UNSIGNED=1 is for a local trial build, never for a release.
if [ "${ALLOW_UNSIGNED:-}" != 1 ]; then
  ID="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)}"
  [ -n "$ID" ] || die "no Developer ID Application identity in the keychain; set CODESIGN_IDENTITY"
  for program in macos-arm64 macos-x86_64; do
    codesign --force --options runtime --timestamp --identifier steak-antigravity --sign "$ID" "$STAGE/programs/$program" || die "signing $program failed"
    codesign --verify --strict "$STAGE/programs/$program" || die "the signature of $program is not valid"
  done
fi
sh scripts/build-linux.sh "$STAGE/linux" || die "Linux build failed"
cp "$STAGE/linux/arm64/steak-antigravity" "$STAGE/programs/linux-arm64"
cp "$STAGE/linux/x86_64/steak-antigravity" "$STAGE/programs/linux-x86_64"

# One deterministic archive per platform: sorted paths, fixed mtimes and owner, gzip -n.
for platform in macos-arm64 macos-x86_64 linux-arm64 linux-x86_64; do
  dir="$STAGE/$platform"
  cp -R "$STAGE/bundle" "$dir"
  mkdir "$dir/bin"
  cp "$STAGE/programs/$platform" "$dir/bin/steak-antigravity"
  chmod 755 "$dir/bin/steak-antigravity"
  [ -z "$(find "$dir" -type l -print | head -n 1)" ] || die "bundle contains a symlink"
  ( cd "$dir" && find . -mindepth 1 | LC_ALL=C sort | sed 's|^\./||' > "$STAGE/list" )
  if tar --version 2>/dev/null | grep -qi gnu; then
    tar -C "$dir" --owner=0 --group=0 --numeric-owner --mtime=@0 --no-recursion \
      -cf "$STAGE/bundle.tar" -T "$STAGE/list" || die "tar failed"
  else
    find "$dir" -exec env TZ=UTC touch -t 197001010000 {} +
    COPYFILE_DISABLE=1 tar -C "$dir" --uid 0 --gid 0 --uname root --gname root \
      --no-xattrs --no-recursion -cf "$STAGE/bundle.tar" -T "$STAGE/list" || die "tar failed"
  fi
  gzip -n < "$STAGE/bundle.tar" > "$OUT/steak-antigravity-$platform.tar.gz" || die "gzip failed"
done

cp install.sh "$OUT/"
chmod 755 "$OUT/install.sh"

(
  cd "$OUT"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum steak-antigravity-*.tar.gz install.sh > SHA256SUMS
    sha256sum -c SHA256SUMS
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 steak-antigravity-*.tar.gz install.sh > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
  else
    die "needs sha256sum or shasum"
  fi
)

printf 'built %s for v%s (%s)\n' "$OUT" "$VERSION" "$(git rev-parse --short HEAD)"
ls -l "$OUT"
