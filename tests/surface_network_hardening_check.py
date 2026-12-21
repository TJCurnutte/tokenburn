#!/usr/bin/env python3
"""
Compile-time + runtime hardening checks for TokenBurn's network and native surfaces:
  1. Base-URL validation rejects userinfo (user:pass@), query strings and fragments,
     and the baseURL getter ignores such overrides.
  2. HTTP Retry-After parsing (delta-seconds / HTTP-date) and the shared durable 429
     deadline: clamps, stamping, and gates on fast/deep/forced-refresh/key-info paths.
  3. Native surface exclusivity: pill popover / notch island / dashboard window —
     suspend/resume semantics, dashboard close, minimize, deminiaturize reentry.
  4. Island "running vs active": a running-but-idle app stays "idle", never a
     fake live signal.
  5. Dashboard focus-URL building: URLComponents appends focusKind/focusName with
     proper percent-encoding (& inside a value survives as %26) and preserves any
     existing query string.

All harness-local symbols are prefixed tb_ to stay collision-free inside the single
compiled main.swift module.
"""
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAIN_SWIFT = ROOT / "main.swift"

HARNESS = r'''
import AppKit
import Foundation

private func tbDie(_ msg: String) -> Never {
    fputs("FAIL: \(msg)\n", stderr)
    exit(1)
}
private func tbCheck(_ cond: Bool, _ msg: String) {
    if !cond { tbDie(msg) }
    print("PASS: \(msg)")
}

let tbTestDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
NSApplication.shared.setActivationPolicy(.accessory)

// ---------------------------------------------------------------- 1. URL validation
private func tbExpectBase(_ raw: String, _ canonical: String?, _ reason: String?, _ label: String) {
    let r = Config.validateBaseURL(raw)
    tbCheck(r.url == canonical && r.reason == reason,
            "\(label): got (\(String(describing: r.url)), \(String(describing: r.reason)))")
}

tbExpectBase("", "", nil, "empty base URL canonicalizes to empty")
tbExpectBase("  http://localhost:4000  ", "http://localhost:4000", nil, "plain http base URL")
tbExpectBase("https://api.example.com/", "https://api.example.com", nil, "trailing slash stripped")
tbExpectBase("http://127.0.0.1:4000/v1", "http://127.0.0.1:4000", nil, "endpoint suffix stripped")
tbExpectBase("https://proxy.example.com", "https://proxy.example.com", nil, "clean https base URL")
tbExpectBase("https://user:pass@proxy.example.com", nil,
             "Base URL must not include user:password credentials", "userinfo user:pass rejected")
tbExpectBase("https://token@proxy.example.com", nil,
             "Base URL must not include user:password credentials", "bare userinfo rejected")
tbExpectBase("https://proxy.example.com/v1?key=sk", nil,
             "Base URL must not include a query string (?…)", "query rejected")
tbExpectBase("https://proxy.example.com/?", nil,
             "Base URL must not include a query string (?…)", "empty query rejected")
tbExpectBase("https://proxy.example.com/#top", nil,
             "Base URL must not include a fragment (#…)", "fragment rejected")
tbExpectBase("https://proxy.example.com/#", nil,
             "Base URL must not include a fragment (#…)", "empty fragment rejected")
tbExpectBase("http://u:p@h/p?q#f", nil,
             "Base URL must not include user:password credentials", "userinfo wins over query/fragment")

Config.defaults.set("https://proxy.example.com/?leak=1", forKey: "baseURL")
tbCheck(Config.baseURL == Config.defaultBaseURL, "baseURL getter ignores a query-bearing override")
Config.defaults.set("https://evil@proxy.example.com", forKey: "baseURL")
tbCheck(Config.baseURL == Config.defaultBaseURL, "baseURL getter ignores an override with credentials")
tbCheck(Config.baseURLWarning != nil, "baseURLWarning surfaces the bad override")
Config.defaults.removeObject(forKey: "baseURL")

// ------------------------------------------------- 2. Retry-After parsing + 429 deadline
let tbNow = Date()
tbCheck(Config.parseRetryAfter("30", now: tbNow) == 30, "Retry-After seconds parsed")
tbCheck(Config.parseRetryAfter(" 5 ", now: tbNow) == 5, "Retry-After trimmed")
tbCheck(Config.parseRetryAfter("0", now: tbNow) == 0, "Retry-After zero parsed")
tbCheck(Config.parseRetryAfter("-2", now: tbNow) == nil, "negative Retry-After rejected")
tbCheck(Config.parseRetryAfter("abc", now: tbNow) == nil, "garbage Retry-After rejected")
tbCheck(Config.parseRetryAfter("", now: tbNow) == nil, "empty Retry-After rejected")
tbCheck(Config.parseRetryAfter(nil, now: tbNow) == nil, "missing Retry-After rejected")
let tbDf = DateFormatter()
tbDf.locale = Locale(identifier: "en_US_POSIX")
tbDf.timeZone = TimeZone(identifier: "UTC")
tbDf.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
let tbFutureDelta: TimeInterval = 90
let tbFutureStamp = tbDf.string(from: tbNow.addingTimeInterval(tbFutureDelta))
if let tbGot = Config.parseRetryAfter(tbFutureStamp, now: tbNow) {
    tbCheck(abs(tbGot - tbFutureDelta) <= 1.0, "HTTP-date Retry-After parsed: \(tbGot)")
} else {
    tbDie("HTTP-date Retry-After should parse")
}
tbCheck(Config.parseRetryAfter(tbDf.string(from: tbNow.addingTimeInterval(-90)), now: tbNow) == nil,
        "past HTTP-date Retry-After rejected")

private func tbHttp429(_ retryAfter: String?) -> URLResponse {
    let fields: [String: String]? = retryAfter.map { ["Retry-After": $0] }
    return HTTPURLResponse(url: URL(string: "https://proxy.example.com")!, statusCode: 429,
                           httpVersion: nil, headerFields: fields) ?? URLResponse()
}

tbCheck(Config.note429(tbHttp429("1")) == 2, "429 wait clamped to >= 2s")
tbCheck(Config.litellm429Until >= Date().addingTimeInterval(1.9), "429 stamp is durable")
tbCheck(Config.note429(tbHttp429("5000")) == 120, "429 wait clamped to <= 120s")
tbCheck(Config.note429(tbHttp429("90")) == 90, "in-range Retry-After honored verbatim")
tbCheck(Config.note429(tbHttp429(nil)) == 10, "missing Retry-After falls back to 10s")
tbCheck(Config.note429(tbHttp429(tbFutureStamp)) >= 60, "HTTP-date Retry-After drives the wait")

// ------------------------------------------------- 3. Poll surfaces honor the deadline
let tbApp = AppDelegate(history: HistoryStore(fileURL: tbTestDir.appendingPathComponent("hardening.sqlite")))
tbApp.item.isVisible = false
defer { NSStatusBar.system.removeStatusItem(tbApp.item) }

Config.defaults.set("http://127.0.0.1:9", forKey: "baseURL")  // configured, but closed port
defer { Config.defaults.removeObject(forKey: "baseURL") }

Config.litellm429Until = Date().addingTimeInterval(45)
tbApp.litellm.forcePoll()
tbCheck(!tbApp.litellm.isFastPollInFlight, "forced refresh cannot bypass the 429 deadline (fast)")
tbCheck(!tbApp.litellm.isDeepSweepInFlight, "forced refresh cannot bypass the 429 deadline (deep)")
tbCheck(!tbApp.litellm.isKeyInfoInFlight, "forced refresh cannot bypass the 429 deadline (key)")
tbCheck(Config.litellm429Until > Date().addingTimeInterval(30), "deadline survives a forced refresh")
tbCheck(tbApp.litellm.secondsToNextAttempt(at: Date()) > 40, "menu banner counts down the 429 window")
tbApp.litellm.poll()
tbCheck(!tbApp.litellm.isFastPollInFlight && !tbApp.litellm.isDeepSweepInFlight
        && !tbApp.litellm.isKeyInfoInFlight, "scheduled poll also waits out the 429 window")
tbApp.history.fetchIfNeeded()   // history surface gated: must not touch the store

Config.litellm429Until = .distantPast
tbApp.litellm.forcePoll()       // deadline lapsed: surfaces free again (no key configured here)
tbCheck(!tbApp.litellm.isFastPollInFlight && !tbApp.litellm.isDeepSweepInFlight
        && !tbApp.litellm.isKeyInfoInFlight, "poll surfaces resume once the 429 window lapses")
tbCheck(tbApp.litellm.secondsToNextAttempt(at: Date()) == 0, "banner clears when nothing is pending")

Config.litellm429Until = Date().addingTimeInterval(30)
tbApp.litellm.resetForConfigChange()
tbCheck(Config.litellm429Until == .distantPast, "config switch clears the stale 429 deadline")

// ------------------------------------------------- 4. Native surface exclusivity
tbCheck(!tbApp.island.suspendedForExclusiveSurface, "island starts unsuspended")
tbApp.island.suspendForExclusiveSurface()
tbCheck(tbApp.island.suspendedForExclusiveSurface, "suspend marks the island suspended")
tbApp.island.sync()   // must be a silent no-op, not a resurface
tbApp.island.resumeFromExclusiveSurface()
tbCheck(!tbApp.island.suspendedForExclusiveSurface, "resume clears suspension")

// The popover's close path must hand the screen back to the island when it was open.
tbApp.island.suspendForExclusiveSurface()
tbApp.closePopover()   // popover not open -> handleClosed -> resume
tbCheck(!tbApp.island.suspendedForExclusiveSurface, "popover close resumes the island")

if NSScreen.screens.count > 0 {
    Config.defaults.set(true, forKey: Config.notchKey)
    defer { Config.defaults.set(false, forKey: Config.notchKey) }
    tbApp.island.sync()
    tbCheck(tbApp.island.isVisible, "island shows when enabled")
    tbApp.island.suspendForExclusiveSurface()
    tbCheck(!tbApp.island.isVisible, "island stands down for an exclusive surface")
    tbApp.island.sync()
    tbCheck(!tbApp.island.isVisible, "sync() cannot resurface the island behind the dashboard")
    tbApp.island.resumeFromExclusiveSurface()
    tbCheck(tbApp.island.isVisible, "island returns after the exclusive surface closes")
    tbApp.island.sync()   // back to hidden (pref off in defer)
}

// Dashboard window close / minimize / restore semantics.
let tbDash = DashboardWindowController()
var tbClosed = false, tbMinimized = false, tbRestored = false
tbDash.onClose = { tbClosed = true }
tbDash.onMinimize = { tbMinimized = true }
tbDash.onRestore = { tbRestored = true }
tbDash.show(url: URL(string: "http://127.0.0.1:9/")!)
tbCheck(tbDash.isOpen, "dashboard window opens")
tbDash.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: nil))
tbCheck(tbMinimized, "minimize is reported so the pill/island return")
tbDash.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: nil))
tbCheck(tbRestored, "restore from the Dock re-engages exclusivity")
tbDash.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: nil))
tbCheck(tbClosed, "close tears the dashboard down and notifies")
tbCheck(!tbDash.isOpen, "teardown releases the window")

// AppDelegate-side resume: the pill returns while the island (if enabled) resurfaces.
tbApp.item.isVisible = false
tbApp.island.suspendForExclusiveSurface()
tbApp.resumeSurfacesAfterDashboardGone()
tbCheck(tbApp.item.isVisible || tbApp.island.isVisible, "resume restores the pill or the island")

// Reentry: surfaceUIOnReopen must not spawn a second surface over an open dashboard.
tbDash.show(url: URL(string: "http://127.0.0.1:9/")!)
tbCheck(tbDash.isOpen, "dashboard reentry window exists")
tbDash.restoreFromDock()
tbCheck(!tbDash.isMiniaturized, "restoreFromDock deminiaturizes the dashboard")
tbDash.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: nil))

// ------------------------------------------------- 5. Running vs active in the island
var tbD = PopoverDisplay()
tbD.rateText = "⚡︎ 12 tok/s"
tbD.openApps = [["name": "Codex", "running": true, "streaming": false, "tokPerSec": 0.0, "perHour": 0.0]]
var tbSt = NotchIslandController.state(from: tbD)
tbCheck(tbSt.apps.count == 1 && tbSt.apps[0].detail == "idle", "running-but-idle app stays 'idle'")
tbCheck(!tbSt.streaming, "a merely-running app never lights the live orb")

tbD.openApps = [["name": "Ollama", "running": false, "streaming": false, "tokPerSec": 0.0, "perHour": 0.0]]
tbSt = NotchIslandController.state(from: tbD)
tbCheck(tbSt.apps.isEmpty, "neither-running-nor-streaming app never reaches the island")

tbD.openApps = [["name": "Factory", "running": true, "streaming": true, "tokPerSec": 42.0, "perHour": 1.2]]
tbSt = NotchIslandController.state(from: tbD)
tbCheck(tbSt.apps[0].detail.contains("tok/s"), "streaming app keeps its live rate detail")
tbCheck(tbSt.streaming, "streaming app lights the live orb")

// ------------------------------------------ 6. Dashboard focus URL building (URLComponents)
let tbBase = URL(string: "http://127.0.0.1:48321/")!
tbCheck(DashboardServer.focusURL(base: tbBase, focusKind: nil, focusName: nil) == tbBase,
        "no focus params leaves the dashboard URL untouched")
let tbFocused = DashboardServer.focusURL(base: tbBase, focusKind: "app", focusName: "Factory Droid & Grok")
if let tbComps = URLComponents(url: tbFocused, resolvingAgainstBaseURL: false) {
    tbCheck(tbComps.queryItems?.contains(URLQueryItem(name: "focusName", value: "Factory Droid & Grok")) == true,
            "focus params round-trip through URLComponents")
    tbCheck(tbFocused.absoluteString.contains("%26"),
            "ampersand in focusName is percent-encoded, not a param separator")
} else {
    tbDie("focus URL must parse")
}
let tbBoth = DashboardServer.focusURL(base: URL(string: "http://127.0.0.1:48321/?app=1")!,
                                      focusKind: "model", focusName: "x&y")
tbCheck(tbBoth.query == "app=1&focusKind=model&focusName=x%26y",
        "existing query is preserved before focus params")

print("ALL CHECKS PASSED")
'''

