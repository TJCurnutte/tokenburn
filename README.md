<img src="docs/banner.png" width="100%" alt="TokenBurn — live LiteLLM token usage and $/hr in your macOS menu bar">

<div align="center">

# ⚡ TokenBurn

**Know what your agents are burning before the invoice does.**

*Live tok/s and $/hr in your macOS menu bar · tokens burned per day, week, month, or year · sparkline included.*

[![macOS](https://img.shields.io/badge/macOS-13%2B-black?logo=apple&logoColor=white)](https://tokenburn.neural-forge.io)
[![Swift](https://img.shields.io/badge/Swift-5-orange?logo=swift&logoColor=white)](/main.swift)
[![Version](https://img.shields.io/badge/version-2.1-blue)](https://tokenburn.neural-forge.io)
[![Download](https://img.shields.io/badge/download-zip-success)](https://tokenburn.neural-forge.io/downloads/TokenBurn.zip)
[![Stars](https://img.shields.io/github/stars/TJCurnutte/tokenburn?style=social)](https://github.com/TJCurnutte/tokenburn/stargazers)
[![Donate](https://img.shields.io/badge/Donate-support-ffb340)](https://donate.stripe.com/4gM4gAf3J6SR1kjdB08k800)

⭐ If TokenBurn saves you from a surprise invoice, **[star the repo](https://github.com/TJCurnutte/tokenburn)** — it genuinely helps others find it.

<img src="docs/app-menu.png" width="520" alt="TokenBurn's one menu: a tokens-burned summary with sparkline, LiteLLM connection status, and quick actions like Refresh Now, Copy Summary, and Export CSV">

</div>

---

No dashboard. No browser tab. No `kubectl get wallet`. Just the menu bar you're already staring at, now telling you the truth about your burn rate.

## 🚅 LiteLLM Theme (new in 2.1)

TokenBurn reads the LiteLLM proxy's spend logs, so it now has a theme that looks like LiteLLM too. Open **Prefs… → Theme → LiteLLM**: LiteLLM Blue (`#0117BE`) controls on deep navy, a table-style Top Models card (model · tokens · spend), and a matching ⌘D dashboard. Burn-tier heat colors don't change: orange and red still mean money.

<div align="center">
<img src="docs/app-menu-litellm.png" width="420" alt="TokenBurn popover in the LiteLLM theme: LiteLLM Blue period switcher and Open Dashboard button, a LiteLLM badge next to the title, and a table-style Top models card on deep navy">
</div>

## 🔥 The Menu Bar Pill

The status pill shows what your models are generating **right now** — `tok/s` and what that rate **costs per hour** — and its color heats up with your burn rate:

| Burn rate | Pill color | Vibe |
|---|---|---|
| **< $1/hr** | default ink | 🟢 Steady. Sip your coffee. |
| **$1–$5/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ffb340"> **amber** | 🟠 Warm. Maybe see what's parallel-running. |
| **$5+/hr** | <img height="10" width="10" src="https://img.shields.io/badge/-%20-ff5c47"> **red** | 🔴 Your cue to close half your agent tabs. |

One glance and you know: is this session a drip, a stream, or a firehose?

## 📦 What's Inside (One Menu, Zero Clutter)

| Row in the popover | What it does |
|---|---|
| **Status pill** | Live tok/s and $/hr, updated every second |
| **1D / 1W / 1M / 1Y pills** | Segmented selector inside the dark obsidian popover, updates in place |
| **CoreGraphics burn chart** | Stacked Proxy (amber) + Local (emerald) bars from local history |
| **Open & Live apps** | Shows running AI apps (`Antigravity`, `Factory`, `Grok Bot`, `Vilya`, `Codex`, `Claude`) and live streaming streams |
| **Top models** | Top 5 most-used models for the selected period with proportional fill bars |
| **LiteLLM status** | Connection dot + poll age (full proxy host in tooltip) |
| **Open Dashboard…** `⌘D` | Built-in local dashboard (`127.0.0.1:48321`) with dual-axis charts, all retained apps & models, direct-vs-actual cost, and CSV export |
| **Refresh** `⌘R` / **Copy** `⌘C` | Flashes in place without closing the popover |
| **Export CSV…** / **History File** | Your data, your file, whenever you want it |
| **Burn-spike alerts** | Local notification when uncached burn tops **200 tok/s & 3× 5m avg** OR **$/hr ≥ $5/hr**, naming the culprit app + model |
| **Launch at Login** | Exactly what it says |
| **🚅 LiteLLM theme** | `Prefs…` → Theme → LiteLLM: LiteLLM Blue accents, table-style top models, matching dashboard. Ember stays the default |

<details>
<summary><b>▸ Inside the dark popover (it's compact)</b></summary>

```
⚡ ~45 tok/s · $0.0042/hr       ← status bar pill

⚡ TokenBurn             ⚡ 38 tok/s · $0.0022/hr
[ 1D ]  [ 1W ]  [ 1M ]  [ 1Y ]
┌─────────────────────────────────────────┐
│ TOKENS BURNED · 1 WEEK    $12.49 burned │
│ 18.76B tok                 167.7k reqs  │
│                            1.97B local  │
│  ▄  ▆  ▄  █  ▇  █  ▆                    │
└─────────────────────────────────────────┘
OPEN & LIVE
● Factory 28k/s   ● Antigravity 595.3M   ● Grok Bot cloud
┌─────────────────────────────────────────┐
│ TOP MODELS               TOKENS · SPEND │
│ gemini-4-neon             936.2M  local │
│ GLM-5.3                   814.0M  $0.47 │
│ gemini-4-hydrogen         631.9M  local │
└─────────────────────────────────────────┘
● LiteLLM · polled 0s ago
[ Open Dashboard… ⌘D ] [ Refresh ⌘R ] [ Copy ⌘C ]
[Export CSV…] [History File] [Prefs… ⌘,] [Notifications…]
[✓ Spike Alerts] [✓ Launch at Login]      [Quit ⌘Q]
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
