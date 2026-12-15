#!/usr/bin/env python3
"""Extract structured GitHub Release notes from CHANGELOG.md for a given version."""

from __future__ import annotations

import argparse
import pathlib
import re
import sys


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
CHANGELOG_PATH = REPO_ROOT / "CHANGELOG.md"


def extract_section(changelog_text: str, version: str) -> str:
    ver = version.lstrip("v")
    pattern = re.compile(
        rf"^## \[{re.escape(ver)}\](?:\s*[—-]\s*.*)?\s*$",
        re.MULTILINE,
    )
    match = pattern.search(changelog_text)
    if not match:
        raise ValueError(f"CHANGELOG.md has no section for version {ver}")

    start = match.end()
    next_heading = re.search(r"^## \[", changelog_text[start:], re.MULTILINE)
    end = start + next_heading.start() if next_heading else len(changelog_text)
    body = changelog_text[start:end].strip()

    bullets = [line for line in body.splitlines() if re.match(r"^\s*-\s+", line)]
    if not bullets:
        raise ValueError(f"CHANGELOG.md section [{ver}] has no bullet items")
    return body


def extract_headline(body: str) -> str:
    for line in body.splitlines():
        m = re.match(r"^\s*-\s+\*\*(.+?)\*\*", line)
        if m:
            return m.group(1).rstrip(":").strip()
        m_plain = re.match(r"^\s*-\s+(.+)", line)
        if m_plain:
            text = m_plain.group(1).strip()
            return text[:72].rstrip(".,;:")
    return "Release"


def format_notes(version: str, body: str, sha256: str | None) -> str:
    ver = version.lstrip("v")
    parts = [body, "", "### Install or Upgrade", ""]
    parts.append("```sh")
    parts.append("brew upgrade --cask TJCurnutte/tap/tokenburn")
    parts.append("# or")
    parts.append("curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh")
    parts.append("```")
    if sha256:
        parts.append("")
        parts.append(f"**`TokenBurn.zip` SHA-256:** `{sha256.strip()}`")
    parts.append("")
    parts.append(f"Full changelog: [CHANGELOG.md](https://github.com/TJCurnutte/tokenburn/blob/main/CHANGELOG.md#{ver.replace('.', '')})")
    return "\n".join(parts).strip() + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate GitHub Release notes from CHANGELOG.md")
    parser.add_argument("version", help="Version string (e.g. 2.6.1 or v2.6.1)")
    parser.add_argument("--title", action="store_true", help="Print only the release title")
    parser.add_argument("--sha", default=None, help="Optional SHA-256 of TokenBurn.zip")
    parser.add_argument("--changelog", type=pathlib.Path, default=CHANGELOG_PATH)
    args = parser.parse_args()

    if not args.changelog.exists():
        print(f"error: {args.changelog} not found", file=sys.stderr)
        return 1

    try:
        body = extract_section(args.changelog.read_text(encoding="utf-8"), args.version)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    ver = args.version.lstrip("v")
    if args.title:
        headline = extract_headline(body)
        print(f"TokenBurn v{ver} — {headline}")
        return 0

    print(format_notes(ver, body, args.sha), end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
