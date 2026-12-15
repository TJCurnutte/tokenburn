#!/usr/bin/env python3
"""Focused verification suite for TokenBurn Optional Subscriptions & Monthly Budget."""

import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MAIN_SWIFT = os.path.join(ROOT, "main.swift")

SWIFT_HARNESS = r'''
private var passCount = 0
private var failCount = 0

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String, line: UInt = #line) {
    if cond() {
        passCount += 1
        print("PASS: \(msg)")
    } else {
        failCount += 1
        FileHandle.standardError.write(Data("FAIL (\(line)): \(msg)\n".utf8))
    }
}

func runPersistenceCheck() {
    let led = SubscriptionLedger.shared
    expect(led.state.enabled == true, "relaunch persistence: enabled=true restored")
    expect(led.state.monthlyCapUSD == 300.0, "relaunch persistence: monthlyCapUSD=300 restored")
    expect(abs(led.activeMonthlySubscriptionsUSD - 145.0) < 0.01, "relaunch persistence: $145/mo total restored")
    expect(led.entry(forCatalogID: "claude")?.tierLabel == "Max 5× ($100)", "relaunch persistence: Claude Max 5x restored")
    print("SUMMARY: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}

func runAllSubscriptionTests() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    if CommandLine.arguments.contains("--verify-persisted") {
        runPersistenceCheck()
        return
    }

    let led = SubscriptionLedger.shared
    led.reload()

    // 1. Default opt-in isolation
    expect(led.state.enabled == false, "subscriptions disabled by default")
    expect(led.hasActiveDisplay == false, "hasActiveDisplay is false when disabled")
    expect(led.activeMonthlySubscriptionsUSD == 0, "activeMonthlySubscriptionsUSD is 0 when disabled")

    let strip = BudgetStripView()
    strip.configure(budget: nil, liveRPM: 0, liveTPM: 0, subscription: nil)
    expect(strip.isHidden == true, "BudgetStripView hidden when both /key/info and subscriptions are nil")

    let del0 = AppDelegate(history: HistoryStore())
    let json0 = del0.dashboardStatsJSON()
    expect(!json0.contains("\"subscriptions\""), "/api/stats omits subscriptions when disabled")

    // 2. Local non-secret detection (creates ~/.claude in fake TOKENBURN_HOME)
    let fm = FileManager.default
    let claudeDir = URL(fileURLWithPath: Config.homeDir + "/.claude", isDirectory: true)
    try! fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    led.reload()
    let claudeCat = SubscriptionLedger.catalogApps.first(where: { $0.id == "claude" })!
    expect(led.isDetectedOnMac(claudeCat) == true, "detects ~/.claude directory on disk without reading credentials")

    // 3. Configure subscriptions + monthly cap + custom subscription
    led.setEnabled(true)
    led.setMonthlyCap(300.0)
    led.setCatalogSubscription(id: "claude", tierLabel: "Max 5× ($100)", monthlyUSD: 100.0)
    led.setCatalogSubscription(id: "codex", tierLabel: "Plus ($20)", monthlyUSD: 20.0)
    let custom = led.addCustomSubscription(name: "Devin", monthlyUSD: 25.0)
    expect(custom != nil, "addCustomSubscription creates custom entry")
    expect(abs(led.activeMonthlySubscriptionsUSD - 145.0) < 0.01, "sums $100 + $20 + $25 = $145/mo")

    let perms = (try? fm.attributesOfItem(atPath: SubscriptionLedger.fileURL.path)[.posixPermissions] as? Int) ?? 0
    expect((perms & 0o777) == 0o600, "subscriptions.json written with 0600 permissions")

    // 4. BudgetStripView 3 modes
    let subSummary = SubscriptionPopoverSummary(monthlySubsUSD: 145.0, mtdAPISpendUSD: 18.40, monthlyCapUSD: 300.0)
    strip.configure(budget: nil, liveRPM: 0, liveTPM: 0, subscription: subSummary)
    expect(!strip.isHidden && strip.leftLabel.stringValue.contains("$163.40 / $300"),
           "BudgetStripView subscriptions-only mode renders monthly total / cap")
    expect(strip.rightLabel.stringValue.contains("$145.00 subs + $18.40 API"),
           "BudgetStripView subscriptions-only mode renders subs + API breakdown")
    expect(strip.subNoteLabel.isHidden == true, "subNoteLabel hidden when subscriptions is primary")

    let kb = KeyBudgetInfo(spend: 42.80, maxBudget: 200.0, budgetDuration: "7d",
                           budgetResetAt: Date().addingTimeInterval(5 * 86400), rpmLimit: 240, tpmLimit: 2_000_000)
    strip.configure(budget: kb, liveRPM: 24, liveTPM: 142_000, subscription: subSummary)
    expect(!strip.isHidden && strip.leftLabel.stringValue.contains("$42.80 / $200.00"),
           "BudgetStripView dual mode keeps LiteLLM /key/info primary bar")
    expect(!strip.subNoteLabel.isHidden && strip.subNoteLabel.stringValue.contains("Monthly total: $163.40 / $300"),
           "BudgetStripView dual mode shows secondary monthly subscription summary line")

    strip.configure(budget: kb, liveRPM: 24, liveTPM: 142_000, subscription: nil)
    expect(strip.subNoteLabel.isHidden == true, "BudgetStripView LiteLLM-only mode hides subNoteLabel")

    // 5. Calendar-month MTD spend & Dashboard JSON
    let hist = HistoryStore()
    let now = Date()
    let todayKey = HistoryStore.dayKey.string(from: now)
    var dayRec = DayRec(tokens: 1_000_000, completion: 100_000, spend: 12.50, requests: 20)
    dayRec.models = [DayRec.ModelRec(name: "claude-sonnet-5", spend: 12.50, tokens: 1_000_000)]
    hist.applyLoaded([todayKey: dayRec])
    let reqLocal = Req(start: now.addingTimeInterval(-5), end: now, genStart: now.addingTimeInterval(-4),
                       prompt: 1_800_000, completion: 200_000, cached: 0,
                       spend: 0, source: "Antigravity", model: "gemini-4-hydrogen")
    hist.creditLocal(reqLocal, 2_000_000)
    let mtd = hist.currentCalendarMonthSpend(now: now)
    expect(abs(mtd.apiSpend - 12.50) < 0.01 && abs(mtd.localTokens - 2_000_000) < 1,
           "currentCalendarMonthSpend aggregates UTC calendar-month API spend (\(mtd.apiSpend)) & local tokens (\(mtd.localTokens))")

    let del1 = AppDelegate(history: hist)
    let json1 = del1.dashboardStatsJSON()
    expect(json1.contains("\"subscriptions\"") && json1.contains("\"allDirectEstimate\"") && json1.contains("\"dayCount\""),
           "dashboardStatsJSON includes subscriptions + allDirectEstimate + dayCount when enabled")

    // 6. Preferences -> Subscriptions & Budget renders cleanly across all 3 themes
    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tb-sub-snap-\(getpid())", isDirectory: true)
    try! fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }
    let savedTheme = TB.theme
    for t in TBTheme.allCases {
        TB.theme = t
        let p = tmpDir.appendingPathComponent("subs-\(t.rawValue).png").path
        expect(PrefsEditor().snapshot(to: p, initialTab: 2) && fm.fileExists(atPath: p),
               "Preferences -> Subscriptions & Budget renders cleanly in \(t.rawValue)")
    }
    TB.theme = savedTheme

    print("SUMMARY: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}

runAllSubscriptionTests()
'''


