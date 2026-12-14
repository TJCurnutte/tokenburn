<img src="docs/banner.png" width="100%" alt="TokenBurn — live LiteLLM token usage and $/hr in your macOS menu bar">

<div align="center">

# ⚡ TokenBurn

**Know what your agents are burning before the invoice does.**

*Live tok/s and $/hr in your macOS menu bar · switch 1D, 1W, 1M, or 1Y in place · virtual-key budget bar & sparkline included.*

[![macOS](https://img.shields.io/badge/macOS-13%2B-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-2.5-blue)](https://tokenburn.neural-forge.io)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](/LICENSE)
[![Download](https://img.shields.io/badge/download-zip-success)](https://tokenburn.neural-forge.io/downloads/TokenBurn.zip)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Donate](https://img.shields.io/badge/Donate-support-ffb340)](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

⭐ If TokenBurn saves you from a surprise invoice, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it genuinely helps others find it.

<img src="docs/app-menu.png" width="520" alt="TokenBurn's popover: a tokens-burned summary with stacked CoreGraphics bar chart, open AI apps, top models, LiteLLM connection status, and a single-row action bar (Open Dashboard, Copy, Prefs, and a ⋯ menu)">

</div>

---

No dashboard tab to babysit. No `kubectl get wallet`. Just the menu bar you're already staring at, now telling you the truth about your burn rate.

## 🎨 LiteLLM-Inspired Themes & Virtual-Key Budgets (v2.2)

Click the menu bar pill → **Prefs… (`⌘,`) → Theme → LiteLLM Dark** (or **LiteLLM Light**) → **Save**:
- **LiteLLM Dark & LiteLLM Light:** `#0117BE` primary controls paired with neutral dark-slate (`#090b10` / `#111420`) or clean light (`#f1f5f9` / `#ffffff`) surfaces, a blue menu-bar bolt, a table-style Top models card (`Model` / `Tokens` / `Spend`), and a matching `⌘D` web dashboard. **Ember** (dark obsidian + amber) remains the default.
- **Virtual-key budget & rate-limit bar (`/key/info`):** When your LiteLLM virtual key has a `max_budget`, `rpm_limit`, or `tpm_limit`, TokenBurn automatically shows a live budget burn-down bar (`Budget (7d) $184.20 / $500.00`), time until `budget_reset_at`, and `RPM` / `TPM` headroom.
- **`Mine / All` proxy scope:** On shared team proxies, switch **Prefs… → Proxy Scope → Mine only** to filter `/spend/logs/ui` and `/user/daily/activity` to your own `user_id` resolved from `/key/info`.

<div align="center">
<img src="docs/app-menu-litellm.png" width="420" alt="TokenBurn popover in the LiteLLM Dark theme: blue period switcher and Open Dashboard button, a 'for LiteLLM' compatibility badge, periwinkle + sky-blue stacked chart, and a table-style Top models card">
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
| **CoreGraphics burn chart** | Stacked Proxy + Local bars (amber + emerald in Ember; periwinkle + sky blue in LiteLLM themes) |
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

1. [Download TokenBurn](https://tokenburn.neural-forge.io) → unzip → drag **TokenBurn** to **Applications** and open it.
2. Click the menu bar pill → **Prefs… (`⌘,`)** → enter your LiteLLM proxy URL (default `http://localhost:4000`, or set `LITELLM_BASE_URL` in your env file) and choose the file holding `LITELLM_API_KEY`.
3. Click **Test Connection**, then **Save**. Done — the pill goes live.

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
| `--once` | Runs a read-only diagnostic pass against your configured proxy + local history, prints a summary, and exits |
| `--export-csv /path/out.csv` | Exports full daily history (RFC-4180 UTF-8 CSV with per-model columns) and exits |
| `LITELLM_BASE_URL` | Fallback proxy URL (read from your configured `.env` file or process environment when `Prefs…` Base URL is blank) |
| `LITELLM_API_KEY` | Bearer key read at runtime from your `.env` file (auto-discovered from `~/.config/tokenburn/.env`, `~/.litellm/.env`, `~/.env`, or `~/.hermes/.env`) or process environment |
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
./scripts/release-verify.sh            # zip, codesign, checksum & version stamp gate
```

All four run offline and deterministically. `tests/ab_check.py` adds a live A/B pass against a real proxy when configured.
</details>

## 🔒 Privacy

TokenBurn makes network requests **only** to the LiteLLM proxy URL you configure (plus binding its local-only dashboard to `127.0.0.1:48321` with strict loopback `Host`-header verification). To merge non-proxy usage without double-counting, TokenBurn also reads local telemetry files on your Mac if present (`Antigravity` conversation SQLite DBs, `Factory` session JSONs, `Codex` SQLite state, and `Claude Code` JSONL transcripts) and stores aggregated daily totals in `~/Library/Application Support/TokenBurn/history.json`. No analytics, no telemetry uploads, no third-party servers.

## 📄 License & Disclaimer

Released under the [MIT License](/LICENSE) — see [`CHANGELOG.md`](/CHANGELOG.md) for release history.

*TokenBurn is an independent open-source project and is not affiliated with or endorsed by BerriAI, Inc. LiteLLM is a trademark of BerriAI, Inc.*

---

<div align="center">

Made by <b>Travis Curnutte</b> · Neural Forge · <a href="https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800">Support TokenBurn</a>

</div>
