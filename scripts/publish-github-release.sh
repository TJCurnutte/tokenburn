#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-}"
if [ -z "$VERSION" ]; then
  VERSION="$(sed -n 's/^VERSION="\([^"]*\)"/\1/p' build.sh | head -n1)"
fi
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
  echo "error: could not determine VERSION" >&2
  exit 1
fi

TAG="v$VERSION"
SHA=""
if [ -f "site/downloads/TokenBurn.zip.sha256" ]; then
  SHA="$(awk '{print $1}' site/downloads/TokenBurn.zip.sha256)"
fi

NOTES_FILE="$(mktemp -t tokenburn-release-notes.XXXXXX.md)"
trap 'rm -f "$NOTES_FILE"' EXIT

REL_TITLE="$(python3 scripts/release-notes.py "$VERSION" --title)"
if [ -n "$SHA" ]; then
  python3 scripts/release-notes.py "$VERSION" --sha "$SHA" > "$NOTES_FILE"
else
  python3 scripts/release-notes.py "$VERSION" > "$NOTES_FILE"
fi

if gh release view "$TAG" >/dev/null 2>&1; then
  gh release edit "$TAG" --title "$REL_TITLE" --notes-file "$NOTES_FILE"
  echo "Updated GitHub Release $TAG ($REL_TITLE)"
else
  gh release create "$TAG" \
    site/downloads/TokenBurn.zip \
    site/downloads/TokenBurn.zip.sha256 \
    site/downloads/version.json \
    --title "$REL_TITLE" \
    --notes-file "$NOTES_FILE"
  echo "Created GitHub Release $TAG ($REL_TITLE)"
fi
