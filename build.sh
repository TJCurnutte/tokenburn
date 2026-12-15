#!/bin/sh
# Builds TokenBurn.app into ~/Applications and (re)launches it.
#
# Usage:
#   build.sh                build, back up old app, codesign, relaunch
#   build.sh --no-launch    build and codesign only, do not relaunch
#   build.sh --launch-only  relaunch the existing build without rebuilding
#   build.sh --release      build, zip, checksum, stamp site versions, then relaunch
#   build.sh --package-only build, zip, checksum, stamp site versions without relaunching
#   build.sh --status       show build/run state and exit
set -eu
cd "$(dirname "$0")"

SRC=main.swift
DEFAULT_APP="$HOME/Applications/TokenBurn.app"
APP="${TOKENBURN_APP_OUT:-$DEFAULT_APP}"
BAK="$APP.bak"
BIN="$APP/Contents/MacOS/TokenBurn"
TMPOUT="$APP/Contents/MacOS/.TokenBurn.tmp.$$"
ZIP=site/downloads/TokenBurn.zip

die() {
  echo "ERROR: $*" >&2
  exit 1
}

src_hash() {
  shasum -a 256 "$SRC" | awk '{print $1}'
}

# Stop any running instance and give it a moment to exit. If the graceful wait
# expires (a wedged process that ignores SIGTERM), force-kill so `open` cannot
# merely activate the stale instance and have wait_for_launch bless the old pid.
stop_running() {
  pkill -x TokenBurn 2>/dev/null || true
  n=0
  while pgrep -x TokenBurn >/dev/null 2>&1 && [ "$n" -lt 8 ]; do
    sleep 0.25
    n=$((n + 1))
  done
  if pgrep -x TokenBurn >/dev/null 2>&1; then
    pkill -9 -x TokenBurn 2>/dev/null || true
    n=0
    while pgrep -x TokenBurn >/dev/null 2>&1 && [ "$n" -lt 4 ]; do
      sleep 0.25
      n=$((n + 1))
    done
  fi
}

# Wait up to 5s for the process to appear, then confirm it stays alive.
wait_for_launch() {
  n=0
  while [ "$n" -lt 20 ]; do # 20 x 0.25s = up to 5s
    PID=$(pgrep -x TokenBurn | head -n 1)
    if [ -n "$PID" ]; then
      sleep 0.5 # let it settle, then re-check that it is still alive
      if pgrep -x TokenBurn >/dev/null 2>&1; then
        PID=$(pgrep -x TokenBurn | head -n 1)
        echo "TokenBurn is running (pid $PID)."
        echo "Hint: TokenBurn lives in the menu bar (top-right, near the clock); it has no Dock icon."
        return 0
      fi
    fi
    sleep 0.25
    n=$((n + 1))
  done
  die "TokenBurn did not stay running within 5s after launch."
}

