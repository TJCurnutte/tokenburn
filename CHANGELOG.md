# Changelog

All notable changes to TokenBurn are documented in this file.

## [4.0.2] — 2026-12-21

### Changed
- Compare projected spend with the monthly limit, see app and project trends, and explore routing scenarios based on billed rates.
- Keep Overview, Live, Models and Budgets in the main navigation. Find individual tools with Command-K.
- Review project totals, billing details and forecasts on Overview. Use the Activity selector on Live to inspect sessions, routes, local compute and session costs.
- Inspect measured alternatives in Models. Review subscriptions and budget runway together in Budgets.
- Open Share PNG and Snapshots from Export. Find sources and app logos in Settings.

### Fixed
- Hide unavailable forecasts and redundant model controls. Show an offline indicator when the source is disconnected.
- Keep expanded details open during polling and fit the four main tabs on small screens.

## [4.0.1] — 2026-12-21

### Changed
- **Studio dashboard and Dynamic Island** bring the spend summary, live paths, model comparison, monthly budget and connected Island drawer into the Mac app.
- Use Command-K to find tools. Open the overflow menu for additional views and Export for reports.
- Live paths show the latest recorded source and model where available. Local logs can represent remote inference.

### Fixed
- Count linked app sources once, match their recent model, and keep the overflow menu open during refresh.
- Clear pending details and cached names when masking. Omit bundle identifiers from masked app rows.
- Save JSON reports through a native file picker and keep chart tooltips scoped to the selected source.
- Ignore drag starts in the Island's transparent padding.

## [4.0.0] — 2026-12-21

### Added
- **Four-tab dashboard** with Overview, Live, Models and Budgets. Open Controls for themes, privacy and preferences.
- Inspect recent requests, throughput spikes, project totals, subscriptions and system GPU counters where available.
- Right-click the floating Island to choose a metric. Save a PNG of totals without app or project names.
- Import aggregate snapshots and configure optional custom meters. Read-only Python and MCP tools are separate source downloads. See docs/v4.md.

### Changed
- The dashboard moves sidebar tools into contextual tabs. Existing local history and account settings remain in place.

## [3.1.0] — 2026-12-20

### Added
- **Accounting and attribution:** A local request ledger distinguishes reported charges from unpriced usage, reconciles available history and identifies residual spend. Exact shared request IDs link duplicate observations; unmatched observations are not guessed matches.
- **Operations:** Compare models, monitor the live fleet, inspect session costs where IDs are available, review routing suggestions, check budget runway and reconcile spend. Presentation mode masks identifying labels.
- **Model details:** Inspect reported spend, token mix and latency. Small charges retain sub-cent precision. Retail comparisons cover priced usage only and can show a premium.
- **Gateway detail inspector (`/api/detail`):** Slide-over inspector for app, gateway, and savings cards with 3s auto-refresh, 14-day trend, first-token latency (TTFT), cache-hit percentage, live RPM/TPM, strict secret redaction before render, and click-through from the menu bar popover.
- **LiteLLM team and per-model budgets:** Parse `team_max_budget`, `model_max_budget`, `budget_duration`, and `budget_reset_at` from `GET /key/info` and surface burn-down for teams and individual models alongside the key budget.
- **1D hourly chart, `/api/export.json` and Copy summary:** Hourly-resolution 1D chart, one-click JSON export, and a Copy summary button for shareable usage digests.
- **Keyboard shortcuts and Local-Only banner:** Quick keys across the dashboard and an explicit banner when running without a configured proxy.

### Changed
- **Strict surface exclusivity:** Menu Bar Pill/Popover, Floating Dynamic Island, and Expanded Dashboard are now mutually exclusive — enabling one surface cleanly dismisses the others.
- **Tightened `.mine` proxy scope:** When Proxy Scope is Mine-only, TokenBurn passes the `/key/info` `user_id` to `/spend/logs/ui` as a server-side filter (with key-alias fallback), so scoped views only ingest logs owned by the key.

