<div align="center">

# ⚡ TokenBurn

**Your AI burn rate, live in the macOS menu bar.**

*Tokens per second · dollars per hour · RAM & CPU — right next to the clock.*

[![macOS](https://img.shields.io/badge/macOS-13%2B-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-1.3-blue)](#)
[![Download](https://img.shields.io/badge/download-zip-success)](https://tokenburn.neural-forge.io)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Sponsor](https://img.shields.io/badge/sponsor-%E2%9D%A4-pink?logo=github)](https://github.com/sponsors/TJCurnutte)

> ⭐ If TokenBurn is useful to you, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it helps others find it.

<img src="docs/hero.svg" width="720" alt="TokenBurn in the macOS menu bar">

</div>

---

One glance while you work: what your models are generating **right now**, what it's costing **per hour**, and how your Mac is holding up. No dashboard, no browser tab — just a menu bar item.

## What it shows

| In the menu | What it means |
|---|---|
| **Output** | Generated tokens per second — the live headline number |
| **Burn** | Uncached input + output tok/s, so cache re-reads don't inflate it |
| **Cost** | Current $/hr and spend today, from LiteLLM's own numbers |
| **System** | RAM used out of your total, and live CPU load |
| **clients** | Top token consumers in the live window |
| **History** | Daily totals, sparkline, and exportable CSV |

<details>
<summary><b>▸ The whole menu (it's short)</b></summary>

```
⚡ 156 tok/s          ← menu bar

Live · last 60s
Output    156 tok/s  generated
Burn      1.2k tok/s  uncached in + out
5m avg    480 tok/s  ·  peak 1.1k (5m ago)
Cost      $0.42/hr  5-min $0.60/hr · $2.40 today
System    RAM 14.2/32.0 GB · CPU 12%
────────────────────────────
clients:  Editor 860 · CLI 340
History (1 Week): 1.42M tok · $1.27
  ▁▂▃▅▆█▆▅▃▂
LiteLLM · polled 3s ago
────────────────────────────
Details ▸  (platforms, models, ranges, files)
Refresh Now  ⌘R
Copy Summary ⌘C
Export CSV…  Preferences…  Quit ⌘Q
```

Everything else — per-client and per-model breakdowns, chart ranges,
history files — lives one click away under **Details**.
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