def main() -> int:
    with open(MAIN_SWIFT, "r", encoding="utf-8") as f:
        src = f.read()
    marker = "// --export-csv <path>:"
    idx = src.find(marker)
    if idx < 0:
        raise RuntimeError("Could not find runner marker in main.swift")

    work = tempfile.mkdtemp(prefix="tb-sub-suite-")
    try:
        test_swift = os.path.join(work, "sub_tests.swift")
        test_bin = os.path.join(work, "sub_tests_bin")
        with open(test_swift, "w", encoding="utf-8") as f:
            f.write(src[:idx] + "\n" + SWIFT_HARNESS)

        comp = subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", test_bin, test_swift],
            cwd=ROOT, capture_output=True, text=True
        )
        if comp.returncode != 0:
            sys.stderr.write("swiftc compile failed:\n" + comp.stderr + "\n")
            return 1

        fake_home = os.path.join(work, "home")
        os.makedirs(fake_home, exist_ok=True)
        env = dict(os.environ)
        env.pop("TOKENBURN_THEME", None)
        env["TOKENBURN_HOME"] = fake_home
        env["TOKENBURN_DEFAULTS_SUITE"] = f"local.tokenburn.subsuite.{os.getpid()}"

        r1 = subprocess.run([test_bin], cwd=ROOT, env=env, text=True)
        if r1.returncode != 0:
            return r1.returncode

        r2 = subprocess.run([test_bin, "--verify-persisted"], cwd=ROOT, env=env, text=True)
        return r2.returncode
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