### Fixed
- **Resilient LiteLLM polling:** Honor HTTP 429 `Retry-After` with a 2–120s backoff, and invalidate the cached virtual key on 401/403 so a rotated key recovers within one poll.
- **Routing:** Distinguish observed proxy requests, subscription mappings, local records, mixed sources and unverified history.
- **Settings:** Cancel closes only Preferences. Deferred focus requests no longer reopen a dismissed window.
- **Detail inspector:** Keep the drawer hidden on launch and distinguish case-sensitive model names.
- **Island dismissal:** Escape and outside-click now dismiss the Floating Dynamic Island reliably.

## [3.0.4] — 2026-12-15

### Changed
- **Menu Bar Pill Dropdown (`PopoverViewController`):** Redesigned to match the clean TokenBurn 3.0 LiteLLM spec: 3D glass lightning bolt in the header, single smooth cobalt area trace with vertical fade and date ticks (`Dec 9`..`Dec 15`), 3-column `Proxy spend | Direct API est. | Est. savings`, clickable rounded `Weekly budget` pill card (`$55.89 left ›`), `Live activity` with `Apps | Models` toggle and 5 full-width app rows (`26×26` circular badges, live `tok/s`, `$/hr`), `● LiteLLM · Work` + `Spike alerts ✓` status row, and `[Open dashboard ↗ | Plans | Island | Settings]` footer.

### Fixed
- **Website Interactive Preview (`site/index.html`):** Removed stray `})(); </style_placeholder>` inside `#dashboard-source` and moved `SAMPLE` + `window.fetch` mock before `poll(true)` so `Expanded App` renders Overview immediately on load.

## [3.0.3] — 2026-12-15

### Fixed
- **macOS 14–27 window focus & popover handoff:** Added unified `TB.activateWindow(_:)` and non-animated `PopoverController.closeImmediately()` so clicking `Plans`, `Prefs…`, or `Expand Dashboard` reliably brings the target window forward and focused; `openPopover()` no longer closes an open Dashboard window, `⌘W` closes the popover cleanly, and `Export CSV…` closes the popover before opening `NSSavePanel`.
- **Dynamic Island click-vs-drag:** Disabled `isMovableByWindowBackground` and added clean `>4pt` drag vs click tracking in `NotchIslandView` so dragging the Island never toggles the drawer mid-drag, plus hover states on drawer buttons and clean Quick Popover toggle.
- **Preferences & Plans (`Subscriptions & Budget`):** Selecting a paid catalog tier or setting a monthly cap now auto-enables subscription tracking; added a `Done` footer on Tabs 1 & 2, `Return` key support in custom tool fields, currency input sanitization (`$300`), in-place custom price updates, and API key + `.env` persistence fixes.
- **Left-Sidebar Dashboard:** Preserved search input focus (`#modelsearch`, `#appsearch`, `#logosearch`) across keystrokes and 3s polls; made `Island | Menu Pill` a non-destructive mode toggle; fixed `1D` chart rendering, `#tooltip` contrast, `Routing` local-vs-proxy labels, `Live sessions` active-now + period table, clickable `App logos` deep-links, and actionable `Preferences` hub.
- **Website Demo (`site/index.html`):** Synced `#dashboard-source` to `v3.0.3`, populated all 5 periods + `Intelligence`, fixed `#themeseg` snap-back, fixed yellow traffic-light event bubbling, and wired all demo buttons.
- **Thread-safety & reliability:** Moved `LocalAgentsSource.persistWatermark()` off main onto its serial queue, serialized `HistoryStore.save(synchronous: true)` via `saveQueue.sync`, made `AppIconLibrary.monogramPNG(for:)` pure CoreGraphics/CoreText, added interactive error alerts to `AutoUpdater`, and cleaned up `WorkspaceInsights` gateway probing.

## [3.0.2] — 2026-12-15