do_build() {
  [ -f "$SRC" ] || die "$SRC not found next to build.sh"

  # Source hash for traceability.
  echo "Source sha256: $(src_hash)  ($SRC)"

  # Back up the existing app before replacing it (keep exactly one backup).
  if [ -d "$APP" ]; then
    rm -rf "$BAK"
    cp -R "$APP" "$BAK"
    echo "Backed up existing app -> $BAK"
  fi

  mkdir -p "$APP/Contents/MacOS"
  rm -f "$APP/Contents/MacOS/".TokenBurn.tmp.* 2>/dev/null || true

  # Compile to a temp file, then swap it in; a failed compile leaves the
  # previous (possibly running) binary untouched. Deployment target pinned to the
  # plist's LSMinimumSystemVersion so system-API availability matches the bundle.
  if ! BUILD_OUT=$(
    {
      swiftc -O -swift-version 5 -target arm64-apple-macos13.0 -o "$TMPOUT.arm64" "$SRC" &&
      swiftc -O -swift-version 5 -target x86_64-apple-macos13.0 -o "$TMPOUT.x86_64" "$SRC" &&
      lipo -create -output "$TMPOUT" "$TMPOUT.arm64" "$TMPOUT.x86_64"
    } 2>&1
  ); then
    echo "ERROR: swiftc failed. First error lines:" >&2
    printf '%s\n' "$BUILD_OUT" | head -n 8 >&2
    rm -f "$TMPOUT" "$TMPOUT.arm64" "$TMPOUT.x86_64"
    exit 1
  fi
  rm -f "$TMPOUT.arm64" "$TMPOUT.x86_64"
  mv -f "$TMPOUT" "$BIN"

  cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>TokenBurn</string>
  <key>CFBundleIdentifier</key><string>local.tokenburn</string>
  <key>CFBundleExecutable</key><string>TokenBurn</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.6.2</string>
  <key>CFBundleVersion</key><string>29</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict>
</plist>
EOF

  if [ -d "icons" ]; then
    rm -rf "$APP/Contents/Resources/icons" && mkdir -p "$APP/Contents/Resources" && cp -R icons "$APP/Contents/Resources/icons"
    [ -f "icons/AppIcon.icns" ] && cp "icons/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  fi
  SIGN_ID="${TOKENBURN_SIGN_IDENTITY:--}"
  codesign --force --sign "$SIGN_ID" "$APP"
  if [ "$APP" = "$DEFAULT_APP" ]; then
    stop_running
  fi
  echo "Built $APP"
}

# Package a release: verify offline suites, build, zip the app without AppleDouble
# metadata (--norsrc), write a portable filename-only checksum, and stamp the release
# version + date across the site and README.
do_release() {
  echo "Running offline verification suites..."
  python3 tests/ab_fixture_check.py >/dev/null || die "tests/ab_fixture_check.py failed"
  python3 tests/replay_check.py --check >/dev/null || die "tests/replay_check.py --check failed"
  python3 tests/headline_check.py >/dev/null || die "tests/headline_check.py failed"
  do_build
  echo "Zipping and stamping..."
  mkdir -p site/downloads
  rm -f "$ZIP"
  ditto -c -k --norsrc --keepParent "$APP" "$ZIP"
  if unzip -l "$ZIP" | grep -q '/\._'; then
    die "AppleDouble ._* entries leaked into $ZIP"
  fi
  HASH=$(shasum -a 256 "$ZIP" | awk '{print $1}')
  printf '%s  %s\n' "$HASH" "$(basename "$ZIP")" > "$ZIP.sha256"
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
  BUILD_NUM=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")
  printf '{"version":"%s","build":%s,"sha256":"%s","url":"https://github.com/TJCurnutte/tokenburn/releases/download/v%s/TokenBurn.zip"}\n' "$VERSION" "$BUILD_NUM" "$HASH" "$VERSION" > "site/downloads/version.json"
  TODAY=$(date -u +%Y-%m-%d)
  /usr/bin/sed -i '' \
    -e "s/\"softwareVersion\":\"[0-9.]*\"/\"softwareVersion\":\"$VERSION\"/" \
    -e "s/\"dateModified\":\"[0-9-]*\"/\"dateModified\":\"$TODAY\"/" \
    -e "s/Version [0-9.]* is not notarized/Version $VERSION is not notarized/" \
    -e "s/<span>v[0-9.]*<\/span>/<span>v$VERSION<\/span>/" \
    -e "s|<code id=\"sha-line\">[0-9a-f]*</code>|<code id=\"sha-line\">$HASH</code>|" \
    site/index.html
  /usr/bin/sed -i '' -e "s/<lastmod>[0-9-]*<\/lastmod>/<lastmod>$TODAY<\/lastmod>/g" site/sitemap.xml
  /usr/bin/sed -i '' -e "s/Current version: [0-9][0-9.]*/Current version: $VERSION/" site/index.md
  /usr/bin/sed -i '' -e "s/TokenBurn\.zip): v[0-9][0-9.]*,/TokenBurn.zip): v$VERSION,/" site/llms.txt
  [ -f site/llms-full.txt ] && /usr/bin/sed -i '' -e "s/TokenBurn (v[0-9][0-9.]*)/TokenBurn (v$VERSION)/" site/llms-full.txt
  /usr/bin/sed -i '' -e "s/badge\/version-[0-9.]*-blue/badge\/version-$VERSION-blue/" README.md
  # sed never fails on a missed pattern, so assert each stamp actually landed —
  # otherwise a copy drift would ship a stale release with --release reporting success.
  grep -q "\"softwareVersion\":\"$VERSION\"" site/index.html || die "release stamp missed: index.html softwareVersion"
  grep -q "\"dateModified\":\"$TODAY\"" site/index.html || die "release stamp missed: index.html dateModified"
  grep -q "Version $VERSION is not notarized" site/index.html || die "release stamp missed: index.html notarized note"
  grep -q "<span>v$VERSION</span>" site/index.html || die "release stamp missed: index.html figcaption"
  grep -q "$HASH" site/index.html || die "release stamp missed: index.html sha-line"
  grep -q "<lastmod>$TODAY</lastmod>" site/sitemap.xml || die "release stamp missed: sitemap.xml lastmod"
  grep -q "Current version: $VERSION" site/index.md || die "release stamp missed: index.md version"
  grep -q "v$VERSION," site/llms.txt || die "release stamp missed: llms.txt version"
  grep -q "badge/version-$VERSION-blue" README.md || die "release stamp missed: README.md version badge"
  echo "Release artifacts:"
  echo "  $ZIP (+ .sha256 + version.json)"
  [ -f install.sh ] && cp install.sh site/install.sh
  [ -x scripts/sync-homebrew-tap.sh ] && ./scripts/sync-homebrew-tap.sh || true
  echo "  site/index.html, site/sitemap.xml, site/index.md, site/llms.txt, README.md stamped v$VERSION ($TODAY)"
  ./scripts/release-verify.sh || die "scripts/release-verify.sh failed"
  TOKENBURN_BIN="$BIN" python3 tests/virtual_env_matrix.py >/dev/null || die "tests/virtual_env_matrix.py failed"
  echo "Verified release-verify.sh + virtual_env_matrix.py"
  # do_build already stopped the running instance; bring the fresh build back up unless --package-only.
  if [ "${1:-}" != "--package-only" ] && [ "$APP" = "$DEFAULT_APP" ]; then
    open "$APP"
    wait_for_launch
  fi
}

