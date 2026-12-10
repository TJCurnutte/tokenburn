#!/bin/sh
# Builds TokenBurn.app into ~/Applications and (re)launches it.
#
# Usage:
#   build.sh                build, back up old app, codesign, relaunch
#   build.sh --no-launch    build and codesign only, do not relaunch
#   build.sh --launch-only  relaunch the existing build without rebuilding
#   build.sh --release      build, zip, checksum, stamp site versions, then relaunch
#   build.sh --status       show build/run state and exit
set -eu
cd "$(dirname "$0")"

SRC=main.swift
APP="$HOME/Applications/TokenBurn.app"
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
  if ! BUILD_OUT=$(MACOSX_DEPLOYMENT_TARGET=13.0 swiftc -O -swift-version 5 -o "$TMPOUT" "$SRC" 2>&1); then
    echo "ERROR: swiftc failed. First error lines:" >&2
    printf '%s\n' "$BUILD_OUT" | head -n 5 >&2
    rm -f "$TMPOUT"
    exit 1
  fi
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
  <key>CFBundleShortVersionString</key><string>1.8</string>
  <key>CFBundleVersion</key><string>10</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict>
</plist>
EOF

  codesign --force --sign - "$APP"
  stop_running
  echo "Built $APP"
}

# Package a release: build (no launch), zip the app, write the checksum, and stamp
# the release version across the site files. The Info.plist heredoc above is the
# single source of truth — the version is read back from the built bundle so the
# site stamps can never drift from the app.
do_release() {
  do_build
  echo "Zipping and stamping..."
  mkdir -p site/downloads
  ditto -c -k --keepParent "$APP" "$ZIP"
  HASH=$(shasum -a 256 "$ZIP" | awk '{print $1}')
  printf '%s  %s\n' "$HASH" "$ZIP" > "$ZIP.sha256"
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
  /usr/bin/sed -i '' \
    -e "s/\"softwareVersion\":\"[0-9.]*\"/\"softwareVersion\":\"$VERSION\"/" \
    -e "s/Version [0-9.]* is not notarized/Version $VERSION is not notarized/" \
    -e "s/<span>v[0-9.]*<\/span>/<span>v$VERSION<\/span>/" \
    -e "s|<code id=\"sha-line\">[0-9a-f]*</code>|<code id=\"sha-line\">$HASH</code>|" \
    site/index.html
  /usr/bin/sed -i '' -e "s/Current version: [0-9]*\.[0-9]*/Current version: $VERSION/" site/index.md
  /usr/bin/sed -i '' -e "s/downloads\/TokenBurn\.zip): v[0-9]*\.[0-9]*,/downloads\/TokenBurn.zip): v$VERSION,/" site/llms.txt
  # sed never fails on a missed pattern, so assert each stamp actually landed —
  # otherwise a copy drift would ship a stale release with --release reporting success.
  grep -q "\"softwareVersion\":\"$VERSION\"" site/index.html || die "release stamp missed: index.html softwareVersion"
  grep -q "Version $VERSION is not notarized" site/index.html || die "release stamp missed: index.html notarized note"
  grep -q "<span>v$VERSION</span>" site/index.html || die "release stamp missed: index.html figcaption"
  grep -q "$HASH" site/index.html || die "release stamp missed: index.html sha-line"
  grep -q "Current version: $VERSION" site/index.md || die "release stamp missed: index.md version"
  grep -q "v$VERSION," site/llms.txt || die "release stamp missed: llms.txt version"
  echo "Release artifacts:"
  echo "  $ZIP (+ .sha256)"
  echo "  site/index.html, site/index.md, site/llms.txt stamped v$VERSION"
  # do_build already stopped the running instance; bring the fresh build back up.
  open "$APP"
  wait_for_launch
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
    die "unknown flag: $1 (usage: build.sh [--no-launch | --launch-only | --release | --status])"
    ;;
esac
