# TokenBurn — LiteLLM token usage and burn rate in your Mac menu bar

TokenBurn shows your LiteLLM token usage live in the macOS menu bar: output tok/s, uncached burn rate, cost per hour, top clients, plus RAM and CPU. Free and open source.

## What the menu shows

- **Output** — generated tokens per second, the live headline number
- **Burn** — uncached input + output tok/s, so cache re-reads don't inflate it
- **5m avg / peak** — five-minute average burn and the peak rate with its age
- **Cost** — current $/hr, 5-minute $/hr, and spend today from LiteLLM's own numbers
- **System** — RAM used out of your total and live CPU load, updated every second
- **clients** — top token consumers in the live window
- **History** — daily totals, a sparkline, and CSV export
- **Details** — per-client and per-model breakdowns, chart ranges, history files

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
- Current version: 1.3. Not notarized — see the Gatekeeper note on the site.

## Frequently asked questions

**What is TokenBurn?**
A free, open-source macOS menu bar app that shows your LiteLLM token usage live: output tok/s, uncached burn rate, cost per hour, and top clients.

**How do I monitor LiteLLM token usage on macOS?**
Install TokenBurn, point it at your LiteLLM proxy URL, and choose the file holding your `LITELLM_API_KEY`. Your burn rate appears in the menu bar right away.

**Does TokenBurn collect my data?**
No. TokenBurn talks only to the LiteLLM proxy you configure, and usage history stays on your Mac as a local file.

**What does the System row show?**
RAM used out of your Mac's total (matching Activity Monitor's Memory Used) and live CPU load, updated every second.

## Source

- Repository: <https://github.com/TJCurnutte/tokenburn>
- Build: clone the repo, then `./build.sh`
- Tests: `python3 tests/headline_check.py`, `ab_fixture_check.py`, `replay_check.py --check`