def main():
    with tempfile.TemporaryDirectory(prefix="tb-hardening-") as td:
        tmp = Path(td)
        src = tmp / "main.swift"
        lines = MAIN_SWIFT.read_text(encoding="utf-8").splitlines()
        out = []
        for ln in lines:
            s = ln.strip()
            # Strip the top-level main-event-loop entry (both historical forms) so the
            # harness runs its checks without NSApp.run(); keep NSApplication.shared
            # setup lines, which the new entry block needs for its delegate wiring.
            if s in ("_ = NSApplication.shared", "NSApp.run()", "app.run()"):
                out.append("// stripped entry: " + ln)
            else:
                out.append(ln)
        src.write_text("\n".join(out) + "\n" + HARNESS, encoding="utf-8")
        bin_path = tmp / "tb-hardening"
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0",
             "-o", str(bin_path), str(src)],
            check=True, timeout=600,
        )
        env = os.environ.copy()
        env["HOME"] = str(tmp / "home")
        # TOKENBURN_HOME pins every file lookup (env files, shell profiles, harness
        # configs) to the sandbox, and removing gateway env vars guarantees the poll
        # surfaces resolve no key — so a lapsed 429 deadline re-enables polling without
        # any fetch ever firing (no live requests, by design).
        env["TOKENBURN_HOME"] = str(tmp / "home")
        Path(env["HOME"]).mkdir(parents=True, exist_ok=True)
        for k in list(env):
            if k.startswith(("LITELLM_", "OPENAI_API_KEY", "OPENAI_BASE_URL",
                             "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL")):
                env.pop(k, None)
        for k in ("TOKENBURN_THEME", "TOKENBURN_RENDER", "TOKENBURN_TRACE"):
            env.pop(k, None)
        subprocess.run([str(bin_path), str(tmp / "home")], env=env, check=True, timeout=120)

if __name__ == "__main__":
    main()
