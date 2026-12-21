# TokenBurn 3.1.0 · Accounting and attribution

Build 37. The local SQLite ledger complements the legacy day history. Only exact shared request IDs link local and proxy observations. Counts can still overlap when the two sources lack that ID. The historical recovery window is bounded (30 days, two days per cycle, ten pages per day), subject to gateway permissions and retention. Older totals remain visible; never allocate their residual spend by token share.

Use **Reconcile** to check attribution and pricing separately. The proxy's reported charge is not an invoice. A local usage record alone cannot establish a charge, even when the model has a known retail rate. Detail estimates use sampled requests, not extrapolated totals. Session costs require session metadata; routing suggestions are advisory. See `docs/meeting.md` for the gateway integration agenda.

Verification: `.github/workflows/verify.yml` includes the ledger, loopback detail, period measurements, analytics, presentation, privacy, operations and surface regression checks. Run `python3 tests/full_feature_e2e_check.py` on a Mac with a desktop session for the additional WKWebView smoke test.

## Previous handoff — TokenBurn v2.6.3 (2026-12-15, antigravity)

**State:** SHIPPED as `v2.6.3` (build `30`):
- **Unified LiteLLM Visual Language Across All Surfaces:**
  - Menu Bar Popover, Expanded Dashboard (circular white-disc application badges served over loopback `GET /api/icon` with zero exposed local paths), and Dynamic Island (`488 × 66 pt` compact capsule, resting double-ring, hover illumination, expanded cobalt–white–blue liquid-glass outline, and independent per-badge emerald streaming pulses).
- **Shared Local 54-Identity Logo Library & Native `Preferences → Applications & Logos` Picker:**
  - Versioned `icons/manifest.json` (`55` packaged PNGs: `8` preserved original marks + `41` normalized `128×128` sRGB brand/first-party marks + `6` original CoreGraphics category symbols, plus `NSWorkspace` installed macOS app lookup for `Terminal` / `VS Code` and zero runtime network downloads).
  - 5-tier cached `AppIconLibrary` separating originating client, proxy, and model provider (`"Factory → LiteLLM → Anthropic"` resolves `Factory`, never substituting `LiteLLM` for clients) with zero hot-path file I/O.
  - Hardened `IconImporter` (bounded PNG/JPEG/ICNS/WebP + offline script/XXE/SSRF-free SVG sanitizer normalizing to `128×128` sRGB PNGs with `0600` atomic `icon-overrides.json` persistence while leaving both `apps.json` files untouched).
- **Verification & Distribution:**
  - Suites: `headline_check.py` (30/30 unchanged), `logo_library_check.py` (82/82 incl. fresh-process relaunch persistence), `virtual_env_matrix.py` (15/15), `ab_fixture_check.py` (4/4), `replay_check.py --check` (5/5), `scripts/release-verify.sh --live`, and GitHub Actions `.github/workflows/verify.yml`.
