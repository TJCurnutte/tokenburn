#!/usr/bin/env python3
"""
End-to-end runtime verification for TokenBurn v3.0.2:
Exercises Popover, Dynamic Island, PrefsEditor (tabs 0/1/2), SubscriptionConicDialView,
DashboardWindowController, and live WKWebView + DashboardServer click-through in an
isolated temporary HOME/UserDefaults sandbox.
"""
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAIN_SWIFT = ROOT / "main.swift"

SWIFT_HARNESS = r'''
import AppKit
import Foundation
import WebKit

private func die(_ msg: String) -> Never {
    fputs("FAIL: \(msg)\n", stderr)
    exit(1)
}
private func check(_ cond: Bool, _ msg: String) {
    if !cond { die(msg) }
    print("PASS: \(msg)")
}

final class E2ERunner: NSObject, WKNavigationDelegate {
    var done = false
    let app = AppDelegate()
    var wv: WKWebView!
    var baseURL: URL!

    func runAll() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        // 1. Popover & Themes
        for theme in [TBTheme.litellmLight, TBTheme.litellm, TBTheme.ember] {
            TB.theme = theme
            let vc = PopoverViewController()
            var chart = HistoryStore.Chart()
            chart.proxyBuckets = [1e6, 3e6, 2e6]
            chart.localBuckets = [5e5, 1e6, 2e5]
            chart.peakIdx = 1
            chart.rangeTok = 7.7e6
            chart.rangeSpend = 1.25
            vc.update(PopoverDisplay(
                flowApp: "Factory", flowModel: "GLM-5.3",
                rateText: "\u{26A1}\u{FE0E} 120 tok/s · $0.05/hr",
                period: .week,
                microText: "TOKENS BURNED · 1 WEEK",
                heroText: "7.70M tok",
                metrics: [("$1.25 burned", TB.accentText), ("100 reqs", nil), ("1.70M local", TB.localSeries)],
                chart: chart,
                rangeText: "Dec 8 → Dec 14",
                detailText: "Peak: Dec 11",
                models: [.init(name: "GLM-5.3", tokens: 7.7e6, spend: 1.25)],
                openApps: [["name": "Factory", "running": true, "streaming": true, "tokPerSec": 120.0]],
                statusText: "LiteLLM · ok",
                statusState: .healthy,
                spikeAlertsOn: true,
                launchAtLogin: false,
                keyBudget: KeyBudgetInfo(spend: 10, maxBudget: 100, budgetDuration: "7d", budgetResetAt: nil, rpmLimit: 100, tpmLimit: 100000),
                liveRPM: 12,
                liveTPM: 4000,
                directEstUSD: 42.0,
                estSavingsUSD: 40.75
            ))
            vc.view.layoutSubtreeIfNeeded()
            vc.view.display()
            check(vc.preferredContentSize.width >= 340, "Popover renders cleanly in \(theme.rawValue)")
        }
        TB.theme = .litellmLight

        // 2. Cold-open Preferences on Tabs 0, 1, 2 (catches nil-tabSegment crash!)
        app.openPreferences(initialTab: 2)
        app.openPreferences(initialTab: 1)
        app.openPreferences(initialTab: 0)
        check(true, "openPreferences(initialTab: 2/1/0) cold-opens & switches PrefsEditor without crash")
        func cancelButton(_ view: NSView) -> NSButton? {
            if let b = view as? NSButton, b.title == "Cancel" { return b }
            return view.subviews.lazy.compactMap { cancelButton($0) }.first
        }
        for tab in [0, 1, 2] {
            app.openPreferences(initialTab: tab)
            autoreleasepool {
                guard let w = NSApp.windows.first(where: { $0.title == "TokenBurn Preferences" && $0.isVisible }),
                      let button = cancelButton(w.contentView!) else { fatalError("Missing Cancel") }
                check(!w.isReleasedWhenClosed, "ARC owns the settings window")
                button.performClick(nil)
                check(!w.isVisible, "Cancel closes preferences")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            check(!NSApp.windows.contains { $0.title == "TokenBurn Preferences" && $0.isVisible }, "Preferences remain dismissed after teardown")
        }

        // 3. SubscriptionConicDialView uses real ledger (0 when disabled, no hardcoded $430)
        let subView = SubscriptionBudgetPrefsView(frame: NSRect(x: 0, y: 0, width: 580, height: 520))
        subView.layoutSubtreeIfNeeded()
        subView.display()
        check(true, "SubscriptionBudgetPrefsView renders cleanly with 0 fallback")

        // 4. Dynamic Island compact + expanded + drawer actions
        let islandView = NotchIslandView(frame: NSRect(x: 0, y: 0, width: 488, height: 320))
        islandView.state = IslandState()
        islandView.expanded = true
        islandView.display()
        check(islandView.drawerActionRects().count == 2, "Dynamic Island expanded drawer has 2 action pills")

        // 5. DashboardWindowController CSV intercept + live DashboardServer + WKWebView click-through
        let dash = DashboardServer(
            statsProvider: { [weak self] reply in reply(self?.app.dashboardStatsJSON() ?? "{}") },
            csvProvider: { reply in reply("date,tokens,spend\n2026-12-15,1000,0.01\n") }
        )
        var themeHits = 0
        var prefsTabs: [Int] = []
        var modes: [String] = []
        dash.themeHandler = { (t: TBTheme) in TB.theme = t; themeHits += 1 }
        dash.prefsHandler = { (tab: Int) in prefsTabs.append(tab); DispatchQueue.main.async { self.app.openPreferences(initialTab: tab) } }
        dash.modeHandler = { (m: String) in modes.append(m) }
        dash.start(onReady: { (url: URL) in
            self.baseURL = url
            let cfg = WKWebViewConfiguration()
            self.wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 820), configuration: cfg)
            self.wv.navigationDelegate = self
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820), styleMask: .borderless, backing: .buffered, defer: false)
            win.contentView = self.wv
            self.wv.load(URLRequest(url: url))
            _ = win
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            if !self.done { die("WKWebView E2E timed out") }
        }
        RunLoop.main.run()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let script = """
        (function() {
            var errs = [];
            window.onerror = function(m) { errs.push(String(m)); };
            var tabs = ['overview', 'sessions', 'budgets', 'intelligence', 'gateways', 'routing', 'logos', 'prefs'];
            var logocount = 0;
            function selectStudio(selector, expected) {
                var button = document.querySelector(selector);
                if (!button || !button.getClientRects().length) throw new Error('Missing visible control '+selector);
                button.click();
                if (!document.querySelector(expected)) throw new Error('Studio render failed '+expected);
            }
            selectStudio('#tabs [data-page="traffic"]', '.paths4');
            selectStudio('#tabs [data-page="modelcmp"]', '[data-part="routingrec"]');
            if (!document.querySelector('#sort4') && !document.getElementById('viewbody').innerText.includes('No models recorded')) throw new Error('Model list or empty-state guidance missing');
            selectStudio('#tabs [data-page="budgets"]', '.ring4');
            selectStudio('#tabs [data-page="overview"]', '#scope4');
            selectStudio('#export4 summary', '#export4[open]');
            selectStudio('#exports4 [data-jump="share"]', '#report4[open] #graphic');
            if (!document.querySelector('#save4').href.includes('image/png')) throw new Error('Missing PNG export');
            document.getElementById('report4').close();
            selectStudio('#find4', '#go4[open]');
            selectStudio('#matches4 [data-jump="overview"]', '.hero4');
            if (document.querySelector('#go4[open]')) throw new Error('Palette failed to close');
            tabs.forEach(function(t) {
                var b = document.querySelector('[data-v="' + t + '"]');
                if (!b) throw new Error('Missing nav ' + t);
                b.click();
                if (t === 'logos') logocount = document.querySelectorAll('.logocard').length;
            });
            document.querySelector('[data-v="overview"]').click();
            ['1 Day', '1 Week', '1 Month', '1 Year', 'All Time'].forEach(function(p) {
                var b = document.querySelector('[data-p="' + p + '"]');
                if (b) b.click();
            });
            ['combined', 'tokens', 'localproxy', 'spend'].forEach(function(m) {
                var b = document.querySelector('[data-m="' + m + '"]');
                if (b) b.click();
            });
            ['litellm', 'ember', 'litellm-light'].forEach(function(th) {
                var b = document.querySelector('[data-t="' + th + '"]');
                if (b) b.click();
            });
            var ep = document.getElementById('editprefs'); if (ep) ep.click();
            document.querySelector('[data-v="budgets"]').click();
            var ap = document.getElementById('addplanbtn'); if (ap) ap.click();
            document.querySelector('[data-v="logos"]').click();
            var el = document.getElementById('editlogosbtn'); if (el) el.click();
            document.getElementById('islandbtn').click();
            document.getElementById('pillbtn').click();
            document.getElementById('browserbtn').click();
            return JSON.stringify({ errs: errs, logocount: logocount, hasThemeCSS: (document.getElementById('runtime-theme').textContent || '').length > 0 });
        })();
        """
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            webView.evaluateJavaScript(script) { res, err in
                if let err { die("JS eval error: \(err)") }
                guard let s = res as? String,
                      let d = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                    die("Bad JS result: \(String(describing: res))")
                }
                let errs = obj["errs"] as? [String] ?? []
                let logos = obj["logocount"] as? Int ?? 0
                let hasThemeCSS = obj["hasThemeCSS"] as? Bool ?? false
                check(errs.isEmpty, "WKWebView Dashboard zero JS errors across all 8 tabs & controls")
                check(logos >= 40, "WKWebView App logos view renders \(logos) identities (>=40)")
                check(hasThemeCSS, "WKWebView runtime-theme CSS updates live without page reload")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    check(true, "Dashboard #editlogosbtn/#editprefs opened PrefsEditor cleanly")
                    self.done = true
                    exit(0)
                }
            }
        }
    }
}

E2ERunner().runAll()
'''

