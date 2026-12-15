# HANDOFF — TokenBurn v2.5.2 (2026-12-15, antigravity)

**State:** SHIPPED as `v2.5.2` (build `22`):
- **GitHub-Native Distribution & Auto-Updates:**
  - `install.sh` (`curl -fsSL https://tokenburn.neural-forge.io/install.sh | sh` or `raw.githubusercontent.com/.../install.sh`) and Homebrew Tap `TJCurnutte/tap` (`brew install --cask TJCurnutte/tap/tokenburn`) pull SHA-256 + `codesign`-verified Universal (`arm64` + `x86_64`, `minos 13.0`) releases directly from GitHub Releases and clear `com.apple.quarantine` automatically so macOS 15+ launches with zero Gatekeeper prompt.
  - `AutoUpdater` checks GitHub Releases `version.json` (`https://github.com/TJCurnutte/tokenburn/releases/latest/download/version.json`) with Vercel fallback, allowlists `release-assets.githubusercontent.com` + `raw.githubusercontent.com` for GitHub `302` redirects, verifies `CryptoKit.SHA256` + `CFBundleIdentifier == "local.tokenburn"` + `codesign --verify --deep --strict`, strips quarantine, flushes history, and relaunches cleanly.
- **Dynamic Island & Native UI Hardening:**
  - `NotchIslandView` resolves all 8 circular app icons strictly via `Bundle.main.resourcePath` / executable-relative `../Resources/icons/` (`0.99` opaque capsule fill, magnetic snap-to-grid, external-monitor unplug screen clamping, and exclusive Pill ↔ Island mode toggle).
  - Installed standard `NSApp.mainMenu` (`⌘V`, `⌘C`, `⌘X`, `⌘A`, `⌘Z`, `⌘W`, `⌘,`, `⌘D`, `⌘Q` under `LSUIElement`), direct `API Key:` field in `Prefs…` (`0600` `~/.config/tokenburn/.env`), `flock` single-instance lock with `DistributedNotificationCenter` UI surface, and CSRF + socket-capped loopback `DashboardServer` (`127.0.0.1:48321`).
- **Verification & Visuals:**
  - All 10 `@2x` Retina screenshots across `site/` and `docs/` refreshed from clean deterministic renders (zero internal strings, zero ghost text, unclipped tables).
  - Automated suites: `headline_check.py` (30/30 incl. full `NotchIslandView`/`NotchIslandController` coverage), `virtual_env_matrix.py` (15/15), `ab_fixture_check.py` (4/4), `replay_check.py --check` (5/5), `scripts/release-verify.sh --live`, and GitHub Actions `.github/workflows/verify.yml` (offscreen popover + Dynamic Island + Prefs + dashboard across all 3 themes + automated GitHub Release upload on `v*` tags).
