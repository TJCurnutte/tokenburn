<div align="center">

# ⚡ TokenBurn

**Your AI burn rate, live in the macOS menu bar.**

*Tokens per second and dollars per hour in the status bar · tokens burned per day, week, month, or year — right next to the clock.*

[![macOS](https://img.shields.io/badge/macOS-13%2B-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-1.5-blue)](#)
[![Download](https://img.shields.io/badge/download-zip-success)](https://tokenburn.neural-forge.io)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Sponsor](https://img.shields.io/badge/sponsor-%E2%9D%A4-pink?logo=github)](https://github.com/sponsors/TJCurnutte)

> ⭐ If TokenBurn is useful to you, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it helps others find it.

<img src="docs/app-menu.png" width="720" alt="TokenBurn's one menu: tokens-burned summary with sparkline, LiteLLM status, and quick actions">

</div>

---

One glance while you work: what your models are generating **right now**, and how much they've burned over the **last day, week, month, or year**. No dashboard, no browser tab — just a menu bar item.

## What it shows

| Where | What it means |
|---|---|
| **Status bar** | Generated tokens per second and live $/hr — the headline numbers |
| **Tokens burned** | Last day, week, month, or year — click the summary row to cycle through them |
| **Sparkline** | The selected period charted live, from your local history |
| **Status** | LiteLLM connection state and how recently the proxy was polled |
| **History** | Daily totals stay on your Mac and export to CSV |

<details>
<summary><b>▸ The whole menu (it's short)</b></summary>

```
⚡ 156 tok/s · $0.52/hr          ← status bar

Tokens burned • 1 Week: 13.4M tok
  ▁▂▃▅▆█▆▅▃▂
click to cycle • day/week/month/year
LiteLLM • polled 3s ago
────────────────────────────
Refresh Now    ⌘R
Copy Summary   ⌘C
Export CSV…     Open History File
Preferences…    Notification Settings…
✓ Burn-spike alerts
✓ Launch at Login
Quit TokenBurn
```
</details>

## Get started

1. [Download TokenBurn](https://tokenburn.neural-forge.io) → unzip → drag to **Applications**
2. **Preferences…** in the menu bar → paste your LiteLLM proxy URL, choose the file holding your `LITELLM_API_KEY`
3. **Test Connection** → Save. Done.

## Build from source

```bash
git clone https://github.com/TJCurnutte/tokenburn.git
cd tokenburn
./build.sh
```

The whole app is one Swift file (`main.swift`). No dependencies, no package manager, no config files.

<details>
<summary><b>▸ Testing</b></summary>

```bash
python3 tests/headline_check.py    # display, parsing, wake, exclusion pins
python3 tests/ab_fixture_check.py  # deterministic A/B fixtures
python3 tests/replay_check.py --check  # parity vectors vs reference impl
```

All three are offline and deterministic; `ab_check.py` adds a live A/B pass against a real proxy when you have one.
</details>

## Privacy

TokenBurn talks to your LiteLLM proxy and nothing else. History stays on your Mac as a local file; the app writes no logs, makes no analytics calls, and asks for no network beyond the proxy you configure.

---

<div align="center">

Made by **Travis Curnutte** · Neural Forge · [Sponsor on GitHub](https://github.com/sponsors/TJCurnutte)

</div>
