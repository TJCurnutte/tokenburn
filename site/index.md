# TokenBurn — LiteLLM token usage and burn rate in your Mac menu bar

TokenBurn shows your LiteLLM token usage live in the macOS menu bar: live tok/s and $/hr in the status bar, and one menu with tokens burned per day, week, month, or year — click to cycle, sparkline included. Free and open source.

## What the popover shows

- **Status bar** — generated tokens per second and the live $/hr, color-coded by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above
- **1D / 1W / 1M / 1Y pills** — segmented period switcher inside a dark obsidian popover; updates everything in place without closing
- **Burn chart** — CoreGraphics rounded stacked bar chart showing Proxy (amber) + Local (emerald) usage
- **Open & Live apps** — running AI apps (Antigravity, Factory, Grok Bot, Vilya, Codex, Claude) and live streaming streams
- **Top models** — up to five most used models for the selected period with proportional fill bars
- **LiteLLM theme** — Prefs → Theme → LiteLLM switches to LiteLLM Blue controls, a table-style Top models card, and a matching dashboard (Ember stays the default)
- **Open Dashboard…** — built-in local dashboard on 127.0.0.1:48321 comparing Direct API list price vs. actual burned, with all retained apps/models and CSV export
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
- Current version: 2.1 Not notarized — see the Gatekeeper note on the site.

## Frequently asked questions

**What is TokenBurn?**
A free, open-source macOS menu bar app that shows your LiteLLM and local AI app token usage live: tok/s and $/hr in the status bar, plus a dark popover with burn charts, open apps, and top models.

**How do I monitor LiteLLM token usage on macOS?**
Install TokenBurn, point it at your LiteLLM proxy URL, and choose the file holding your `LITELLM_API_KEY`. Your burn rate appears in the menu bar right away.

**Does TokenBurn collect my data?**
No. TokenBurn talks only to the LiteLLM proxy you configure, and usage history stays on your Mac as a local file.

**What does the summary in the menu show?**
Tokens burned over the last day, week, month, or year using the 1D, 1W, 1M, and 1Y pills, alongside a CoreGraphics stacked bar chart (Proxy + Local), open AI apps, and Top 5 models.

**How do I see what my AI agents are costing per hour?**
TokenBurn displays your live $/hr right next to tok/s in the macOS menu bar and color-codes it by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above.

**Does TokenBurn include a local usage dashboard?**
Yes. TokenBurn automatically runs a loopback-only dashboard on 127.0.0.1:48321 that opens from the popover (Open Dashboard…, ⌘D), showing open apps, daily charts, all models, CSV export, and Direct API list price versus actual burned.

## Source

- Repository: <https://github.com/TJCurnutte/tokenburn>
- Build: clone the repo, then `./build.sh`
- Tests: `python3 tests/headline_check.py`, `ab_fixture_check.py`, `replay_check.py --check`
