# HANDOFF — TokenBurn v2.3 (2026-12-14, antigravity)

**State:** v2.3 declutter shipped (see below). Popover footer is 1 row / 4 controls (`Open Dashboard…`, `Copy`, `Prefs…`, `⋯` menu with Export CSV + Quit); Refresh is an icon on the status line; Alerts/Notifications/Login/History live in Prefs; `Open & live` chips are single-row with `+N` overflow. Tests: `headline_check.py` 30/30, `ab_fixture_check.py` 4/4, `replay_check.py --check` 5/5. GUI click-through of `⋯` / Prefs was NOT automated — click-test once by hand.

---
(previous handoff, v2.2)

# HANDOFF — TokenBurn `v2.2-cohort-fixes` (2026-12-14, antigravity)

**State:** SHIPPED as v2.2 (2026-12-14): merged to `main`, `./build.sh --release` (app running v2.2), tagged `v2.2` + published GitHub Release, deployed Vercel prod (`tokenburn.neural-forge.io`), and verified via `./scripts/release-verify.sh --live`.

## What changed in v2.2 (resolving all cohort P1/P2/P3 findings + first-party LiteLLM features)
- **Legal & Brand:** Added `MIT` `LICENSE`, `CHANGELOG.md`, `for LiteLLM` outlined compatibility pill (dropped `🚅` co-brand lockup), and explicit independence + BerriAI trademark disclaimer across `README.md`, `site/index.html`, `site/index.md`, and `site/llms.txt`.
- **First-Party LiteLLM `/key/info` & Scoping:** Automatic `GET /key/info` virtual-key budget burn-down bar (`Budget (7d) $spend / $max_budget`), reset countdown, `RPM`/`TPM` headroom (`BudgetStripView`), and `Prefs… → Proxy Scope` (`All accessible logs` vs `Mine only` filtering `/spend/logs/ui` and `/user/daily/activity` by `user_id`).
- **3 Themes (`Ember`, `LiteLLM Dark`, `LiteLLM Light`):** Refined neutral dark-slate `LiteLLM Dark` (`#090b10` / `#111420` + `#0117BE`), new `LiteLLM Light` (`#f1f5f9` / `#ffffff` + `#0117BE`) with matching `⌘D` dashboard, taller `26pt` table rows, `T`/`P` `bigFmt` + `compactMoney`, ghost utility footer, immediate status-bar bolt refresh on `Save` (`lastStatusTitle = ""`), `NSColor.labelColor` in `PrefsEditor`, and macOS `Increase Contrast` / `Reduce Transparency` support.
- **CPU, Polling & Security:** Narrowed fast-poll `lookback` (`420s` → `120s`), added fleet-safe jittered `5s` idle cadence (`1s` when streaming or popover open), gated `.userInitiated` activity assertions on `popoverOpen`, dirty-checked status-bar tooltip/AX updates, split HTTP `401` vs `403` (`get_spend_routes`), stripped internal Telnyx `defaultBaseURL` (now `http://localhost:4000` with `LITELLM_BASE_URL` env/envFile fallback), externalized custom apps via `~/.config/tokenburn/apps.json`, hardened `127.0.0.1:48321` against DNS-rebinding (`Host` header check + CSP/nosniff/DENY), and added site CSP.
- **Release Packaging & CI:** `build.sh` uses `ditto -c -k --norsrc --keepParent` (asserts zero `._*` AppleDouble entries), writes filename-only `.sha256` (`shasum -c` compatible), stamps `dateModified` & `sitemap.xml`, runs offline test suites before packaging; added `scripts/release-verify.sh`, `.github/workflows/verify.yml`, and fresh `1600x900` v2.2 `site/og.png`.

## Important Deploy Note for Travis's Local Machine
- Because `Config.defaultBaseURL` is now `http://localhost:4000` (and `defaults read local.tokenburn baseURL` is currently `""`), deploying locally must also set `defaults write local.tokenburn baseURL "http://litellm-aiswe.query.prod.telnyx.io:4000"` so Travis's own Mac continues polling his Telnyx LiteLLM proxy seamlessly.
- Keychain currently has `Apple Development` and `Vilya Dev Signing` identities, not a `Developer ID Application` distribution certificate, so Apple notarization/Homebrew official cask submission still requires installing a `Developer ID Application` cert.