### Fixed
- **Preferences & Plans crash (`openPreferences(initialTab:)`):** Fixed `EXC_BREAKPOINT` / `SIGTRAP` when clicking `Plans`, `Prefs…`, or Dashboard `Edit` / `+ Add plan` / `Configure…` / `Customize in Preferences…` buttons by passing `initialTab` into `PrefsEditor.run(initialTab:)` and guarding `selectTab(_:)` optionals.
- **Live Dashboard theme switching:** Clicking `Light | Dark | Ember` in the Left-Sidebar Dashboard now updates the open `WKWebView` CSS and window appearance instantaneously without resetting the active tab.
- **Native Dashboard CSV export:** Clicking `CSV` inside the native macOS Dashboard window now triggers `NSSavePanel` via `WKNavigationDelegate` instead of navigating the webview.
- **Subscriptions conic dial:** Removed hardcoded sample fallback from `SubscriptionBudgetPrefsView` and wired it to real ledger + calendar-month API spend.

### Added
- **Full v3.0.0 feature parity in Left-Sidebar 3.0 Dashboard:** Restored `Menu Bar Pill`, `Browser`, `Combined` chart mode, `Top models` search & sorting, `Live sessions` (`Applications`) search/sort/share bars, full `Intelligence` insights, and 54-identity `App logos` catalog.

## [3.0.1] — 2026-12-15

### Changed
- **Complete TokenBurn 3.0 Visual Redesign:** Ported the borderless unified Menu Bar Popover (with scrubbable area trace, 3-column Proxy/Direct/Savings strip, conic budget ring, and `Plans` shortcut), the Detached-Drawer Floating Dynamic Island (`7pt` gap + `115°` liquid-glass border), and the Left-Sidebar Expanded App Dashboard (`Overview`, `Live sessions`, `Budgets` with Apple-style Subscriptions conic dial, `Intelligence`, `Gateways`, `Routing`, `App logos`, and `Preferences` + live `Light | Dark | Ember` theme switcher).

## [3.0.0] — 2026-12-15

