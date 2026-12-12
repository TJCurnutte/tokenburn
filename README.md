<img src="docs/banner.png" width="100%" alt="TokenBurn — live LiteLLM token usage and $/hr in your macOS menu bar">

<div align="center">

# ⚡ TokenBurn

**Know what your agents are burning before the invoice does.**

*Live tok/s and $/hr in your macOS menu bar · tokens burned per day, week, month, or year · sparkline included.*

[![macOS](https://img.shields.io/badge/macOS-13%2B-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-1.10-blue)](https://tokenburn.neural-forge.io)
[![Download](https://img.shields.io/badge/download-zip-success)](https://tokenburn.neural-forge.io/downloads/TokenBurn.zip)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Donate](https://img.shields.io/badge/Donate-support-ffb340)](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

⭐ If TokenBurn saves you from a surprise invoice, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it genuinely helps others find it.

<img src="docs/app-menu.png" width="520" alt="TokenBurn's one menu: a tokens-burned summary with sparkline, LiteLLM connection status, and quick actions like Refresh Now, Copy Summary, and Export CSV">

</div>

---

No dashboard. No browser tab. No `kubectl get wallet`. Just the menu bar you're already staring at, now telling you the truth about your burn rate.

## 🔥 The Menu Bar Pill

The status pill shows what your models are generating **right now** — `tok/s` and what that rate **costs per hour** — and its color heats up with your burn rate:

| Burn rate | Pill color | Vibe |
|---|---|---|
| **< $1/hr** | default ink | 🟢 Steady. Sip your coffee. |
| **$1–$5/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ffb340"> **amber** | 🟠 Warm. Maybe see what's parallel-running. |
| **$5+/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ff5c47"> **red** | 🔴 Your cue to close half your agent tabs. |

One glance and you know: is this session a drip, a stream, or a firehose?

## 📦 What's Inside (One Menu, Zero Clutter)

| Row in the menu | What it does |
|---|---|
| **Status pill** | Live tok/s and $/hr, updated every second |
| **Tokens burned · period** | Day, week, month, or year — **click to cycle without closing** |
| **Sparkline** | The selected period, charted live from local history |
| **LiteLLM status** | Connection state + how recently the proxy was polled |
| **Top models** | Up to 5 most-used models for the selected period |
| **Open Dashboard…** `⌘D` | Built-in local dashboard (`127.0.0.1:48321`) with open-app status, daily dual-axis charts, all retained apps & models, direct-vs-actual cost, and CSV export |
| **Refresh Now** `⌘R` | Repoll immediately (cancels a wedged fetch, too) |
| **Copy Summary** `⌘C` | One-line snapshot: `output tok/s · burn tok/s · $/hr` |
| **Export CSV…** / **Open History File** | Your data, your file, whenever you want it |
| **Burn-spike alerts** | One local notification when uncached burn tops **200 tok/s and 3× the trailing 5-min average** |
| **Launch at Login** | Exactly what it says |

<details>
<summary><b>▸ The whole menu (it's short)</b></summary>

```
⚡ 156 tok/s · $0.52/hr          ← status pill

Tokens burned • 1 Week: 13.4M tok
  ▁▂▃▅▆█▆▅▃▂
click to cycle • day/week/month/year
LiteLLM • polled 3s ago
  Top models
  claude-sonnet-4   6.8M tok · $4.20
────────────────────────────
Open Dashboard… ⌘D
Refresh Now    ⌘R
Copy Summary   ⌘C
Export CSV…     Open History File
Preferences…    Notification Settings…
✓ Burn-spike alerts
✓ Launch at Login
Quit TokenBurn
```
</details>

## 🚀 Quick Start

1. [Download TokenBurn](https://tokenburn.neural-forge.io) → unzip → drag to **Applications**
2. **Preferences…** in the menu bar → paste your LiteLLM proxy URL, choose the file holding your `LITELLM_API_KEY`
3. **Test Connection** → Save. Done — the pill goes live.

## 🛠 Build from Source

One Swift file. Zero dependencies. No Xcode project.

```bash
git clone https://github.com/TJCurnutte/tokenburn.git
cd tokenburn
./build.sh
```

That's the whole build system: `swiftc` and a `build.sh` that codesigns and drops the app in `~/Applications`.

<details>
<summary><b>▸ Testing</b></summary>

```bash
python3 tests/headline_check.py    # display, parsing, wake, exclusion pins
python3 tests/ab_fixture_check.py  # deterministic A/B fixtures
python3 tests/replay_check.py --check  # parity vectors vs reference impl
```

All three are offline and deterministic. `ab_check.py` adds a live A/B pass against a real proxy when you have one.
</details>

## 🔒 Privacy

TokenBurn talks to your LiteLLM proxy and **nothing else**. History stays on your Mac as a local file. No logs, no analytics, no network calls beyond the proxy you configure — the whole network surface is one URL you typed yourself.

---

<div align="center">

Made by <b>Travis Curnutte</b> · Neural Forge · <a href="https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800">Support TokenBurn</a>

</div>
