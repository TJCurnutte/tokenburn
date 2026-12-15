#!/bin/sh
# End-to-end release verification gate for TokenBurn.
# Usage:
#   scripts/release-verify.sh           verify local repo + zip + codesign + version stamps
#   scripts/release-verify.sh --live    also verify https://tokenburn.neural-forge.io parity
set -eu
cd "$(dirname "$0")/.."

ZIP="site/downloads/TokenBurn.zip"
SHA="site/downloads/TokenBurn.zip.sha256"
VER_JSON="site/downloads/version.json"
LIVE_URL="${TOKENBURN_SITE_URL:-https://tokenburn.neural-forge.io}"

die() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

[ -f LICENSE ] || die "LICENSE missing"
[ -f CHANGELOG.md ] || die "CHANGELOG.md missing"
pass "LICENSE and CHANGELOG.md present"

# No internal corporate hostnames or private local home paths anywhere in tracked repo.
if git grep -iE "telnyx\.io|litellm-aiswe|/Users/traviscurnutte" -- . ':!scripts/release-verify.sh' >/dev/null 2>&1; then
  die "Internal hostname or local user path found in tracked files"
fi
pass "Zero internal proxy hostnames or local user paths in tracked files"

# Expected version & build from build.sh Info.plist template.
EXPECTED_VER=$(sed -n 's/.*<key>CFBundleShortVersionString<\/key><string>\([0-9.]*\)<\/string>.*/\1/p' build.sh | head -n 1)
EXPECTED_BUILD=$(sed -n 's/.*<key>CFBundleVersion<\/key><string>\([0-9]*\)<\/string>.*/\1/p' build.sh | head -n 1)
[ -n "$EXPECTED_VER" ] || die "Could not extract CFBundleShortVersionString from build.sh"
[ -n "$EXPECTED_BUILD" ] || die "Could not extract CFBundleVersion from build.sh"

grep -q "\"softwareVersion\":\"$EXPECTED_VER\"" site/index.html || die "site/index.html softwareVersion != $EXPECTED_VER"
grep -q "<span>v$EXPECTED_VER</span>" site/index.html || die "site/index.html figcaption != v$EXPECTED_VER"
grep -q "Current version: $EXPECTED_VER" site/index.md || die "site/index.md != $EXPECTED_VER"
grep -q "v$EXPECTED_VER," site/llms.txt || die "site/llms.txt != v$EXPECTED_VER"
grep -q "badge/version-$EXPECTED_VER-blue" README.md || die "README.md badge != $EXPECTED_VER"
python3 scripts/release-notes.py "$EXPECTED_VER" >/dev/null || die "CHANGELOG.md missing structured release notes for $EXPECTED_VER"
pass "Version stamps aligned at v$EXPECTED_VER"

