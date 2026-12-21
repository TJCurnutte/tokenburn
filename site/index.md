# TokenBurn: Live LiteLLM & AI harness token usage on macOS

TokenBurn shows your LiteLLM and local AI harness token usage live on macOS across three native surfaces — a **Floating Dynamic Island** with pulsing active-app badges, a **Menu Bar Pill & Popover** (`1D / 1W / 1M / 1Y` stacked bar chart, virtual-key budget bar & sparkline), and a **Native Expanded App (`⌘D`)** comparing actual proxy spend against cache-aware Direct API cost. Free and open source (MIT License).

## Dashboard in 4.0.2

Open Overview for project trends, billing details and monthly forecasts. Live combines recent activity and local compute. Models compares billed rates at three hypothetical traffic shares without changing routing. Budgets groups subscriptions and runway. Use Command-K to find a tool, Settings for custom sources and logos, or Overview → Export for PNGs and offline snapshots.

[Dashboard walkthrough](https://github.com/TJCurnutte/tokenburn/blob/main/docs/v4.md)

## Surfaces & Features

- **Floating Dynamic Island** — draggable, magnetic snap-to-grid capsule with theme-matched glow, pulsing circular app logos while streaming, 12-bar sparkline, and expandable active-harness drawer
- **Menu Bar Pill** — generated output tokens per second and live $/hr, color-coded by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above
- **1D / 1W / 1M / 1Y Popover** — segmented period switcher inside the popover; updates CoreGraphics Proxy + Local stacked bars, virtual-key `/key/info` budget burn-down (`$spend / $max_budget`), `RPM`/`TPM` headroom, open apps, and Top 5 models in place
- **Native Expanded App (`⌘D`)** — native `WKWebView` macOS window (backed by loopback-only `127.0.0.1:48321`) comparing actual LiteLLM spend with cache-aware Direct API retail estimates, daily curves, sortable app/model tables, and CSV export
- **Zero-config auto-discovery** — automatically detects `LITELLM_API_KEY` / `LITELLM_MASTER_KEY` across `~/.config/tokenburn/.env`, `~/.litellm/.env`, `~/.config/litellm/.env`, `~/litellm/.env`, `~/.env`, and `~/.hermes/.env`, plus proxy URLs and local non-proxy usage (`Antigravity`, `Factory`, `Codex`, `Claude Code`) with zero double-counting
- **LiteLLM-inspired themes & scope** — **Prefs… (`⌘,`)** → **Theme** (`Ember`, `LiteLLM Dark`, or `LiteLLM Light`) and **Proxy Scope** (`All` or `Mine only`) → **Save**

## Install

1. Run `brew install --cask TJCurnutte/tap/tokenburn` (or `curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh`).
2. Press **⌘,** and paste your LiteLLM URL + `sk-...` API key (or auto-detect from `.env`).
3. Click **Save**.

*(Manual `.zip`: <https://github.com/TJCurnutte/tokenburn/releases/latest/download/TokenBurn.zip> · SHA-256: <https://tokenburn.neural-forge.io/downloads/TokenBurn.zip.sha256>)*

## Facts

- Free and open source (MIT License): <https://github.com/TJCurnutte/tokenburn>
- Requires macOS 13 or later (Universal binary: Apple silicon & Intel)
- The whole app is one Swift file (`main.swift`); build with `./build.sh`
- Current version: 4.0.2 (ad-hoc signed, not notarized)

## Frequently asked questions

**What is TokenBurn?**
A free, open-source (MIT) macOS app (Floating Dynamic Island, Menu Bar Pill, and Native Expanded Dashboard) that shows your LiteLLM and local AI harness token usage and $/hr live.

**How do I monitor LiteLLM token usage on macOS?**
Install TokenBurn, open **Prefs… (`⌘,`)**, enter your LiteLLM proxy URL, paste your `sk-...` API key (or pick your `.env` file), click **Test Connection**, and click **Save**.

**Does TokenBurn collect my data?**
No. TokenBurn sends zero telemetry or usage analytics. Network requests go to configured LiteLLM proxies, plus a lightweight launch/12h version check against GitHub Releases (`https://github.com/TJCurnutte/tokenburn/releases/latest/download/version.json`, mirrored at `https://tokenburn.neural-forge.io/downloads/version.json`) for SHA-256-verified updates (disable anytime with `TOKENBURN_NO_AUTOUPDATE=1`). Detailed history stays local. You can opt into sharing aggregate snapshots via a synced folder.

**What does the summary in the menu show?**
Tokens burned over the last day, week, month, or year using the 1D, 1W, 1M, and 1Y pills, alongside a CoreGraphics usage chart, `/key/info` budget & rate-limit headroom, open AI apps, and Top 5 models.

**How do I see what my AI agents are costing per hour?**
TokenBurn displays your live $/hr right next to tok/s in the macOS menu bar and color-codes it by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above.

**Does TokenBurn include a local usage dashboard?**
Yes. TokenBurn automatically runs a loopback-only dashboard on `127.0.0.1:48321` that opens from the popover (Open Dashboard…, `⌘D`), showing open apps, daily charts, all models, CSV export, and Direct API list price versus actual burned.

## Source & Disclaimer

- Repository: <https://github.com/TJCurnutte/tokenburn>
- Build: clone the repo, then `./build.sh`
- Tests: `python3 tests/headline_check.py`, `ab_fixture_check.py`, `replay_check.py --check`, `./scripts/release-verify.sh`
- Disclaimer: TokenBurn is an independent open-source project and is not affiliated with or endorsed by BerriAI, Inc. LiteLLM is a trademark of BerriAI, Inc.

[Free insights and optional workspace sharing](https://github.com/TJCurnutte/tokenburn/blob/main/docs/insights.md) · Team summaries use an explicitly configured synced folder.
