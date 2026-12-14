# TokenBurn — LiteLLM token usage and burn rate in your Mac menu bar

TokenBurn shows your LiteLLM token usage live in the macOS menu bar: live tok/s and $/hr in the status bar, and one popover with tokens burned across 1D, 1W, 1M, or 1Y — switch in place, virtual-key budget bar & sparkline included. Free and open source (MIT License).

## What the popover shows

- **Status bar** — generated tokens per second and the live $/hr, color-coded by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above (amber bolt in Ember, blue bolt in LiteLLM themes)
- **1D / 1W / 1M / 1Y pills** — segmented period switcher inside the popover; updates everything in place without closing
- **Burn chart** — CoreGraphics rounded stacked bar chart showing Proxy + Local usage (amber + emerald in Ember; periwinkle + sky blue in LiteLLM themes)
- **Virtual-key budget bar** — automatic `/key/info` budget burn-down (`$spend / $max_budget`), reset countdown, and `RPM` / `TPM` headroom when configured on your key
- **Open & Live apps** — running AI apps (`Antigravity`, `Factory`, `Grok Bot`, `Vilya`, `Cursor`, `Codex`, `Claude`, `Ollama`, plus custom `apps.json` rules) and active proxy streams
- **Top models** — up to five most used models for the selected period (proportional fill bars in Ember; `Model` / `Tokens` / `Spend` table in LiteLLM themes)
- **LiteLLM-inspired themes & scope** — click menu bar pill → **Prefs… (`⌘,`)** → choose **Theme** (`Ember`, `LiteLLM Dark`, or `LiteLLM Light`) and **Proxy Scope** (`All` or `Mine only`) → **Save**
- **Open Dashboard…** — built-in loopback-only dashboard on `127.0.0.1:48321` comparing Direct API list price vs. actual burned, with all retained apps/models and CSV export
- **Status & History** — LiteLLM connection state and poll age; daily totals stay on your Mac and export to CSV

## Install

1. Download: <https://tokenburn.neural-forge.io/downloads/TokenBurn.zip>
2. Unzip, move **TokenBurn** to Applications, and open it.
3. Click the menu bar pill → **Prefs… (`⌘,`)**, enter your LiteLLM proxy URL, and choose the file holding your `LITELLM_API_KEY`.
4. Click **Test Connection**, then **Save**. The burn rate appears in the menu bar right away.
5. Verify the download with its SHA-256: <https://tokenburn.neural-forge.io/downloads/TokenBurn.zip.sha256>

## Facts

- Free and open source (MIT License): <https://github.com/TJCurnutte/tokenburn>
- Requires macOS 13 or later (Apple silicon)
- The whole app is one Swift file (`main.swift`); build with `./build.sh`
- Current version: 2.5 Not notarized — see the Gatekeeper note on the site.

## Frequently asked questions

**What is TokenBurn?**
A free, open-source (MIT) macOS menu bar app that shows your LiteLLM and local AI app token usage live: tok/s and $/hr in the status bar, plus a popover with burn charts, virtual-key budgets, open apps, and top models.

**How do I monitor LiteLLM token usage on macOS?**
Install TokenBurn, click the menu bar pill → **Prefs… (`⌘,`)**, enter your LiteLLM proxy URL, choose the file holding `LITELLM_API_KEY`, click **Test Connection**, and click **Save**.

**Does TokenBurn collect my data?**
No. TokenBurn makes network calls only to the LiteLLM proxy you configure, merges on-device local agent telemetry without uploading anything, and stores daily usage history locally on your Mac.

**What does the summary in the menu show?**
Tokens burned over the last day, week, month, or year using the 1D, 1W, 1M, and 1Y pills, alongside a CoreGraphics stacked bar chart (Proxy + Local), `/key/info` budget & rate-limit headroom, open AI apps, and Top 5 models.

**How do I see what my AI agents are costing per hour?**
TokenBurn displays your live $/hr right next to tok/s in the macOS menu bar and color-codes it by burn tier: default ink under $1/hr, amber from $1 to $5/hr, and red at $5/hr or above.

**Does TokenBurn include a local usage dashboard?**
Yes. TokenBurn automatically runs a loopback-only dashboard on `127.0.0.1:48321` that opens from the popover (Open Dashboard…, `⌘D`), showing open apps, daily charts, all models, CSV export, and Direct API list price versus actual burned.

## Source & Disclaimer

- Repository: <https://github.com/TJCurnutte/tokenburn>
- Build: clone the repo, then `./build.sh`
- Tests: `python3 tests/headline_check.py`, `ab_fixture_check.py`, `replay_check.py --check`, `./scripts/release-verify.sh`
- Disclaimer: TokenBurn is an independent open-source project and is not affiliated with or endorsed by BerriAI, Inc. LiteLLM is a trademark of BerriAI, Inc.
