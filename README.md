<img src="docs/banner.png" width="100%" alt="TokenBurn — live LiteLLM token usage and $/hr in your macOS menu bar">

<div align="center">

# ⚡ TokenBurn

**Know what your agents are burning before the invoice does.**

[Explore 4.0.2 · Project trends, routing comparisons and monthly budgets](docs/v4.md)

*Live output `tok/s` and `$/hr` across a Floating Dynamic Island, Menu Bar Pill & Popover, and Native Expanded Dashboard · Universal macOS 13+ (`arm64` + `x86_64`).*

[![macOS](https://img.shields.io/badge/macOS-13%2B%20Universal-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-4.0.2-blue)](https://tokenburn.neural-forge.io)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](/LICENSE)
[![Download](https://img.shields.io/badge/download-zip-success)](https://github.com/TJCurnutte/tokenburn/releases/latest/download/TokenBurn.zip)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Donate](https://img.shields.io/badge/Donate-support-ffb340)](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

⭐ If TokenBurn saves you from a surprise invoice, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it genuinely helps others find it.

<img src="docs/island-showcase.png" width="520" alt="TokenBurn Dynamic Island with a glass bolt, live rates, connected app rows, spike alerts and settings">

<p>
  <img src="docs/app-menu.png" width="410" alt="TokenBurn popover in Ember theme: 1W interactive CoreGraphics trace, /key/info virtual-key budget bar, Open & live apps, Top models, and 5-icon footer (Expand Dashboard, Copy, Dynamic Island, Prefs, and ⋯ menu)">
  &nbsp;&nbsp;
  <img src="docs/app-menu-litellm.png" width="410" alt="TokenBurn popover in LiteLLM Dark theme: #0117BE period switcher, interactive usage traces, /key/info budget burn-down, and table-style Top models card">
</p>

</div>

---

No dashboard tab to babysit. No `kubectl get wallet`. Just the menu bar you're already staring at, now telling you the truth about your burn rate.

## What's new in 4.0.2

Already using TokenBurn? Choose **Check for Updates** in the Mac app, then **Update & Relaunch**.

| Dashboard | What you can do |
| --- | --- |
| Overview | Check projected spend against your monthly limit, review billing and compare two weeks of project activity. |
| Live | Follow requests from harness to model, inspect sessions and check local compute. |
| Models | Compare measured rates and estimate the difference if you moved 10%, 20% or 30% of tokens. Routing stays under your control. |
| Budgets | Review subscriptions, API charges and key or team budget runway. |

Use **⌘K** to jump to a tool. Find custom sources and app logos in Settings. Use Overview → Export for a shareable PNG or offline snapshot.

Weekly comparisons require two complete UTC weeks of observations. Cost scenarios use attributed billed rates and assume unchanged token volume. Test the alternative model on your workload before switching.

**Every feature is free.** [Set up advanced features](docs/insights.md) · [Support development](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

## ✨ Three Native Surfaces

- **Floating Dynamic Island:** Draggable, magnetic snap-to-grid capsule with theme-matched glow (`Ember`, `LiteLLM Dark`, `LiteLLM Light`), pulsing circular active-harness logos, 12-bar sparkline, and an expandable live drawer. Automatically re-anchors when external monitors disconnect.
- **Menu Bar Pill & Popover:** Live output `tok/s` and tier-colored `$/hr` in your status bar, opening a self-sizing popover with `1D / 1W / 1M / 1Y` CoreGraphics usage traces, `/key/info` virtual-key budget burn-down, open AI apps, and Top 5 models.
- **Native Expanded App (`⌘D`):** One-click expansion into a native `WKWebView` macOS app window (backed by loopback-only `127.0.0.1:48321`) comparing actual LiteLLM spend against cache-aware Direct API retail estimates, with daily curves, sortable app/model breakdowns, and CSV export.

## 🎨 LiteLLM-Inspired Themes & Virtual-Key Budgets

Click the menu bar pill → **Prefs… (`⌘,`) → Theme → LiteLLM Dark** (or **LiteLLM Light**) → **Save**:
- **LiteLLM Light (default), LiteLLM Dark & Ember:** `LiteLLM Light` (`#f1f5f9` / `#ffffff` + `#0117BE` LiteLLM Blue) is now the default theme, with a blue menu-bar bolt, a table-style Top models card (`Model` / `Tokens` / `Spend`), and a matching `⌘D` web dashboard. `LiteLLM Dark` (`#090b10` / `#111420`) and `Ember` (dark obsidian + amber) remain available in **Prefs… (`⌘,`)**.
- **Virtual-key budget & rate-limit bar (`/key/info`):** When your LiteLLM virtual key has a `max_budget`, `rpm_limit`, or `tpm_limit`, TokenBurn automatically shows a live budget burn-down bar (`Budget (7d) $184.20 / $500.00`), time until `budget_reset_at`, and `RPM` / `TPM` headroom.
- **`Mine / All` proxy scope:** On shared team proxies, switch **Prefs… → Proxy Scope → Mine only** to filter `/spend/logs/ui` and `/user/daily/activity` to your own `user_id` resolved from `/key/info`.

<div align="center">
<img src="docs/dashboard.png" width="840" alt="TokenBurn Studio overview with sample spend, estimated savings, usage, budgets and live sessions">
</div>

## 🔥 The Menu Bar Pill

The status pill shows what your models are generating **right now** — `tok/s` and what that rate **costs per hour** — and its color heats up with your burn rate across every theme:

| Burn rate | Pill color | Vibe |
|---|---|---|
| **< $1/hr** | default ink | 🟢 Steady. Sip your coffee. |
| **$1–$5/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ffb340"> **amber** | 🟠 Warm. Maybe see what's parallel-running. |
| **$5+/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ff5c47"> **red** | 🔴 Your cue to close half your agent tabs. |

One glance and you know: is this session a drip, a stream, or a firehose?

## 📦 What's Inside (One Menu, Zero Clutter)

| Row in the popover | What it does |
|---|---|
| **Status pill** | Live tok/s and $/hr, updated every second (blue bolt in LiteLLM themes, amber bolt in Ember) |
| **1D / 1W / 1M / 1Y pills** | Segmented selector inside the popover; updates everything in place (`1–4` or `←`/`→` keys) |
| **CoreGraphics burn chart** | Hover over a usage trace to inspect a time bucket. The upper trace includes local usage. |
| **Virtual-key budget bar** | Automatic `/key/info` budget burn-down, reset countdown, and `RPM` / `TPM` headroom when configured |
| **Open & Live apps** | Running AI apps (`Antigravity`, `Factory`, `Grok Bot`, `Vilya`, `Cursor`, `Codex`, `Claude`, `Ollama`, plus custom `apps.json` rules) and active proxy streams |
| **Top models** | Top 5 most-used models for the selected period (proportional fill bars in Ember; `Model` / `Tokens` / `Spend` table in LiteLLM themes) |
| **LiteLLM status** | Connection dot + poll age (full proxy URL and active local sources in tooltip) |
| **Open Dashboard…** `⌘D` | Loopback-only dashboard (`127.0.0.1:48321`) with dual-axis charts, all retained apps & models, Direct API list price vs. actual spend, and CSV export |
| **Refresh** `⌘R` (status-line icon) / **Copy** `⌘C` | Flashes in place without closing the popover |
| **⋯ menu** → **Export CSV…** / **Quit** | Your data, your file, whenever you want it |
| **Prefs…** `⌘,` | Theme, scope, spike alerts, notification settings, launch at login, and **Reveal History File** |
| **Burn-spike alerts** | Local notification when uncached burn tops **200 tok/s & 3× 5m avg** OR **$/hr ≥ $5/hr**, naming the culprit app + model |
| **Themes & Scope** | `Prefs…` (`⌘,`) → **Theme** (`Ember`, `LiteLLM Dark`, `LiteLLM Light`) and **Proxy Scope** (`All` or `Mine only`) |

## 🚀 Quick Start

```bash
brew install --cask TJCurnutte/tap/tokenburn
```
*(No Homebrew? `curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh`)*

Press **`⌘,`** (Prefs) only if needed — TokenBurn **auto-detects** your LiteLLM URL & key from Factory Droid, Claude Code, Hermes, Codex, OpenCode, Continue, Aider, `.env`, or `~/.zshrc` (and runs cleanly in **Local-Only Mode** tracking Antigravity, Claude Code, and Codex when no proxy is configured).

<details>
<summary><b>Manual <code>.zip</code> download</b></summary>

[Download `TokenBurn.zip` from GitHub Releases](https://github.com/TJCurnutte/tokenburn/releases/latest/download/TokenBurn.zip) → move **TokenBurn** to **Applications**. On first launch of a browser download, allow TokenBurn in **System Settings → Privacy & Security → Open Anyway** or run `xattr -dr com.apple.quarantine /Applications/TokenBurn.app`.
</details>

> **Using a non-admin LiteLLM virtual key?** If TokenBurn reports `HTTP 403 — virtual key needs get_spend_routes permission`, grant spend-log read access when generating or updating the key:
> ```bash
> curl -X POST "$LITELLM_BASE_URL/key/update" \
>   -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
>   -H "Content-Type: application/json" \
>   -d '{"key": "sk-...", "permissions": {"get_spend_routes": true}}'
> ```

## ⚙️ CLI, Environment Variables & Custom Apps

| Flag / Variable / File | Purpose |
|---|---|
| `--once` / `--once-fast` | Runs a hermetic read-only diagnostic pass against your configured proxy + local history, prints a summary, and exits without writing `history.json` |
| `--export-csv /path/out.csv` | Exports full daily history (RFC-4180 UTF-8 CSV with per-model columns) and exits |
| `LITELLM_BASE_URL` / `LITELLM_PROXY_URL` | Fallback proxy URL (also auto-discovers non-direct proxy URLs from `OPENAI_BASE_URL`, `ANTHROPIC_BASE_URL`, and `~/.claude/settings.json`, stripping trailing `/v1`) |
| `LITELLM_API_KEY` / `LITELLM_MASTER_KEY` | Bearer key read at runtime (paste directly in `Prefs…` to save `0600` to `~/.config/tokenburn/.env`, or auto-discovered across `~/.config/tokenburn/.env`, `~/.litellm/.env`, `~/.config/litellm/.env`, `~/litellm/.env`, `~/.env`, and `~/.hermes/.env`) |
| `TOKENBURN_NO_AUTOUPDATE=1` | Disables the background SHA-256 + codesign-verified `version.json` update check |
| `TOKENBURN_THEME` | Overrides the active theme (`ember`, `litellm`, or `litellm-light`) for the current process |
| `TOKENBURN_RENDER` | Offscreen QA hook: writes a deterministic popover fixture (`.png`) or themed dashboard page (`.html`) to the given path and exits (`TOKENBURN_RENDER_BUDGET=1` includes a sample `/key/info` budget bar) |
| `TOKENBURN_TRACE=1` | Prints launch and first-poll timing milestones to stdout |
| `~/.config/tokenburn/apps.json` | Optional JSON array of `{ "bundleID", "name", "linked", "mode", "disabled" }` entries to add, override, or hide watched local apps (also read from `~/Library/Application Support/TokenBurn/apps.json`) |

## 🛠 Build from Source

One Swift file. Zero dependencies. No Xcode project.

```bash
git clone https://github.com/TJCurnutte/tokenburn.git
cd tokenburn
./build.sh
```

<details>
<summary><b>▸ Testing & Release Verification</b></summary>

```bash
python3 tests/headline_check.py        # display, parsing, wake, security & theme pins
python3 tests/ab_fixture_check.py      # deterministic A/B fixtures
python3 tests/replay_check.py --check  # parity vectors vs reference impl
python3 tests/virtual_env_matrix.py    # hermetic multi-environment & auto-detector matrix
./scripts/release-verify.sh            # Universal slices, minos 13.0, codesign, version.json & checksum gate
```

All four run offline and deterministically. `tests/ab_check.py` adds a live A/B pass against a real proxy when configured.
</details>

## 🔒 Privacy

Optional shared-folder reporting writes device-level aggregate amounts, token counts and timestamps to the location you select. See [the reporting guide](docs/insights.md) before enabling it.

TokenBurn sends **zero analytics or usage telemetry**. Network requests go to configured LiteLLM proxies (plus binding its local-only dashboard to `127.0.0.1:48321` with loopback `Host`-header + CSRF token verification), alongside a lightweight launch/12h update check against GitHub Releases (`https://github.com/TJCurnutte/tokenburn/releases/latest/download/version.json`, falling back to `https://tokenburn.neural-forge.io/downloads/version.json`) that verifies SHA-256 and bundle code signatures before updating (opt out anytime with `TOKENBURN_NO_AUTOUPDATE=1`). To merge non-proxy usage without double-counting, TokenBurn reads local telemetry files on your Mac if present (`Antigravity` conversation SQLite DBs, `Factory` session JSONs, `Codex` SQLite state, and `Claude Code` JSONL transcripts) and stores aggregated daily totals locally in `~/Library/Application Support/TokenBurn/history.json` (`0600`).

## 📄 License & Disclaimer

Released under the [MIT License](/LICENSE) — see [`CHANGELOG.md`](/CHANGELOG.md) for release history.

*TokenBurn is an independent open-source project and is not affiliated with or endorsed by BerriAI, Inc. LiteLLM is a trademark of BerriAI, Inc.*

---

<div align="center">

Made by <b>Travis Curnutte</b> · Neural Forge · <a href="https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800">Support TokenBurn</a>

</div>
