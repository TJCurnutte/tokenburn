# TokenBurn — LiteLLM token usage and burn rate in your Mac menu bar

TokenBurn shows your LiteLLM token usage live in the macOS menu bar: live tok/s and $/hr in the status bar, and one menu with tokens burned per day, week, month, or year — click to cycle, sparkline included. Free and open source.

## What the menu shows

- **Status bar** — generated tokens per second and the live $/hr, color-coded by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above
- **Tokens burned** — last day, week, month, or year; click the summary row to cycle through them
- **Sparkline** — the selected period charted live, from your local history
- **Top models** — the five most used models for the selected period, with tokens and cost for each
- **Open Dashboard…** — a built-in local dashboard on 127.0.0.1 comparing Direct API list price vs. actual burned, with per-application usage
- **Status** — LiteLLM connection state and how recently the proxy was polled
- **History** — daily totals stay on your Mac and export to CSV

## Install

1. Download: <https://tokenburn.neural-forge.io/downloads/TokenBurn.zip>
2. Unzip, move TokenBurn to Applications, and open it.
3. Open **Preferences…** from the menu bar, paste your LiteLLM proxy URL, and choose the file holding your `LITELLM_API_KEY`.
4. Click **Test Connection**, then Save. The burn rate appears in the menu bar right away.
5. Verify the download with its SHA-256: <https://tokenburn.neural-forge.io/downloads/TokenBurn.zip.sha256>

## Facts

- Free and open source: <https://github.com/TJCurnutte/tokenburn>
- Requires macOS 13 or later (Apple silicon)
- The whole app is one Swift file (`main.swift`); build with `./build.sh`
- Current version: 1.9.2 Not notarized — see the Gatekeeper note on the site.

## Frequently asked questions

**What is TokenBurn?**
A free, open-source macOS menu bar app that shows your LiteLLM token usage live: your tok/s and $/hr in the status bar and tokens burned per day, week, month, or year in one menu.

**How do I monitor LiteLLM token usage on macOS?**
Install TokenBurn, point it at your LiteLLM proxy URL, and choose the file holding your `LITELLM_API_KEY`. Your burn rate appears in the menu bar right away.

**Does TokenBurn collect my data?**
No. TokenBurn talks only to the LiteLLM proxy you configure, and usage history stays on your Mac as a local file.

**What does the summary in the menu show?**
Tokens burned over the last day, week, month, or year. Click the summary row to cycle through the periods; a sparkline charts the selected one. Your live output rate stays in the status bar.

**How do I see what my AI agents are costing per hour?**
TokenBurn displays your live $/hr right next to tok/s in the macOS menu bar and color-codes it by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above.

**Does TokenBurn include a local usage dashboard?**
Yes. TokenBurn automatically runs a loopback-only dashboard on 127.0.0.1 that opens from the menu bar (Open Dashboard…, ⌘D), showing per-application usage, top models, daily charts, and Direct API list price versus actual burned.

## Source

- Repository: <https://github.com/TJCurnutte/tokenburn>
- Build: clone the repo, then `./build.sh`
- Tests: `python3 tests/headline_check.py`, `ab_fixture_check.py`, `replay_check.py --check`
