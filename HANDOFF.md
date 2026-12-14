# HANDOFF — TokenBurn `litellm-theme` branch (2026-12-13, antigravity)

**State:** SHIPPED as v2.1 (2026-12-13): merged to main, `./build.sh --release`, pushed, site deployed via `vercel deploy --prod` (site is NOT git-connected; deploy manually). Ember stays the default.

## What changed (main.swift)
- `TBTheme` (ember | litellm), persisted at UserDefaults `theme`; `TOKENBURN_THEME` env overrides.
- `TB` tokens are theme-aware; brand uses go through `accent*`/`accentText`/`localSeries`; amber/rose stay semantic (warnings).
- LiteLLM theme: LiteLLM Blue #0117BE fills, navy surfaces, "LiteLLM" header badge, sentence-case card titles,
  table-style Top models (MODEL/TOKENS/SPEND header, hairline dividers, thin usage bars), blue menu-bar bolt,
  dashboard variant `DashboardServer.dashboardHTMLLiteLLM` (derived from the Ember page).
- Prefs window: Theme popup (staged, applied on Save → `PopoverController.rebuildContent()`).
- Fix: app chips pin their width (single-chip rows no longer stretch).
- Design-QA hook: `TOKENBURN_RENDER=/x.png [TOKENBURN_THEME=litellm] TokenBurn` renders the popover fixture to PNG and exits;
  `.html` path writes the themed dashboard page.

## Next
- Not yet done: live click-through of the Prefs theme switch in the installed app.
