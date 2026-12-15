#!/bin/sh
# Syncs ~/Projects/homebrew-tap/Casks/tokenburn.rb (if present) with the current release version & SHA-256.
set -eu
cd "$(dirname "$0")/.."

TAP_DIR="${HOMEBREW_TAP_DIR:-$HOME/Projects/homebrew-tap}"
CASK="$TAP_DIR/Casks/tokenburn.rb"
[ -f "$CASK" ] || exit 0

VER=$(sed -n 's/.*<key>CFBundleShortVersionString<\/key><string>\([0-9.]*\)<\/string>.*/\1/p' build.sh | head -n 1)
HASH=$(awk '{print $1}' site/downloads/TokenBurn.zip.sha256)
[ -n "$VER" ] && [ -n "$HASH" ] || exit 1

/usr/bin/sed -i '' \
  -e "s/version \"[0-9.]*\"/version \"$VER\"/" \
  -e "s/sha256 \"[0-9a-f]*\"/sha256 \"$HASH\"/" \
  "$CASK"

echo "Synced Homebrew cask $CASK -> v$VER ($HASH)"