if [ -f "$ZIP" ] && [ -f "$SHA" ]; then
  if unzip -l "$ZIP" | grep -q '/\._'; then
    die "$ZIP contains AppleDouble ._* files (breaks unzip + codesign)"
  fi
  pass "$ZIP free of AppleDouble ._* metadata"

  (cd site/downloads && shasum -a 256 -c TokenBurn.zip.sha256 >/dev/null) || die "shasum -c failed in site/downloads"
  pass "Portable TokenBurn.zip.sha256 verified via shasum -c"

  TMPD=$(mktemp -d)
  trap 'rm -rf "$TMPD"' EXIT
  unzip -q "$ZIP" -d "$TMPD"
  codesign --verify --deep --strict "$TMPD/TokenBurn.app" || die "codesign --verify failed after standard unzip"
  BIN="$TMPD/TokenBurn.app/Contents/MacOS/TokenBurn"
  ARCHS=$(lipo -archs "$BIN")
  echo "$ARCHS" | grep -q "arm64" || die "Missing arm64 slice in $BIN ($ARCHS)"
  echo "$ARCHS" | grep -q "x86_64" || die "Missing x86_64 slice in $BIN ($ARCHS)"
  for arch in arm64 x86_64; do
    otool -arch "$arch" -l "$BIN" | grep -q "minos 13.0" || die "$arch slice deployment target is not minos 13.0"
  done
  if otool -L "$BIN" | grep -v ':$' | awk '{print $1}' | grep -vqE '^(/System/Library/|/usr/lib/)'; then
    die "Non-system dylib dependency detected in $BIN"
  fi
  [ -f "$TMPD/TokenBurn.app/Contents/Resources/AppIcon.icns" ] || die "Missing Contents/Resources/AppIcon.icns in $ZIP"
  [ -f "$TMPD/TokenBurn.app/Contents/Resources/icons/antigravity.png" ] || die "Missing Contents/Resources/icons/ in $ZIP"
  ZIP_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TMPD/TokenBurn.app/Contents/Info.plist")
  ZIP_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$TMPD/TokenBurn.app/Contents/Info.plist")
  [ "$ZIP_VER" = "$EXPECTED_VER" ] || die "Unzipped bundle version ($ZIP_VER) != $EXPECTED_VER"
  [ "$ZIP_BUILD" = "$EXPECTED_BUILD" ] || die "Unzipped bundle build ($ZIP_BUILD) != $EXPECTED_BUILD"

  [ -f "$VER_JSON" ] || die "Missing $VER_JSON"
  LOCAL_HASH=$(awk '{print $1}' "$SHA")
  python3 - "$VER_JSON" "$EXPECTED_VER" "$EXPECTED_BUILD" "$LOCAL_HASH" <<'PY' || die "version.json validation failed"
import json, sys
path, exp_ver, exp_build, exp_sha = sys.argv[1:5]
with open(path) as f:
    d = json.load(f)
assert d.get("version") == exp_ver, f"version {d.get('version')} != {exp_ver}"
assert int(d.get("build", -1)) == int(exp_build), f"build {d.get('build')} != {exp_build}"
assert d.get("sha256") == exp_sha, f"sha256 {d.get('sha256')} != {exp_sha}"
assert any(d.get("url", "").startswith(p) for p in (
    "https://github.com/TJCurnutte/tokenburn/releases/",
    "https://tokenburn.neural-forge.io/downloads/",
)), f"unexpected url {d.get('url')}"
PY
  pass "Standard unzip + Universal ($ARCHS) + per-slice minos 13.0 + system-only dylibs + AppIcon/icons + version.json + codesign passed (v$ZIP_VER build $ZIP_BUILD)"
fi

if [ "${1:-}" = "--live" ]; then
  LOCAL_HASH=$(awk '{print $1}' "$SHA")
  LIVE_HTML=$(curl -fsSL "$LIVE_URL/")
  printf '%s' "$LIVE_HTML" | grep -q "\"softwareVersion\":\"$EXPECTED_VER\"" || die "Live site softwareVersion != $EXPECTED_VER"
  printf '%s' "$LIVE_HTML" | grep -q "$LOCAL_HASH" || die "Live site sha-line != $LOCAL_HASH"
  LIVE_SHA=$(curl -fsSL "$LIVE_URL/downloads/TokenBurn.zip.sha256" | awk '{print $1}')
  [ "$LIVE_SHA" = "$LOCAL_HASH" ] || die "Live .sha256 ($LIVE_SHA) != local ($LOCAL_HASH)"
  LIVE_VER_JSON=$(curl -fsSL "$LIVE_URL/downloads/version.json")
  python3 - "$LIVE_VER_JSON" "$EXPECTED_VER" "$EXPECTED_BUILD" "$LOCAL_HASH" <<'PY' || die "Live version.json mismatch"
import json, sys
raw, exp_ver, exp_build, exp_sha = sys.argv[1:5]
d = json.loads(raw)
assert d.get("version") == exp_ver, f"live version {d.get('version')} != {exp_ver}"
assert int(d.get("build", -1)) == int(exp_build), f"live build {d.get('build')} != {exp_build}"
assert d.get("sha256") == exp_sha, f"live sha256 {d.get('sha256')} != {exp_sha}"
PY
  pass "Live site $LIVE_URL matches v$EXPECTED_VER (build $EXPECTED_BUILD), version.json, and sha256 $LOCAL_HASH"
fi
