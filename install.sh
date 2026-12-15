#!/bin/sh
# TokenBurn 1-line macOS installer (pulls SHA-256-verified Universal release from GitHub Releases).
# Usage:
#   curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/TJCurnutte/tokenburn/main/install.sh | sh
set -eu

REPO="TJCurnutte/tokenburn"
GH_BASE="https://github.com/${REPO}/releases/latest/download"
FALLBACK_BASE="https://tokenburn.neural-forge.io/downloads"

die() { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[34m==>\033[0m %s\n' "$*"; }

[ "$(uname -s)" = "Darwin" ] || die "TokenBurn requires macOS 13.0 (Ventura) or later."
MACOS_MAJOR=$(sw_vers -productVersion 2>/dev/null | awk -F. '{print $1}')
[ "${MACOS_MAJOR:-0}" -ge 13 ] || die "TokenBurn requires macOS 13.0 or later (found $(sw_vers -productVersion 2>/dev/null || echo unknown))."

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/tokenburn-install.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT INT TERM

info "Downloading latest TokenBurn release from GitHub (${REPO})..."
if ! curl -fsSL "${GH_BASE}/TokenBurn.zip" -o "$TMPD/TokenBurn.zip" 2>/dev/null \
   || ! curl -fsSL "${GH_BASE}/TokenBurn.zip.sha256" -o "$TMPD/TokenBurn.zip.sha256" 2>/dev/null; then
  curl -fsSL "${FALLBACK_BASE}/TokenBurn.zip" -o "$TMPD/TokenBurn.zip" || die "Failed to download TokenBurn.zip"
  curl -fsSL "${FALLBACK_BASE}/TokenBurn.zip.sha256" -o "$TMPD/TokenBurn.zip.sha256" || die "Failed to download TokenBurn.zip.sha256"
fi

info "Verifying SHA-256 checksum & bundle signature..."
(cd "$TMPD" && shasum -a 256 -c TokenBurn.zip.sha256 >/dev/null) || die "SHA-256 checksum verification failed!"
/usr/bin/ditto -xk "$TMPD/TokenBurn.zip" "$TMPD/extracted" || die "Failed to extract TokenBurn.zip"
APP_SRC="$TMPD/extracted/TokenBurn.app"
[ -d "$APP_SRC" ] || die "TokenBurn.app missing from archive"
/usr/bin/xattr -dr com.apple.quarantine "$APP_SRC" 2>/dev/null || true
/usr/bin/codesign --verify --deep --strict "$APP_SRC" || die "Code signature verification failed!"

if [ -n "${TOKENBURN_INSTALL_DIR:-}" ]; then
  DEST_DIR="$TOKENBURN_INSTALL_DIR"
elif [ -w "/Applications" ]; then
  DEST_DIR="/Applications"
else
  DEST_DIR="$HOME/Applications"
fi
mkdir -p "$DEST_DIR"
DEST_APP="$DEST_DIR/TokenBurn.app"

if [ "${TOKENBURN_NO_OPEN:-0}" != "1" ] && pgrep -x TokenBurn >/dev/null 2>&1; then
  pkill -x TokenBurn 2>/dev/null || true
  sleep 0.4
fi

rm -rf "$DEST_APP"
mv "$APP_SRC" "$DEST_APP"
/usr/bin/xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true

VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DEST_APP/Contents/Info.plist" 2>/dev/null || echo "latest")
info "Installed TokenBurn v${VER} -> ${DEST_APP}"

if [ "${TOKENBURN_NO_OPEN:-0}" != "1" ]; then
  /usr/bin/open "$DEST_APP"
  info "Launched TokenBurn (check your top-right macOS menu bar, or press Cmd+, in Preferences to paste your LiteLLM key)."
fi
