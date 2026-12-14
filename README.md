<p align="center">
  <a href="https://tokenburn.neural-forge.io/?skipIntro=1"><img src="docs/tokenburn.png" width="100%" alt="TokenBurn for macOS — the floating Dynamic Island showing token rates by app"></a>
</p>

<div align="center">

**Live tok/s and $/hr for LiteLLM and your AI harnesses.**

[**Download for Mac**](https://tokenburn.neural-forge.io/downloads/TokenBurn.zip) · [Try the interactive demo](https://tokenburn.neural-forge.io/?skipIntro=1) · [Release notes](CHANGELOG.md)

[![Version](https://img.shields.io/badge/version-2.4-blue)](CHANGELOG.md)　 macOS 13+ · Apple silicon · [MIT](LICENSE)

</div>

## Floats where you work

Keep the token rate and hourly cost above your editor. Expand the island to see which apps are streaming, or dock it in the menu bar and click the pill to check your budget and top models.

<p align="center">
  <img src="site/island-active.png" width="461" alt="Compact island showing approximately 567 tokens per second and $0.11 per hour">
</p>

<details>
<summary>See the menu bar popover</summary>

<p align="center"><img src="site/popover.png" width="431" alt="One year of token history, daily budget, active apps and top models"></p>

Switch between a day, week, month, and year. The budget bar appears when the proxy reports a virtual-key budget.

</details>

## True proxy &amp; API cost

**Actual Burned** is what LiteLLM billed. **Direct API Est.** estimates what the same proxy traffic would cost at direct model rates, accounting for cached input. Local usage contributes to token totals but stays out of the proxy cost comparison.

[![TokenBurn dashboard showing 23.40 billion tokens, $13.66 billed and a $775.71 Direct API estimate](site/dashboard.png)](https://tokenburn.neural-forge.io/?skipIntro=1)

In the [interactive demo](https://tokenburn.neural-forge.io/?skipIntro=1), choose **Expanded App** to change the date range, compare local and proxy traffic, search models, or export a CSV. The demo uses sample data.

## Get started

1. [Download TokenBurn](https://tokenburn.neural-forge.io/downloads/TokenBurn.zip), unzip it, move the app to Applications, and open it.
2. Open **Preferences** (⌘,). Enter your LiteLLM proxy URL and select the file containing `LITELLM_API_KEY`.
3. Click **Test Connection**, then **Save**.

The Mac download is not notarized. If macOS blocks the first launch, review the warning in **System Settings → Privacy & Security**.

<details>
<summary>Verify the download</summary>

Run this in the folder containing the ZIP and compare the result with the [published SHA-256 checksum](site/downloads/TokenBurn.zip.sha256).

```sh
shasum -a 256 TokenBurn.zip
```

</details>

<details>
<summary>Troubleshoot a 403 from LiteLLM</summary>

If the error mentions `get_spend_routes`, ask your proxy administrator to enable spend-log read access for your virtual key.

</details>

## What stays on your Mac

The app queries your configured LiteLLM proxy and reads local usage records when available, including Codex, Claude Code, Factory, and Antigravity. It stores daily totals in `~/Library/Application Support/TokenBurn/history.json`. The dashboard listens on `127.0.0.1:48321`.

## Configuration

<details>
<summary>CLI commands, environment variables, themes, and custom apps</summary>

| Flag / Variable / File | Purpose |
|---|---|
| `--once` | Runs a read-only diagnostic pass against your configured proxy + local history, prints a summary, and exits |
| `--export-csv /path/out.csv` | Exports full daily history (RFC-4180 UTF-8 CSV with per-model columns) and exits |
| `LITELLM_BASE_URL` | Fallback proxy URL (read from your configured `.env` file or process environment when `Prefs…` Base URL is blank) |
| `LITELLM_API_KEY` | Bearer key read at runtime from your `.env` file (default `~/.hermes/.env`) or process environment |
| `TOKENBURN_THEME` | Overrides the active theme (`ember`, `litellm`, or `litellm-light`) for the current process |
| `TOKENBURN_RENDER` | Offscreen QA hook: writes a deterministic popover fixture (`.png`) or themed dashboard page (`.html`) to the given path and exits (`TOKENBURN_RENDER_BUDGET=1` includes a sample `/key/info` budget bar) |
| `TOKENBURN_TRACE=1` | Prints launch and first-poll timing milestones to stdout |
| `~/.config/tokenburn/apps.json` | Optional JSON array of `{ "bundleID", "name", "linked", "mode", "disabled" }` entries to add, override, or hide watched local apps (also read from `~/Library/Application Support/TokenBurn/apps.json`) |

</details>

## Build from source

Use the Swift compiler from the Xcode Command Line Tools on macOS. The app lives in [main.swift](main.swift).

```bash
git clone https://github.com/TJCurnutte/tokenburn.git
cd tokenburn
./build.sh
```

<details>
<summary><b>Testing and release verification</b></summary>

```bash
python3 tests/headline_check.py        # display, parsing, wake, security & theme pins
python3 tests/ab_fixture_check.py      # deterministic A/B fixtures
python3 tests/replay_check.py --check  # parity vectors vs reference impl
./scripts/release-verify.sh            # zip, codesign, checksum & version stamp gate
```

All four run offline and deterministically. `tests/ab_check.py` adds a live A/B pass against a real proxy when configured.
</details>

---

[Travis Curnutte](https://traviscurnutte.io) · [Neural Forge](https://neural-forge.io) · [MIT License](LICENSE) · [Support TokenBurn](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

TokenBurn is an independent open-source project and is not affiliated with or endorsed by BerriAI, Inc. LiteLLM is a trademark of BerriAI, Inc.