### Added
- **Free insights and subscriptions** — open Insights & subscriptions in the expanded dashboard for monthly projections, recurring costs, historical comparisons, sustained per-source spike warnings and model benchmarking suggestions.
- **Optional workspace tools** — configure source-to-project mappings, plan value estimates, additional LiteLLM key budget monitors, monthly JSON reports and shared-folder team snapshots. See [setup and limitations](https://github.com/TJCurnutte/tokenburn/blob/main/docs/insights.md). Team budgets are advisory.
- **Annual billing** — choose Annual for catalog plans in Preferences and enter the yearly amount. My plans focuses on configured services.

### Changed
- **Interactive usage traces** replace dense columns in the popover and dashboard. Hover for values and switch between total usage, spend and local versus proxy.
- No paid edition. All features remain MIT licensed. Donations are optional.

## [2.6.4] — 2026-12-15

### Added
- **Optional Subscriptions & Monthly Budget (`Preferences → Subscriptions & Budget`):** 100% opt-in (`enabled = false` by default) local subscription tracker with zero credential or Keychain scraping. Auto-detects installed/active local AI apps (`Claude`, `ChatGPT/Codex`, `Google AI/Antigravity`, `Cursor`, `Factory`, `SuperGrok`, `GitHub Copilot`, `Windsurf`, `Perplexity`), provides 1-click preset tier dropdowns + custom subscriptions + optional monthly budget cap, and persists atomically (`0600`) to `subscriptions.json`.
- **Popover & Dashboard Full-Stack ROI:** When enabled, `BudgetStripView` shows monthly subscription + API spend vs cap (alongside LiteLLM `/key/info` if present), and the Expanded Dashboard (`#substrip`) shows full-stack Direct API-equivalent ROI (`allDirectEstimate` vs prorated subscription + API cost, effective `$/1M tok`, and `% saved`).

### Fixed
- **CLI Status-Item Hide:** `AppDelegate` now hides `NSStatusItem` in `--once-fast` / CLI mode so automated test runs never flash temporary pills in the live macOS menu bar.

## [2.6.3] — 2026-12-15

### Added
- **Shared Local 54-Identity Logo Library (`icons/manifest.json`):** Bundled `55` normalized sRGB icons covering `Antigravity`, `Factory`, `Grok Bot`, `Vilya`, `Cursor`, `Codex`, `Claude`, `Claude Code`, `Hermes`, `Gemini`, `Ollama`, `OpenAI`, `Anthropic`, `OpenRouter`, `GitHub Copilot`, `Windsurf`, `Cline`, `OpenCode`, `LM Studio`, `Mistral`, `DeepSeek`, `Qwen`, `xAI`, `Z.ai`, `MiniMax`, `Kimi`, `Perplexity`, `Groq`, `Cohere`, `Together AI`, `Fireworks AI`, `Hugging Face`, `Meta`, `AWS Bedrock`, `Vertex AI`, `Azure OpenAI`, `Vercel AI Gateway`, `Devin`, `Goose`, `Roo Code`, `Trae`, `Zed`, `Warp`, `iTerm2`, `Ghostty`, `Raycast`, `Python SDK`, `Hark`, and `TokenBurn`, plus installed macOS app lookups (`Terminal`, `VS Code`) and `6` original generic category symbols (`proxy`, `local-model`, `api`, `terminal`, `agent`, `unknown`) with zero runtime network downloads.
- **Native `Preferences → Applications & Logos` Picker & Safe Custom Importer:** Searchable master-detail logo manager with `1×` / `2×` live badge previews, identity provenance & source tags, per-app `Automatic` / `Library` / `Installed App…` / `Choose Image…` / `Reset` controls, and drag-and-drop support (`PNG`, `JPEG`, `ICNS`, `WebP`, and offline script-free/network-free `SVG` normalized to `128×128` sRGB PNGs under `~/Library/Application Support/TokenBurn/`).

### Changed
- **Unified LiteLLM Visual Language Across Popover, Dynamic Island & Expanded Dashboard:** Redesigned the Menu Bar Popover, Expanded Dashboard (with circular white-disc application badges served over loopback `/api/icon` with zero exposed local paths), and Dynamic Island (resting double-ring, hover illumination, and expanded cobalt–white–blue liquid-glass outline with independent per-badge streaming ring pulses).

## [2.6.2] — 2026-12-15

### Fixed
- **Live Local Tracking & WAL-Aware Antigravity Scanning:** `AntigravitySource` now tracks SQLite `-wal` mtime/size changes alongside `.db` files, scans every 3 seconds alongside local harnesses, and seeds the 10-minute live window across relaunches without double-crediting daily history.
- **No More Stuck `"waiting"` State:** Once LiteLLM has polled or local scanners have completed their first pass, TokenBurn transitions cleanly to `idle` instead of staying stuck on `waiting` when 0 tokens are burning.
- **Universal `Update & Relaunch` Pop-Up:** Always offers **Update & Relaunch** / **Later** when a newer version is available — automatically falling back to `~/Applications/TokenBurn.app` if `/Applications` isn't writable in place (e.g. managed work Macs) and surfacing a clear alert if a download fails.

## [2.6.1] — 2026-12-15

### Changed
- **Launch Update Alert (Quiet When Up-to-Date):** On every launch (and periodic check), TokenBurn checks GitHub Releases with CDN cache-busting: if a newer version is available, it prompts `TokenBurn vX.Y.Z is available` (`Update & Relaunch` / `Later`); if already up to date, it stays completely silent.

## [2.6.0] — 2026-12-15

### Added
- **Zero-Setup Multi-Harness & Shell-Profile Auto-Discovery:** Automatically discovers paired LiteLLM proxy URLs and API keys across **Factory Droid** (`~/.factory/settings.json` / `config.json`), **Claude Code** (`~/.claude/settings.json` `ANTHROPIC_BASE_URL` + `ANTHROPIC_AUTH_TOKEN`), **Hermes** (`~/.hermes/config.yaml`), **Codex** (`~/.codex/config.toml` + `env_key`), **OpenCode** (`~/.config/opencode/opencode.json`), **Continue** (`~/.continue/config.json`), **Aider** (`~/.aider.conf.yml`), `.env` files, and static macOS shell exports (`~/.zshrc`, `~/.zprofile`, `~/.bashrc`, `~/.bash_profile`) for GUI launches.
- **Zero-Error Local-Only Mode & Silent `:4000` Auto-Wake:** Macs without a LiteLLM proxy now run cleanly out of the box tracking local AI harnesses (`Antigravity`, `Claude Code`, `Codex`, `Factory Direct`) with zero `"Reconnecting"` or `"offline"` errors, never leak direct `OPENAI_API_KEY` values to `localhost:4000`, and silently auto-detect if a local LiteLLM server starts on `:4000`.
- **Clean Reconnect Status UX:** Eliminated the frozen `"Reconnecting · next try 0s"` banner during in-flight retries (now shows `"Reconnecting to <host>…"` / `"retry in Ns"` and opens `Prefs…` on click).

## [2.5.6] — 2026-12-15

### Added
- **Manual Update Check:** Added `Check for Updates…` to the popover's `⋯` menu (`AutoUpdater.checkManually()`) so users can trigger a GitHub Releases update check anytime.

## [2.5.5] — 2026-12-15

### Added
- **Per-Harness `$/hr` Split:** Added live `perHour` burn rate per harness in `openApps(rates:)` and the expanded Dynamic Island drawer (`tok/s · $X.XX/hr`).

## [2.5.4] — 2026-12-15

### Fixed
- **Stay Running When Closing Preferences / Switching Themes:** Implemented `applicationShouldTerminateAfterLastWindowClosed(_:) -> false` on `AppDelegate` so closing `Prefs…` or the Expanded Dashboard never terminates TokenBurn, and automatically reopen the popover in the newly selected theme when saving a theme change.

## [2.5.3] — 2026-12-15

### Changed
- **Default Theme (`LiteLLM Light`):** Made `LiteLLM Light` (`litellm-light`) the default theme on fresh installs, with `LiteLLM Dark` and `Ember` available in `Prefs… (⌘,)`.

## [2.5.2] — 2026-12-14

### Added
- **GitHub-First Releases, Homebrew Tap & 1-Line Installer:** Published official Homebrew tap (`brew install --cask TJCurnutte/tap/tokenburn` with Homebrew 7 `postflight_steps` + Homebrew 4/5 fallback), SHA-256-verified GitHub Release installer (`curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh`), automated GitHub Actions release + tap sync workflow, and GitHub-first `AutoUpdater` manifest fallback supporting `release-assets.githubusercontent.com` redirects.
- **Automated Dynamic Island Test & CI Render Suite:** Added end-to-end `NotchIslandView` / `NotchIslandController` geometry, icon resolution, hit-box, Pill ↔ Island toggle, multi-monitor clamp, and 3-theme CoreGraphics render tests to `headline_check.py` and GitHub Actions CI, plus refreshed clean `@2x` Retina screenshots across `site/` and `docs/`.

## [2.5.1] — 2026-12-14

### Added
- **Direct API Key Paste & Full `⌘V` Menu Support in `Prefs…`:** Added an `NSSecureTextField` to paste `sk-...` keys directly inside Preferences (atomically saved `0600` to `~/.config/tokenburn/.env`), installed standard `Edit`/`Window`/`App` key equivalents (`⌘V`, `⌘C`, `⌘X`, `⌘A`, `⌘Z`, `⌘W`, `⌘,`, `⌘D`, `⌘Q`) under `LSUIElement`, added first-launch unconfigured UI auto-open, clickable error status strip, and graceful second-launch UI surfacing via `flock`.
- **Hardened Launch & Periodic `AutoUpdater`:** HTTPS + host-allowlisted `version.json` & `zip` verification, in-process `CryptoKit.SHA256` checksum check, `CFBundleIdentifier` + `codesign --verify --deep --strict` validation, quarantine `xattr` stripping, App Translocation & symlink guards, synchronous history flush, and PID-wait relaunch.

### Fixed
- **Zero-Leak `ProxyScope.mine` & Proxy Deduplication:** Resolved `/key/info` before initial `/spend/logs/ui` and `/user/daily/activity` polls when `Mine only` scope is active, scoped `fetchDay()` backfills by `user_id`, normalized `localhost`/`127.0.0.1` + port proxy deduplication across Claude Code, Factory Droid, and Codex (`config.toml`), and supported `metadata.user_agent` attribution + Windows CRLF `.env` files.
- **Loopback CSRF, Multi-Monitor Island & Hermetic Isolation:** Upgraded `/api/mode` on `127.0.0.1:48321` to `POST` with per-launch `X-TokenBurn-Token` CSRF + `Sec-Fetch-Site` validation and idle socket timeouts, clamped Dynamic Island across external monitor disconnects, tore down closed `WKWebView` background pollers, isolated `HistoryStore` & `Config.defaults` under `TOKENBURN_HOME`, and moved GitHub CI to Universal builds on `macos-latest`.

## [2.5] — 2026-12-14

### Added
- **Universal macOS 13.0+ Binary (`arm64` + `x86_64`) & `AppIcon.icns`:** Built natively for both Apple Silicon and Intel Macs running macOS 13.0+, with a liquid-glass Finder/Applications icon.
- **Desktop Floating Dynamic Island + Pulsing App Badges:** Draggable, magnetic snap-to-grid Island with theme-matched gradient glow, pulsing circular app logos, and clean Pill ↔ Island ↔ Expanded Native App (`WKWebView`) switching.
- **Zero-Config `.env` Auto-Discovery:** Automatically checks `~/.config/tokenburn/.env`, `~/.litellm/.env`, `~/.config/litellm/.env`, `~/.env`, and `~/.hermes/.env` on first launch.

### Fixed
- **Output `tok/s` & Cache-Aware Direct API Pricing:** Standardized all `tok/s` readouts to output (`completion`) tokens/sec, restored spend-floored cache-aware `(input, cacheRead, output)` pricing, and scoped `ProxyScope.mine` by `user_id` across all machines.
- **Menu Bar Pill Focus:** Opening the Menu Bar Pill or switching to Dynamic Island now cleanly closes any background Dashboard window.

## [2.4] — 2026-12-14

### Added
- **Opt-in Vilya-style Dynamic Island (`Prefs… → Dynamic Island`):** single-row frosted capsule hugging the MacBook notch (or floating top-center on external displays) with glowing status orb, live `tok/s · $/hr`, 12-bar mini-sparkline, vertical divider, and 3 quick-action icons with hover tooltips (`Open Dashboard`, `Toggle Popover`, `Hide Island`).
- **Enhanced Card Glow (`Prefs… → Style`):** subtle double-ring halo on popover cards (toggleable off for classic flat borders).
- **Dashboard Clarity & Polish:** `evilcharts`-style smooth cubic-bezier Spend curve with area gradient and glowing node halos, `Avg $X.XX/d · ~$XX/mo` pace reference line, `Peak` spike annotation, and `tabular-nums` KPI cards.

## [2.3] — 2026-12-14

### Changed
- **Decluttered popover footer:** collapsed 3 rows / 10 controls into **one row / 4 controls** — a wide `Open Dashboard… ⌘D` plus icon buttons `Copy` (`⌘C`), `Prefs…` (`⌘,`) and a `⋯` overflow menu holding `Export CSV…` and `Quit TokenBurn` (`⌘Q`).
- **Inline Refresh:** `Refresh` (`⌘R`) is now an icon on the `LiteLLM · polled Xs ago` status line.
- **`Prefs…` owns the rarely-used controls:** `Burn-spike alerts`, `Notification Settings…`, `Launch TokenBurn at login` and `Reveal History File` moved out of the popover into Preferences.
- **Single-row `Open & live` chips:** chips never wrap to a second row; extra apps collapse into a `+N` chip whose tooltip lists the hidden apps. Streaming readouts are emerald.
- Site demo, README and screenshots updated to match.

## [2.2] — 2026-12-14

### Added
- **First-party LiteLLM `/key/info` budget & rate-limit bar:** automatically polls `GET /key/info` to display virtual-key budget burn-down (`$spend / $max_budget`), reset countdown (`budget_reset_at`), and `RPM` / `TPM` limits inside the summary card whenever configured on the active key.
- **`Mine / All` proxy scope (`Prefs… → Scope`):** optionally filters `/spend/logs/ui` and `/user/daily/activity` to the active virtual key's `user_id` resolved from `/key/info`, so developers sharing a team proxy can view just their own burn.
- **LiteLLM Light theme (`Prefs… → Theme → LiteLLM Light`):** clean `#f8fafc` / `#ffffff` surfaces paired with `#0117BE` primary accents matching LiteLLM's default light admin UI, alongside refined neutral dark-slate **LiteLLM Dark** (`#090b10` / `#111420`) and **Ember** (default).
- **Environment variable & custom app config support:** `Config.baseURL` now resolves `LITELLM_BASE_URL` / `LITELLM_PROXY_URL` from the configured `.env` file or process environment before falling back to `http://localhost:4000`. Custom watched local apps can be configured via `~/Library/Application Support/TokenBurn/apps.json` (or `~/.config/tokenburn/apps.json`).
- **macOS accessibility display support:** honors macOS **Increase Contrast** and **Reduce Transparency** settings dynamically, adds explicit VoiceOver role to the `for LiteLLM` badge, and raises idle status dot contrast above WCAG 1.4.11 `3.0:1`.
- **Release verification & CI:** added `scripts/release-verify.sh`, `.github/workflows/verify.yml`, and `MIT` `LICENSE`.

### Changed
- **Fleet-safe adaptive polling & idle CPU reduction:** narrowed fast-poll lookback from `420s` to `120s`, added adaptive jittered idle cadence (`1s` when popover is open or actively streaming; `5s ± 15%` when idle and closed), gated `ProcessInfo.beginActivity(.userInitiated)` behind open-popover state, and dirty-checked status-bar tooltip/accessibility updates.
- **Brand-safe `for LiteLLM` qualifier & disclaimer:** updated header/dashboard badge to `for LiteLLM` and added an explicit independence and BerriAI trademark notice across docs and site.
- **Actionable `401` vs `403` proxy diagnostics:** HTTP `403` now explicitly points to virtual-key `get_spend_routes` permissions instead of reporting a bad key.
- **Large-number & mobile-dashboard layout:** added `T`/`P` token units to `bigFmt`, compact spend formatting for `$10k+` table rows, taller `26pt` LiteLLM table rows for descender clearance, and `<=640px` responsive wrapping on the built-in web dashboard.

### Fixed
- **Clean `.zip` packaging (`--norsrc`) & portable `.sha256`:** `build.sh --release` now strips AppleDouble `._*` metadata so `unzip` preserves a valid code signature (`codesign --verify`), writes filename-only `.sha256` entries compatible with `shasum -a 256 -c`, and stamps `dateModified` / `sitemap.xml`.
- **Loopback dashboard security:** `127.0.0.1:48321` now rejects non-loopback `Host` headers (`403 Forbidden`) to prevent DNS-rebinding attacks and emits `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, and `Content-Security-Policy`.
- **Live theme switching:** saving a new theme in `Prefs…` now resets `lastStatusTitle` and updates popover appearance immediately so the menu-bar bolt color and popover chrome switch on the spot; `PrefsEditor` labels now use `NSColor.labelColor` for Light Mode legibility.
- **LiteLLM dashboard CSS override order:** preserved `--emerald` for live indicators and positive savings while tinting the chart's Local series sky blue.

## [2.1] — 2026-12-13

- Added optional LiteLLM popover and dashboard theme (`Prefs… → Theme`), offscreen `TOKENBURN_RENDER` PNG/HTML fixture hook, and single-chip row width fix.

## [2.0] — 2026-12-12

- Dark-obsidian `NSPopover` redesign with in-place `1D / 1W / 1M / 1Y` segmented period switcher, CoreGraphics stacked bar chart, non-modal `Prefs…` editor, and synced interactive web demo.

## [1.10] — 2026-12-11

- Local & open AI app tracking (`Antigravity`, `Factory`, `Codex`, `Claude Code`), full daily history retention, and built-in loopback dashboard overhaul.