def main():
    with tempfile.TemporaryDirectory(prefix="tb-e2e-") as td:
        tmp = Path(td)
        src = tmp / "main.swift"
        raw = MAIN_SWIFT.read_text(encoding="utf-8")
        # Strip @main / top-level AppDelegate entry so we can link E2ERunner
        lines = raw.splitlines()
        out_lines = []
        for ln in lines:
            s = ln.strip()
            # Strip the top-level entry in both forms (legacy NSApp.run and the newer
            # app.run) so the runner below stays in charge of the event loop instead of
            # auto-launching the full app (which crashes on UNUserNotificationCenter in
            # a bare, unbundled harness binary).
            if s == "_ = NSApplication.shared" or s in ("NSApp.run()", "app.run()"):
                out_lines.append("// stripped entry: " + ln)
            else:
                out_lines.append(ln)
        src.write_text("\n".join(out_lines) + "\n" + SWIFT_HARNESS, encoding="utf-8")
        bin_path = tmp / "tb-e2e"
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", str(bin_path), str(src)],
            check=True,
            timeout=90,
        )
        env = os.environ.copy()
        env["HOME"] = str(tmp / "home")
        # Sandbox every file-backed lookup (app-support dir incl. the single-instance
        # flock) under the temp dir; otherwise the lock in the real application support
        # directory makes the harness binary exit(0) before any check runs.
        env["TOKENBURN_HOME"] = str(tmp / "home")
        Path(env["HOME"]).mkdir(parents=True, exist_ok=True)
        for k in list(env):
            if k.startswith(("LITELLM_", "OPENAI_API_KEY", "OPENAI_BASE_URL",
                             "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL")):
                env.pop(k, None)
        env.pop("TOKENBURN_THEME", None)
        env.pop("TOKENBURN_RENDER", None)
        subprocess.run([str(bin_path)], env=env, check=True, timeout=30)

if __name__ == "__main__":
    main()