do_status() {
  echo "TokenBurn status"
  echo "  App bundle:    $APP"
  if [ -d "$BAK" ]; then
    echo "  Backup:        $BAK"
  else
    echo "  Backup:        none"
  fi
  if [ ! -f "$BIN" ]; then
    echo "  Binary:        missing (not built yet)"
  elif [ ! -f "$SRC" ]; then
    echo "  Binary:        present"
    echo "  Source:        missing (cannot compare mtimes)"
  else
    echo "  Binary mtime:  $(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$BIN")"
    echo "  Source mtime:  $(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$SRC")"
    echo "  Source sha256: $(src_hash)"
    if [ "$BIN" -nt "$SRC" ]; then
      echo "  Build state:   up to date (binary newer than source)"
    else
      echo "  Build state:   STALE (source newer than binary; rebuild recommended)"
    fi
  fi
  PID=$(pgrep -x TokenBurn | head -n 1)
  if [ -n "$PID" ]; then
    echo "  Running:       yes (pid $PID)"
  else
    echo "  Running:       no"
  fi
}

case "${1:-}" in
  --status)
    do_status
    ;;
  --release)
    do_release
    ;;
  --package-only)
    do_release --package-only
    ;;
  --launch-only)
    [ -f "$BIN" ] || die "$BIN not found; run ./build.sh first to build."
    echo "Relaunching without rebuild..."
    stop_running
    open "$APP"
    wait_for_launch
    ;;
  --no-launch)
    do_build
    echo "Not launching (--no-launch)."
    ;;
  "")
    do_build
    open "$APP"
    wait_for_launch
    ;;
  *)
    die "unknown flag: $1 (usage: build.sh [--no-launch | --launch-only | --release | --package-only | --status])"
    ;;
esac
