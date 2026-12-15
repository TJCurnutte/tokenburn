# HANDOFF — TokenBurn v2.6.3 (2026-12-15, antigravity)

**State:** SHIPPED as `v2.6.3` (build `30`):
- **Unified LiteLLM Visual Language Across All Surfaces:**
  - Menu Bar Popover, Expanded Dashboard (circular white-disc application badges served over loopback `GET /api/icon` with zero exposed local paths), and Dynamic Island (`488 × 66 pt` compact capsule, resting double-ring, hover illumination, expanded cobalt–white–blue liquid-glass outline, and independent per-badge emerald streaming pulses).
- **Shared Local 54-Identity Logo Library & Native `Preferences → Applications & Logos` Picker:**
  - Versioned `icons/manifest.json` (`55` packaged PNGs: `8` preserved original marks + `41` normalized `128×128` sRGB brand/first-party marks + `6` original CoreGraphics category symbols, plus `NSWorkspace` installed macOS app lookup for `Terminal` / `VS Code` and zero runtime network downloads).
  - 5-tier cached `AppIconLibrary` separating originating client, proxy, and model provider (`"Factory → LiteLLM → Anthropic"` resolves `Factory`, never substituting `LiteLLM` for clients) with zero hot-path file I/O.
  - Hardened `IconImporter` (bounded PNG/JPEG/ICNS/WebP + offline script/XXE/SSRF-free SVG sanitizer normalizing to `128×128` sRGB PNGs with `0600` atomic `icon-overrides.json` persistence while leaving both `apps.json` files untouched).
- **Verification & Distribution:**
  - Suites: `headline_check.py` (30/30 unchanged), `logo_library_check.py` (82/82 incl. fresh-process relaunch persistence), `virtual_env_matrix.py` (15/15), `ab_fixture_check.py` (4/4), `replay_check.py --check` (5/5), `scripts/release-verify.sh --live`, and GitHub Actions `.github/workflows/verify.yml`.
