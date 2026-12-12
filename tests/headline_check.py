#!/usr/bin/env python3
"""Exercise the real AppKit headline and menu without polling the proxy."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


FIXTURE = r'''
extension LiteLLMSource {
    func replay(_ rows: [[String: Any]], at now: Date, polledAt: Date? = nil) {
        ingest(rows, now: now)
        lastSuccess = polledAt ?? now
    }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func near(_ value: Double, _ expected: Double, _ message: String, tolerance: Double = 1e-8) {
    check(abs(value - expected) <= tolerance, "\(message): got \(value), expected \(expected)")
}

let clock = Date(timeIntervalSince1970: 1_795_458_640)  // 2026-11-23 18:30:40 UTC
let testDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func row(_ id: String, end: Date = clock.addingTimeInterval(-5), duration: Double = 60,
         output: Double, prompt: Double = 0, cached: Double = 0, spend: Double = 0,
         source: String = "fixture", model: String = "fixture") -> [String: Any] {
    [
        "request_id": id, "startTime": end.addingTimeInterval(-duration).timeIntervalSince1970,
        "endTime": end.timeIntervalSince1970, "model_group": model,
        "prompt_tokens": prompt, "completion_tokens": output, "spend": spend,
        "metadata": ["user_api_key_alias": source,
                     "usage_object": ["prompt_tokens_details": ["cached_tokens": cached]]]
    ]
}

func withApp(history: String = "empty.json", _ verify: (AppDelegate) -> Void) {
    let app = AppDelegate(history: HistoryStore(fileURL: testDir.appendingPathComponent(history)))
    app.item.isVisible = false
    app.menu.autoenablesItems = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }
    verify(app)
}

@discardableResult
func tick(_ app: AppDelegate, at now: Date = clock, uptime: Double = 10) -> AppDelegate.LiveRates {
    app.refresh(window: app.windowSpan(now: now), uptime: uptime)
}

func menuRow(_ app: AppDelegate, _ tag: String) -> NSMenuItem {
    // Live rows are matched by their MenuLive tag, never by position.
    guard let item = app.menu.items.first(where: { $0.representedObject as? String == tag }) else {
        fputs("FAIL: missing menu row \(tag)\n", stderr)
        exit(1)
    }
    return item
}

/// The summary block's custom view — the one menu item whose view draws the
/// tokens-burned summary line and the period sparkline (clicks never dismiss the menu).
func summaryView(_ app: AppDelegate) -> SummaryBlockView {
    guard let item = app.menu.items.first(where: { $0.view is SummaryBlockView }),
          let view = item.view as? SummaryBlockView else {
        fputs("FAIL: summary block view missing\n", stderr)
        exit(1)
    }
    return view
}

/// The Refresh Now row's custom view (clicks never dismiss the menu; ⌘R stays live).
func refreshRow(_ app: AppDelegate) -> RefreshRowView {
    guard let item = app.menu.items.first(where: { $0.view is RefreshRowView }),
          let view = item.view as? RefreshRowView else {
        fputs("FAIL: refresh row view missing\n", stderr)
        exit(1)
    }
    return view
}

/// The Top Models block's custom view — the one menu item whose view draws the period's
/// most-used models (a keep-open row; content is fed in place, never via menu.items).
func topModelsView(_ app: AppDelegate) -> TopModelsView {
    guard let item = app.menu.items.first(where: { $0.view is TopModelsView }),
          let view = item.view as? TopModelsView else {
        fputs("FAIL: top models view missing\n", stderr)
        exit(1)
    }
    return view
}

/// Top-level items plus every submenu item, depth-first (the network-symbol sweep must
/// see inside any future submenu).
func allMenuItems(_ items: [NSMenuItem]) -> [NSMenuItem] {
    items.flatMap { [$0] + ($0.submenu.map { allMenuItems($0.items) } ?? []) }
}

func itemIdentityPath(_ items: [NSMenuItem]) -> [ObjectIdentifier] {
    items.flatMap { i in [ObjectIdentifier(i)] + (i.submenu.map { itemIdentityPath($0.items) } ?? []) }
}

/// (text, foregroundColor) runs of an attributed string — empty when nil/blank. Used to
/// pin the menu styling contract (mock parity) without touching pinned text content.
func fgRuns(_ s: NSAttributedString?) -> [(String, NSColor)] {
    var out: [(String, NSColor)] = []
    guard let s, s.length > 0 else { return out }
    let ns = s.string as NSString
    s.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: ns.length)) { value, range, _ in
        if let color = value as? NSColor { out.append((ns.substring(with: range), color)) }
    }
    return out
}

NSApplication.shared.setActivationPolicy(.accessory)

// High cache traffic can legitimately hit 33k under All, but only 217 is output.
UserDefaults.standard.removeObject(forKey: "historyRange")
withApp { app in
    app.litellm.replay([row("cache", output: 13_020, prompt: 1_966_980, cached: 1_966_980)], at: clock)
    let rates = tick(app)
    near(rates.output, 217, "logged output")
    near(app.peak, 217, "output-only peak")
    check(app.item.button?.title.hasSuffix("217 tok/s") == true, "headline must show 217")
    // No spend in the window: the pill stops at tok/s — never "$0.00/hr" padding.
    check(app.item.button?.title.contains("$") != true, "no-spend pill hides the cost segment")
    check((app.item.button?.accessibilityValue() as? String)?.contains("per hour") != true,
          "no-spend accessibility omits the cost phrase")
    app.rebuild(rates: rates)
    // Summary block: ONE view item (summary line + sparkline); the rest is the compact
    // status/controls menu. Styling contract (docs/hero.svg): muted label run,
    // systemOrange value run, muted status row, amber bolt on the status item.
    let summary = summaryView(app)
    let runs = fgRuns(summary.summaryAttr)
    check(runs.contains { (text, color) in color == NSColor.secondaryLabelColor && text.hasPrefix("Tokens burned · 1 Week: ") },
          "summary label run is muted with the period")
    check(runs.contains { (text, color) in color == NSColor.systemOrange && text.hasSuffix(" tok") },
          "summary value run is systemOrange")
    check(summary.summaryAttr.string.hasSuffix(": 0 tok"), "empty history reads 0 tok")
    check(summary.barsAttr.string == "  ", "empty history renders no bars, only the indent")
    check((menuRow(app, "status.proxy").attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        as? NSColor) == NSColor.secondaryLabelColor, "status row is muted")
    check(fgRuns(app.item.button?.attributedTitle)
        .contains { (text, color) in color == NSColor.systemOrange && text.hasPrefix("\u{26A1}\u{FE0E}") },
          "status bolt run is systemOrange")
    check(app.item.button?.attributedTitle.string == app.item.button?.title,
          "status title and attributed title agree")
    check(app.item.button?.layer != nil, "status pill layer exists")
    // Cache accounting invariants, now pinned at the data surface (the All rate row is gone).
    near(rates.totals.all.tokens / rates.window.span, 33_000, "cache stays in All totals")
    near(rates.totals.all.fresh / rates.window.span, 217, "cache must not inflate burn")
    near(rates.five.completion / 300, 43.4, "five-minute average from the same anchor")
    check(rates.totals.groups["fixture"] != nil, "per-source totals survive the condensing")
    // One menu, no submenu: summary block + hint + status (+ warnings) + top models + separator + 10 controls.
    check(app.menu.items.allSatisfy { $0.submenu == nil }, "one menu, no submenu")
    check(app.menu.items.count == 15, "one compact menu (summary block, hint, status, top models, separator, 10 controls)")
    check(app.menu.items.contains { $0.title.contains("click to cycle · day/week/month/year") }, "cycle hint row present")
    for name in ["Open Dashboard…", "Refresh Now", "Copy Summary", "Export CSV…", "Open History File", "Preferences…",
                 "Notification Settings…", "Burn-spike alerts", "Launch at Login", "Quit TokenBurn"] {
        check(app.menu.items.contains { $0.title == name }, "control \(name) present")
    }
    // Restored v1.4 rows keep their old neighbors, in order, as always-enabled actions.
    let controlIdx = { (name: String) in app.menu.items.firstIndex { $0.title == name }! }
    check(controlIdx("Export CSV…") < controlIdx("Open History File")
            && controlIdx("Open History File") < controlIdx("Preferences…"),
          "Open History File sits between Export CSV and Preferences")
    check(controlIdx("Preferences…") < controlIdx("Notification Settings…")
            && controlIdx("Notification Settings…") < controlIdx("Burn-spike alerts"),
          "Notification Settings sits after Preferences")
    for name in ["Open History File", "Notification Settings…"] {
        let restored = app.menu.items.first { $0.title == name }!
        check(restored.isEnabled && restored.action != nil && restored.target != nil,
              "\(name) is an always-enabled action item")
    }
    // Built-in dashboard action: always enabled, ⌘D, sitting immediately after the
    // separator and immediately before Refresh Now.
    let dash = app.menu.items.first { $0.title == "Open Dashboard…" }!
    check(dash.isEnabled && dash.action != nil && dash.target != nil,
          "Open Dashboard… is an always-enabled action item")
    let dashIdx = app.menu.items.firstIndex { $0.title == "Open Dashboard…" }!
    check(app.menu.items[dashIdx - 1].isSeparatorItem && app.menu.items[dashIdx + 1].title == "Refresh Now",
          "Open Dashboard… sits right after the separator and right before Refresh Now")
    // The Top Models block is one keep-open view item sitting immediately above that
    // separator — hence above Open Dashboard… and Refresh Now. With no model usage in
    // the period it hides and collapses to zero height (no empty menu row).
    check(app.menu.items[dashIdx - 2].view is TopModelsView,
          "top models view sits right above the actions separator (above Open Dashboard… / Refresh Now)")
    let top = topModelsView(app)
    check(top.rowAttrs.isEmpty && top.headerAttr.length == 0, "empty period renders no top-models rows")
    check(top.isHidden && top.frame.height == 0, "empty top-models view collapses to zero height")
    check(app.menu.items.last?.title == "Quit TokenBurn", "quit stays last")
    check(app.menu.items.first { $0.title == "Refresh Now" }?.keyEquivalent == "r", "⌘R equivalent retained")
    check(app.menu.items.first { $0.title == "Open Dashboard…" }?.keyEquivalent == "d", "⌘D equivalent for Open Dashboard…")
    check(app.menu.items.first { $0.title == "Copy Summary" }?.keyEquivalent == "c", "⌘C equivalent retained")
    check(app.menu.items.first { $0.title == "Preferences…" }?.keyEquivalent == ",", "⌘, equivalent retained")
    check(refreshRow(app).onRefresh != nil, "refresh row wired to the refresh path")
    refreshRow(app).flashRefreshing()
    check(refreshRow(app).refreshing, "refresh row acknowledges with a refreshing state")
    check(app.menu.items.filter { $0.title == "Details" }.isEmpty, "Details submenu removed")
    check(rates.summary.contains("217 tok/s out · 217 tok/s burn"), "copy uses the raw window")
    for item in allMenuItems(app.menu.items) {
        let title = item.title.lowercased()
        check(!["network activity", "grok", "download", "upload", "mb/s", "kb/s", "b/s down"]
            .contains { title.contains($0) }, "network row \(title)")
    }
}
withApp { app in
    app.litellm.replay([row("input", output: 0, prompt: 1_980_000)], at: clock)
    tick(app)
    check(app.item.button?.title == "idle" && app.peak == 0, "uncached input alone is not output")
}
withApp { app in
    app.litellm.replay([row("high-output", output: 1_980_000)], at: clock)
    tick(app)
    check(app.item.button?.title.hasSuffix("33k tok/s") == true, "real high output must not be capped")
}
print("PASS: 33k cache-inclusive traffic shows 217 output tok/s; no byte rates; real 33k output uncapped")

withApp { app in
    // Pill $/hr: when the live window carries spend, the pill reads
    // "⚡︎ N tok/s · $X/hr" using the same money() rate as the spike notification
    // (spend / span * 3600 — one source of truth, no new semantics).
    app.litellm.replay([row("billable", output: 6_000, spend: 0.01)], at: clock)
    let rates = tick(app)
    near(rates.perHour, 0.6, "pill per-hour shares the window-spend definition")
    check(app.item.button?.title.hasSuffix("100 tok/s · $0.60/hr") == true, "dual pill shows the live $/hr")
    check(app.item.button?.attributedTitle.string == app.item.button?.title,
          "cost segment rides the same title/attributed gate")
    check(fgRuns(app.item.button?.attributedTitle).contains { (text, color) in
        color == NSColor.systemOrange && text.hasPrefix("\u{26A1}\u{FE0E}")
    }, "dual pill keeps the amber bolt run")
    check(app.item.button?.attributedTitle.string.hasSuffix("$0.60/hr") == true,
          "cost segment rides inside the styled value run")
    check((app.item.button?.accessibilityValue() as? String)?.contains("$0.60 per hour") == true,
          "accessibility conveys the per-hour cost")
    check(app.item.button?.toolTip?.contains(" · $0.60/hr · ") == true, "tooltip shows the live $/hr")
    check(!fgRuns(app.item.button?.attributedTitle).contains { (text, _) in text.hasSuffix("/hr") },
          "<$1/hr cost run keeps the status bar's adaptive ink (no explicit fg)")
    // Churn gate takes the full string: same output tok/s, richer re-snapshot (extra
    // prompt tokens and spend) → the pill rewrites (title, attributed title, layer
    // all move together, as today).
    app.litellm.replay([row("billable", output: 6_000, prompt: 1_000, spend: 0.02)], at: clock)
    tick(app, uptime: 11)
    check(app.item.button?.title.hasSuffix("100 tok/s · $1.20/hr") == true, "cost segment updates through the gate")
    // And an unchanged second must not churn the pill at all.
    let steady = app.item.button?.title
    tick(app, at: clock.addingTimeInterval(1), uptime: 12)
    check(app.item.button?.title == steady, "unchanged tick keeps the pill identical")
}
print("PASS: pill shows live $/hr when billed, tok/s-only when not; gate covers the full string")

withApp { app in
    // $/hr tier tint on the pill's cost run: < $1/hr inherits the status bar's ink
    // (asserted above); $1–$5/hr runs systemOrange; ≥ $5/hr runs systemRed.
    app.litellm.replay([row("tiered", output: 6_000, spend: 0.05)], at: clock)
    _ = tick(app)
    check(app.item.button?.title.hasSuffix("100 tok/s · $3.00/hr") == true, "warm tier pill text")
    check(fgRuns(app.item.button?.attributedTitle).contains { (text, color) in
        color == NSColor.systemOrange && text == "$3.00/hr"
    }, "$1–$5/hr cost run is systemOrange")
    // Ingest keeps the richer snapshot, so the hot re-snapshot adds prompt tokens to
    // pass the same gate the billable block exercises (equal-total copies are dropped).
    app.litellm.replay([row("tiered", output: 6_000, prompt: 1_000, spend: 0.10)], at: clock)
    _ = tick(app, uptime: 11)
    check(app.item.button?.title.hasSuffix("100 tok/s · $6.00/hr") == true, "hot tier pill text")
    check(fgRuns(app.item.button?.attributedTitle).contains { (text, color) in
        color == NSColor.systemRed && text == "$6.00/hr"
    }, "≥$5/hr cost run is systemRed")
    // The tier tint is scoped to the cost run: the bolt keeps its own amber.
    check(fgRuns(app.item.button?.attributedTitle).contains { (text, color) in
        color == NSColor.systemOrange && text.hasPrefix("\u{26A1}\u{FE0E}")
    }, "hot tier keeps the amber bolt run")
}
print("PASS: pill $/hr tiers — ink below $1/hr, systemOrange $1–$5/hr, systemRed ≥ $5/hr")

withApp { app in
    // .average pill: the $/hr must ride the 300s window the pill displays. A burn that
    // ended before the stretched live window still bills the 5-min average — fivePerHour,
    // with spendKnown gated on rates.five.spend > 0 (the 60s window spends nothing here).
    app.litellm.replay([
        row("avg-pin", end: clock.addingTimeInterval(-40), duration: 60, output: 30),
        row("avg-burn", end: clock.addingTimeInterval(-130), duration: 180, output: 300, spend: 0.5),
    ], at: clock)
    tick(app)                       // idle → pendingState(.average)
    let rates = tick(app, uptime: 11)  // hysteresis met: .average
    check(app.item.button?.title.hasPrefix("·") == true && app.item.button?.title.contains(" tok/s avg") == true,
          "average state reached")
    near(rates.totals.all.spend, 0, "live window carries no spend")
    near(rates.five.spend, 0.5, "five-minute window carries the burn")
    near(rates.fivePerHour, 6.0, "average pill rate from the 300s window")
    check(app.item.button?.title.hasSuffix("1.1 tok/s avg · $6.00/hr") == true,
          "average pill bills the 300s window while the 60s window spends nothing")
    check(fgRuns(app.item.button?.attributedTitle).contains { (text, color) in
        color == NSColor.systemRed && text == "$6.00/hr"
    }, "average pill's ≥$5/hr cost run is systemRed")
}
print("PASS: .average pill bills the 300s window when the 60s window spends nothing")

withApp { app in
    let end = clock.addingTimeInterval(-75)
    let start = end.addingTimeInterval(-60)
    var request = row("equal-first-and-end", end: end, output: 12_000)
    request["completionStartTime"] = request["endTime"]
    app.litellm.replay([request], at: clock)
    let rates = tick(app)
    near(rates.totals.all.completion, 12_000, "equal end/first-token timestamps preserve output")
    near(rates.output, 100, "12k logged tokens over a 120s window")
    near(rates.five.completion / 300, 40, "five-minute output from the same anchor")
    near(app.litellm.totals(from: start, to: end).all.completion / 60, 200, "legacy fixed 60s rate")
    check(rates.window.end == end && rates.window.span == 120, "lag stretches from exact completion")
    check(app.item.button?.title.hasSuffix("~100 tok/s") == true, "delayed rate marker")
    check(app.item.button?.toolTip?.contains("120s window · newest log 75s ago") == true, "actual log age tooltip")
    app.rebuild(rates: rates)
    check(menuRow(app, "status.proxy").title.hasSuffix("polled 0s ago"), "poll age is not log age")
    check(rates.summary.hasPrefix("TokenBurn: 100 tok/s out"), "copy shares stretched window")
    for (age, span) in [(0.0, 60.0), (15, 60), (15.5, 60.5), (254.5, 299.5), (255, 300), (599.5, 300)] {
        let window = app.windowSpan(now: end.addingTimeInterval(age))
        check(window.end == end && window.hasRecentLogs, "completion retained at age \(age)")
        near(window.span, span, "window at age \(age)")
    }
    let stale = end.addingTimeInterval(600)
    app.litellm.replay([], at: stale)
    app.menuOpen = true
    let status = menuRow(app, "status.proxy")
    let waiting = tick(app, at: stale, uptime: 11)
    check(app.item.button?.title == "waiting" && app.headlineEMA == 0, "stale window clears headline")
    check(!waiting.window.hasRecentLogs && waiting.summary.contains("waiting"), "no stale summary rate")
    check(status.title.hasSuffix("polled 0s ago"), "HTTP works with an expired log window")
}
print("PASS: equal first/end preserves 12k output; delayed window 120s/100 tok/s; stale waits")

do {
    let source = LiteLLMSource()
    // First token/end land in the same millisecond, but straddle the window cut.
    var r = row("short-generation", output: 120, prompt: 120, cached: 40, spend: 1.2)
    r["startTime"] = "2026-11-23T18:30:39Z"
    r["completionStartTime"] = "2026-11-23T13:30:40.000125-05:00"
    r["endTime"] = "2026-11-23 18:30:40.000625"
    var short = row("short-request", output: 80)
    short["startTime"] = "2026-11-23T18:30:40.000125"
    short["endTime"] = "2026-11-23T18:30:40.000625Z"
    source.replay([r, short], at: clock.addingTimeInterval(1))
    let begin = clock.addingTimeInterval(-1)
    let cut = clock.addingTimeInterval(0.000375)
    let end = clock.addingTimeInterval(0.000625)
    check(source.newestEnd == end, "microsecond end retained")
    let all = source.totals(from: begin, to: end, by: \.source, also: \.model)
    let left = source.totals(from: begin, to: cut)
    let right = source.totals(from: cut, to: end, by: \.source, also: \.model)
    near(all.all.completion, 200, "full short phases")
    near(right.all.completion, 100, "half of each short phase", tolerance: 0.2)
    let fast = source.totalsLive(from: cut, to: end, by: \.source, also: \.model, extraFrom: begin)
    check(fast.all.rowCount == 2 && right.all.rowCount == 2, "diagnostic count includes each overlapping row")
    check(fast.all.requests < Double(fast.all.rowCount), "fractional requests and matched rows are distinct")
    for (name, key) in [("all", \Totals.tokens), ("fresh", \Totals.fresh), ("out", \Totals.completion),
                        ("cached", \Totals.cached), ("spend", \Totals.spend), ("requests", \Totals.requests)] {
        near(left.all[keyPath: key] + right.all[keyPath: key], all.all[keyPath: key], "\(name) split conservation")
        near(fast.all[keyPath: key], right.all[keyPath: key], "\(name) live total parity")
        near(fast.groups["fixture"]![keyPath: key], right.groups["fixture"]![keyPath: key], "\(name) per-source parity")
        near(fast.groups2["fixture"]![keyPath: key], right.groups2["fixture"]![keyPath: key], "\(name) per-model parity")
        near(fast.extra[keyPath: key], all.all[keyPath: key], "\(name) extra window parity")
        near(fast.five[keyPath: key], all.all[keyPath: key], "\(name) five-minute parity")
    }
}
do {
    let source = LiteLLMSource()
    let start = clock.addingTimeInterval(-65), end = clock.addingTimeInterval(-5)
    var early = row("bad-first-early", output: 60)
    early["completionStartTime"] = start.addingTimeInterval(-1).timeIntervalSince1970
    var late = row("bad-first-late", output: 60)
    late["completionStartTime"] = end.addingTimeInterval(1).timeIntervalSince1970
    var missing = row("invalid-end", end: start, duration: 0, output: 60)
    missing.removeValue(forKey: "endTime")
    var epochMillis = row("epoch-ms", output: 60)
    epochMillis["startTime"] = start.timeIntervalSince1970 * 1000
    epochMillis["endTime"] = end.timeIntervalSince1970 * 1000
    epochMillis["completionStartTime"] = start.timeIntervalSince1970 * 1000
    var badTimestamp = row("bad-timestamp", output: 50_000)
    badTimestamp["startTime"] = true
    var badTokens = row("bad-tokens", output: -100_000, cached: -20, spend: -0.01)
    badTokens["prompt_tokens"] = true
    source.replay([early, late, missing, epochMillis, badTimestamp, badTokens,
                   row("future", end: clock.addingTimeInterval(1), output: 100_000)], at: clock)
    check(source.reqs.count == 5, "reject boolean times and future completions")
    check(source.reqs["invalid-end"]?.end == start.addingTimeInterval(0.5), "invalid end fallback")
    near(source.totals(from: start, to: end).all.completion, 240, "invalid first-token times preserve output")
    near(source.totals(from: start, to: end).all.fresh, 240, "invalid token counts cannot distort burn")
    near(source.totals(from: start, to: end).all.spend, -0.01, "signed spend retained")
}
print("PASS: microsecond log phases, split conservation, invalid timestamp and token handling")

withApp { app in
    let beforeWake = clock.addingTimeInterval(-12)
    app.litellm.replay([row("old", end: beforeWake, output: 12_000)], at: beforeWake)
    tick(app, at: beforeWake, uptime: 1)
    app.wokeAt = clock
    let waking = tick(app)
    check(waking.window.warmingUp && app.item.button?.title == "waking", "wake label with a pre-wake poll")
    check(app.headlineEMA == 0, "wake clears pre-sleep output")
    app.rebuild(rates: waking)
    app.menuOpen = true
    let status = menuRow(app, "status.proxy")
    let reconnected = clock.addingTimeInterval(31)
    app.litellm.replay([], at: reconnected)
    tick(app, at: reconnected, uptime: 41)
    check(app.item.button?.title == "waiting", "end of grace must not revive pre-wake rates")
    check(status.title.hasSuffix("polled 0s ago"), "open status transitions from waking")
    let end = reconnected.addingTimeInterval(2)
    app.litellm.replay([row("new", end: end, duration: 2, output: 6_000)], at: end)
    let live = tick(app, at: end, uptime: 43)
    check(live.window.end == end && live.output > 0, "first post-wake completion resumes rate")
    let rewind = tick(app, at: reconnected, uptime: 44)
    check(!rewind.window.hasRecentLogs && rewind.five.completion == 0, "wall clock rollback excludes future cached log")
}
withApp { app in
    let newer = clock.addingTimeInterval(9)
    app.litellm.replay([row("earlier", output: 6_000),
                       row("later", end: newer, output: 90_000)], at: newer)
    let rates = tick(app)
    near(rates.output, 100, "clock rollback cannot include output from a future completion")
    near(rates.five.completion, 6_000, "five-minute rate excludes future completion too")
}
for intervals in [[2.0], [0.0, 0.5, 0.5, 1.0, 2.0]] {
    withApp { app in
        app.litellm.replay([row("first", output: 6_000)], at: clock)
        tick(app)
        app.litellm.replay([row("second", output: 6_000)], at: clock)
        for dt in intervals { tick(app, at: clock.addingTimeInterval(dt), uptime: 10 + dt) }
        near(app.headlineEMA, 200 - 100 * pow(0.55, 2), "elapsed smoothing independent of refresh count")
        check(app.peak == 200, "peak is not smoothed")
        let next = clock.addingTimeInterval(90)
        app.litellm.replay([row("input", end: next, duration: 1, output: 0, prompt: 100)], at: next)
        let before = app.headlineEMA
        tick(app, at: next, uptime: 14)
        near(app.headlineEMA, before * pow(0.25, 2), "decay across elapsed time")
    }
}
print("PASS: wake, clock rollback, repeated refresh, and elapsed EMA")

withApp { app in
    let a = "identical source prefix A", b = "identical source prefix B"
    app.litellm.replay([row("a", output: 600, spend: 0.1, source: a, model: "alpha"),
                        row("b", output: 60, spend: 0.01, source: b, model: "beta")], at: clock)
    app.rebuild(rates: tick(app))
    app.menuOpen = true
    let summary = summaryView(app)
    let before = summary.summaryAttr.string
    let layout = itemIdentityPath(app.menu.items)
    app.litellm.replay([row("b-more", output: 1_200, spend: 0.2, source: b, model: "beta")], at: clock)
    let rates = tick(app, uptime: 11)
    check(itemIdentityPath(app.menu.items) == layout, "open menu structure must not change on rank flip")
    check(summary.summaryAttr.string == before, "live-window churn never rewrites the summary block")
    check(rates.totals.groups[b]!.fresh > rates.totals.groups[a]!.fresh, "per-source totals flip with the new data")
    let later = clock.addingTimeInterval(90)
    app.litellm.replay([row("c", end: later, duration: 1, output: 60, source: "third")], at: later)
    let churned = tick(app, at: later, uptime: 101)
    check(churned.totals.groups.keys.contains("third") && churned.totals.groups2.keys.contains("fixture"),
          "new sources/models aggregate in place")
    check(itemIdentityPath(app.menu.items) == layout, "open menu structure must not change on source churn")
    let stale = later.addingTimeInterval(600)
    app.litellm.replay([], at: stale)
    let expired = tick(app, at: stale, uptime: 701)
    check(!expired.window.hasRecentLogs && expired.totals.all.fresh == 0, "expired window zeroes live totals")
    check(itemIdentityPath(app.menu.items) == layout, "open menu structure must not change on expiry")
}
print("PASS: open menu structure stays frozen across reorder, churn and expiry")

let day = HistoryStore.dayKey.string(from: Date())
let legacyURL = testDir.appendingPathComponent("legacy.json")
let legacy = Data("""
    {"\(day)":{"tokens":850,"completion":100,"spend":1.25,"requests":2,"grokTokens":1980000}}
    """.utf8)
try! legacy.write(to: legacyURL)
withApp(history: "legacy.json") { app in
    check(app.history.days[day]?.grokTokens == 1_980_000, "legacy field still decodes")
    near(app.history.totalTokens, 850, "history total excludes estimates")
    check(app.history.chart(.all).summary.contains("850 tok"), "chart excludes estimates")
    app.rebuild(rates: tick(app))
    app.menuOpen = true
    let summary = summaryView(app)
    check(summary.onCycle != nil, "summary block wired to the cycle handler")
    check(summary.summaryAttr.string.hasPrefix("Tokens burned · 1 Week: "), "summary shows the persisted period")
    check(summary.summaryAttr.string.contains("850 tok"), "summary excludes estimates")
    check(!summary.summaryAttr.string.contains("1.98B"), "grok estimate stays out of the summary")
    check(fgRuns(summary.summaryAttr).contains { (text, color) in
        color == NSColor.systemOrange && text.contains("850 tok")
    }, "summary value run is systemOrange")
    check(fgRuns(summary.barsAttr).contains { (text, color) in
        color == NSColor.systemOrange && text == "█"
    }, "sparkline keeps the amber peak")
    // Compact detail line under the sparkline: period spend + requests (no attributed
    // app exists in this legacy file, so the "top:" segment is absent).
    check(summary.detailAttr.string.contains("$1.25 burned") && summary.detailAttr.string.contains("2 reqs"),
          "detail line shows period spend and requests")
    check(!summary.detailAttr.string.contains("top:"), "detail line omits the top app when none is attributed")
    check(app.menu.items.count == 15, "history data lives inside the summary view (menu stays compact)")
    // In-place stability on an open menu: live per-source attribution (credit) never
    // touches the day aggregate, so the summary must stay put; structure stays frozen.
    // (The aggregate only moves via the server daily-refresh path; the in-place redraw
    // of the view itself is pinned by the cycle block below.)
    let before = summary.summaryAttr.string
    let layout = itemIdentityPath(app.menu.items)
    app.history.credit(Req(start: Date(), end: Date().addingTimeInterval(1), genStart: Date(),
                           prompt: 0, completion: 4_150, cached: 0, spend: 0.1,
                           source: "fixture", model: "m"), 4_150, 0.1)
    tick(app, uptime: 11)
    check(itemIdentityPath(app.menu.items) == layout, "open menu structure must not change on history credit")
    check(summary.summaryAttr.string == before && summary.summaryAttr.string.contains("850 tok"),
          "per-source credit never inflates the summary aggregate")
    let csv = app.history.csvDocument()
    check(csv.components(separatedBy: "\r\n").dropFirst(2).prefix(2) ==
            ["date,tokens,completion,spend,requests", "\(day),850.0,100.0,1.250000,2"], "CSV reports only measured usage")
    app.history.save()
    check((try? Data(contentsOf: legacyURL)) == legacy, "diagnostic must not rewrite valid history")
}
print("PASS: legacy estimates stay on disk but do not appear in history totals, summary or CSV")

// Cycle contract: the summary block cycles 1 Day → 1 Week → 1 Month → 1 Year → back on
// its click handler and persists each choice on the shared "historyRange" key.
UserDefaults.standard.set("1 Day", forKey: "historyRange")
withApp { app in
    check(app.summarySpan == .day, "stored 1 Day seeds the summary period")
    app.rebuild(rates: tick(app))
    let summary = summaryView(app)
    for raw in ["1 Week", "1 Month", "1 Year", "1 Day"] {
        app.cycleSummarySpan()
        check(UserDefaults.standard.string(forKey: "historyRange") == raw, "cycle persists \(raw)")
        check(summary.summaryAttr.string.hasPrefix("Tokens burned · \(raw): "), "summary shows \(raw) after the cycle")
    }
    UserDefaults.standard.set("1 Week", forKey: "historyRange")
}
print("PASS: summary cycle contract — day → week → month → year → back, persisted on historyRange")

// Top Models block: the period's most-used models in the menu, right above the actions
// separator. The helper on HistoryStore is the single shared calculation with the
// dashboard's per-range rollup: tokens descending, spend tie-breaker, capped at five
// for the menu while the dashboard takes the full ranked list.
do {
    let url = testDir.appendingPathComponent("topmodels.json")
    let day = HistoryStore.dayKey.string(from: Date())
    let record = "{\"tokens\":15500,\"spend\":20.1,\"requests\":70,\"models\":[" +
        "[\"anthropic/claude-opus-4-1\",3.0,5000],[\"openai/gpt-5\",2.5,4000]," +
        "[\"anthropic/claude-sonnet-tie-hi\",9.0,3000],[\"openai/gpt-tie-lo\",4.0,3000]," +
        "[\"anthropic/claude-haiku-4\",1.0,2000],[\"openai/gpt-4o-mini\",0.5,1000],[\"openai/o3\",0.1,500]]}"
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "topmodels.json") { app in
        let top = app.history.topModels(.week)
        check(top.count == 5, "top-models helper caps at five (7 fixture models)")
        check(top.map { $0.tokens } == [5000, 4000, 3000, 3000, 2000], "top models sorted by tokens descending")
        check(top[2].name == "anthropic/claude-sonnet-tie-hi" && top[3].name == "openai/gpt-tie-lo",
              "equal tokens tie-break on spend descending")
        check(!top.contains { $0.name == "openai/gpt-4o-mini" || $0.name == "openai/o3" },
              "models past the cap stay out")
        check(app.history.topModels(.day).map { $0.tokens } == top.map { $0.tokens },
              "1 Day window over the same fixture day ranks identically")
        guard let stats = (try? JSONSerialization.jsonObject(with: Data(app.dashboardStatsJSON().utf8))) as? [String: Any],
              let ranges = stats["ranges"] as? [String: Any],
              let weekRange = ranges["1 Week"] as? [String: Any],
              let dashModels = weekRange["models"] as? [[String: Any]] else {
            fputs("FAIL: dashboard stats missing ranges/1 Week/models\n", stderr)
            exit(1)
        }
        check(dashModels.count == 7, "dashboard rollup keeps every model (uncapped shared helper)")
        check((dashModels.first?["name"] as? String) == "anthropic/claude-opus-4-1",
              "dashboard ranks models by the same shared helper")
        app.rebuild(rates: tick(app))
        app.menuOpen = true
        let view = topModelsView(app)
        check(view.headerAttr.string == "  Top models", "muted top-models header")
        check(view.rowAttrs.count == 5, "menu block renders five compact model rows")
        check(view.rowAttrs[0].string == "  claude-opus-4-1        5.0k tok · $3.00",
              "first model row formats name · tokens · spend")
        check(view.rowAttrs[2].string == "  claude-sonnet-tie-hi   3.0k tok · $9.00",
              "tie row keeps the spend segment")
        check(!view.rowAttrs.contains { $0.string.contains("gpt-4o-mini") || $0.string.contains("o3") },
              "menu block drops models past the cap")
        check(view.headerAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            == NSColor.secondaryLabelColor, "top-models header is muted")
        // The block is a menu item whose view sits right above the separator, so open
        // menus can cycle periods with 2 vs 5 models without touching menu.items.
        let layout = itemIdentityPath(app.menu.items)
        app.cycleSummarySpan()
        check(itemIdentityPath(app.menu.items) == layout, "cycling periods never mutates the open menu structure")
        check(topModelsView(app) === view, "the top-models view is updated in place across cycles")
    }
}
print("PASS: top-models helper caps at five, ties on spend; menu block renders compact rows")

// P0: relaunch re-credit — reqs is in-memory only, so a relaunch re-ingests the
// deep-sweep window as first-seen. The per-day credit watermark must keep bySource
// stable across the re-ingest while the day aggregates stay untouched.
do {
    let store = HistoryStore(fileURL: testDir.appendingPathComponent("empty.json"))
    func wire(_ source: LiteLLMSource) {
        source.onCredit = { req, tokens, spend, resnap in store.credit(req, tokens, spend, resnapshot: resnap) }
    }
    let launched = LiteLLMSource()
    wire(launched)
    let rows = [row("wm-a", output: 1_000, prompt: 0, spend: 0.1, source: "alpha"),
                row("wm-b", end: clock.addingTimeInterval(-3), output: 2_000, prompt: 0, spend: 0.2, source: "beta")]
    launched.replay(rows, at: clock)
    let key = HistoryStore.dayKey.string(from: clock)
    check(store.days[key]?.bySource?["alpha"]?.t == 1_000, "first-seen credit lands in bySource")
    check(store.days[key]?.bySource?["beta"]?.t == 2_000, "first-seen credit lands in bySource")
    check(store.days[key]?.tokens == 0, "credit never touches the day aggregate")
    // Relaunch: a fresh source re-ingests the same rows as first-seen.
    let relaunched = LiteLLMSource()
    wire(relaunched)
    relaunched.replay(rows, at: clock.addingTimeInterval(1))
    check(store.days[key]?.bySource?["alpha"]?.t == 1_000, "re-ingested rows must not re-credit bySource")
    check(store.days[key]?.bySource?["beta"]?.t == 2_000, "re-ingested rows must not re-credit bySource")
    check(store.days[key]?.tokens == 0, "day aggregate stays equal across the re-ingest")
    // New traffic past the watermark still credits.
    relaunched.replay([row("wm-c", end: clock.addingTimeInterval(-2), output: 500, prompt: 0, spend: 0.05, source: "gamma")], at: clock.addingTimeInterval(2))
    check(store.days[key]?.bySource?["gamma"]?.t == 500, "new traffic past the watermark still credits")
    // Richer re-snapshot of an already-credited row: the growth passes the gate.
    var richer = row("wm-a", output: 3_000, prompt: 0, spend: 0.3, source: "alpha")
    richer["endTime"] = clock.addingTimeInterval(-4).timeIntervalSince1970
    relaunched.replay([richer], at: clock.addingTimeInterval(3))
    check(store.days[key]?.bySource?["alpha"]?.t == 3_000, "re-snapshot growth credits exactly the delta")
    // And the watermark round-trips through the day record for the next launch.
    check(store.days[key]?.creditedWatermark != nil, "credit watermark persists on the day record")
}
print("PASS: relaunch re-credit gated by the per-day watermark; deltas and new traffic still credit")

// Antigravity local credits (v1.9.1): direct Google traffic bypasses the proxy, so its
// tokens fold into the additive DayRec.localTokens field and are NOT gated by the
// proxy's per-day creditedWatermark — that mark belongs to the proxy stream (LiteLLM
// rows are first-seen-gated by it), and every recent day already carries one, which
// would drop all Antigravity history. AntigravitySource's own per-DB step-idx
// watermark (persisted once per scan batch, in antigravity-seen.json) is that stream's
// dedup mechanism instead. Accepted: a crash between a local fold and its batch's
// persist re-credits that batch on the next launch (duplicate localTokens/bySource for
// at most one batch) — deliberately unpinned so a future tighter dedup can land.
do {
    let url = testDir.appendingPathComponent("localwm.json")
    let day = HistoryStore.dayKey.string(from: clock)
    // Proxy aggregate for the day plus a watermark that already covers this step time
    // (r.start == watermark: the proxy gate would block this exact row).
    let record = #"{"tokens":1000,"spend":1.0,"requests":2,"creditedWatermark":"2026-11-23T18:30:40.000000Z"}"#
    try Data(#"{"\#(day)":\#(record)}"#.utf8).write(to: url)
    let store = HistoryStore(fileURL: url)
    let req = Req(start: clock, end: clock.addingTimeInterval(2), genStart: clock.addingTimeInterval(1),
                  prompt: 100, completion: 400, cached: 0, spend: 0,
                  source: AntigravitySource.sourceName, model: "gemini-4-hydrogen")
    store.creditLocal(req, 500)
    check(store.days[day]?.localTokens == 500, "local credit accrues to DayRec.localTokens")
    check(store.days[day]?.bySource?["Antigravity"]?.t == 500,
          "local credit lands in bySource at/below the proxy watermark")
    check(store.days[day]?.tokens == 1000, "local credit never touches the server aggregate")
    check(store.days[day]?.spend == 1.0 && store.days[day]?.requests == 2, "spend/requests stay proxy-only")
    check(store.days[day]?.creditedWatermark == "2026-11-23T18:30:40.000000Z",
          "local credit leaves the proxy watermark untouched")
    near(store.totalTokens, 1500, "all-time total sums tokens + localTokens")
}
print("PASS: Antigravity local credits bypass the proxy watermark and accrue to localTokens")

// localTokens is additive in every headline surface, never part of the server
// aggregates, and survives daily-refresh overwrites by construction.
do {
    let day = HistoryStore.dayKey.string(from: Date())
    let record = #"{"tokens":2000,"completion":500,"spend":3.0,"requests":4,"localTokens":600,"bySource":{"Antigravity":{"t":600,"s":0}}}"#
    let url = testDir.appendingPathComponent("localsurf.json")
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "localsurf.json") { app in
        near(app.history.totalTokens, 2600, "history total includes localTokens")
        let chart = app.history.chart(.all)
        near(chart.rangeTok, 2600, "chart range includes localTokens")
        check(chart.summary.contains("2.6k tok"), "chart summary includes localTokens")
        let lines = app.history.sourceLines(.all)
        check(lines.contains { $0.name == "Antigravity" && $0.tokens == 600 },
              "sourceLines attribute local usage to Antigravity")
        // The server aggregate (2000) carries no bySource entry, so it stays the
        // unattributed residual; localTokens never leaks into that residual because
        // its bySource fold matches the localTokens increment.
        check(lines.contains { $0.name == "other" && $0.tokens == 2000 },
              "unattributed proxy traffic stays in other; local usage does not pollute it")
        guard let stats = (try? JSONSerialization.jsonObject(with: Data(app.dashboardStatsJSON().utf8))) as? [String: Any],
              let ranges = stats["ranges"] as? [String: Any],
              let week = ranges["1 Week"] as? [String: Any],
              let apps = week["apps"] as? [[String: Any]],
              let daily = week["daily"] as? [[String: Any]] else {
            fputs("FAIL: dashboard stats missing ranges/1 Week surfaces\n", stderr)
            exit(1)
        }
        near(week["tokens"] as? Double ?? -1, 2600, "dashboard range tokens include localTokens")
        near(week["spend"] as? Double ?? -1, 3.0, "dashboard spend stays proxy-only")
        near(week["requests"] as? Double ?? -1, 4.0, "dashboard requests stay proxy-only")
        near(daily.last?["tokens"] as? Double ?? -1, 2600, "daily series includes localTokens")
        let ag = apps.first { ($0["name"] as? String) == "Antigravity" }
        near(ag?["sharePct"] as? Double ?? -1, 600.0 / 2600.0 * 100,
             "Antigravity share denominator includes local tokens", tolerance: 0.001)
        let csv = app.history.csvDocument()
        check(csv.components(separatedBy: "\r\n").dropFirst(2).prefix(2) ==
                ["date,tokens,completion,spend,requests,local_tokens", "\(day),2000.0,500.0,3.000000,4,600.0"],
              "CSV emits the local_tokens column when local usage exists")
    }
    // Without any local data the CSV keeps the legacy column set and order.
    let plain = HistoryStore(fileURL: testDir.appendingPathComponent("nolocal.json"))
    check(plain.csvDocument().components(separatedBy: "\r\n").dropFirst(2).first
            == "date,tokens,completion,spend,requests",
          "no local_tokens column when no day holds local usage")
}
print("PASS: localTokens surfaces in totals, chart, apps, dashboard and CSV; stays out of spend/requests")

// applyLoaded merges localTokens like the aggregates: the bulk side may only revise upward.
do {
    let day = HistoryStore.dayKey.string(from: clock)
    let url = testDir.appendingPathComponent("localmerge.json")
    try Data("{\"\(day)\":{\"tokens\":100,\"localTokens\":40}}".utf8).write(to: url)
    let store = HistoryStore(fileURL: url)
    check(store.days[day]?.localTokens == 40, "disk localTokens decodes")
    var rec = store.days[day]!
    rec.localTokens = 70   // in-memory side holds a higher local fold (simulated)
    store.mergeDone = false
    store.applyLoaded([day: rec])
    check(store.days[day]?.localTokens == 70, "applyLoaded merges localTokens with max()")
    check(store.days[day]?.tokens == 100, "applyLoaded keeps aggregates intact")
}
print("PASS: applyLoaded merges localTokens upward like the aggregates")

// P0: one shared env-file parser — a file the Preferences validation accepts
// (export prefix, quotes, comments) must yield the same key to the poller path.
do {
    let envURL = testDir.appendingPathComponent("fixture.env")
    try! Data("export LITELLM_API_KEY=sk-test\n# comment line\n".utf8).write(to: envURL)
    UserDefaults.standard.set(envURL.path, forKey: "envFile")
    defer {
        UserDefaults.standard.removeObject(forKey: "envFile")
        Config.invalidateKeyCache()
    }
    Config.invalidateKeyCache()
    check(Config.envFileHasAPIKey(envURL.path), "Preferences validation accepts an export-prefixed key")
    check(Config.apiKey() == "sk-test", "the poller resolves the same key from the same file")
    try! Data("LITELLM_API_KEY=\"sk-quoted\"\n".utf8).write(to: envURL)
    Config.invalidateKeyCache()
    check(Config.apiKey() == "sk-quoted", "quoted entries parse identically on both paths")
}
print("PASS: shared env-file parser — validation and the poller agree on export/quoted files")

// P0: a present-but-undecodable history file is quarantined (copy), never overwritten,
// and the store reports the failure — the same gate the --once/--export-csv CLI paths
// check before proceeding.
do {
    let corruptURL = testDir.appendingPathComponent("corrupt.json")
    let garbage = Data("this is not json at all \u{FFFD}\n".utf8)
    try! garbage.write(to: corruptURL)
    let store = HistoryStore(fileURL: corruptURL)
    check(store.lastReadError != nil, "garbage history reports a read failure")
    check(store.days.isEmpty, "garbage history loads empty")
    check((try? Data(contentsOf: corruptURL)) == garbage, "the damaged file is left in place")
    let quarantined = (try? FileManager.default.contentsOfDirectory(atPath: testDir.path))?
        .filter { $0.hasPrefix("corrupt.corrupt-") && $0.hasSuffix(".json") } ?? []
    check(quarantined.count == 1, "exactly one quarantine copy exists: \(quarantined)")
    // A save attempt with the read failure set must not touch the damaged original.
    store.save(synchronous: true)
    check((try? Data(contentsOf: corruptURL)) == garbage, "save() skips over an unreadable file")
    // And a partially salvageable file keeps its good days while still quarantining.
    let partialURL = testDir.appendingPathComponent("partial.json")
    try! Data("{\"\(HistoryStore.dayKey.string(from: clock))\":{\"tokens\":120,\"spend\":0.4},\"bad\":3}".utf8).write(to: partialURL)
    let salvaged = HistoryStore(fileURL: partialURL)
    check(salvaged.lastReadError != nil, "partial salvage still reports the failure")
    check(salvaged.days[HistoryStore.dayKey.string(from: clock)]?.tokens == 120, "salvage keeps the parseable day")
    let salvagedCopies = (try? FileManager.default.contentsOfDirectory(atPath: testDir.path))?
        .filter { $0.hasPrefix("partial.corrupt-") && $0.hasSuffix(".json") } ?? []
    check(salvagedCopies.count == 1, "salvage quarantines the damaged file: \(salvagedCopies)")
}
print("PASS: unreadable history quarantined and preserved; saves hold off until a good read")

// Built-in dashboard: direct-provider retail estimator — deterministic blended
// uncached rates ($ per 1M tokens), floored at the actual proxy spend.
do {
    near(DashboardServer.estimateDirectPrice(model: "claude-opus-4-1", tokens: 1_000_000, actualSpend: 0), 30.0, "opus retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "claude-sonnet-4-5", tokens: 2_000_000, actualSpend: 0), 12.0, "sonnet retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "claude-haiku-4", tokens: 1_000_000, actualSpend: 0), 1.5, "haiku retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gpt-5", tokens: 1_000_000, actualSpend: 0), 10.0, "gpt-5 retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o-mini", tokens: 1_000_000, actualSpend: 0), 0.30, "gpt-4o-mini retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o", tokens: 1_000_000, actualSpend: 0), 5.0, "gpt-4o retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "o1", tokens: 1_000_000, actualSpend: 0), 15.0, "o1 retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "o3", tokens: 1_000_000, actualSpend: 0), 15.0, "o3 retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gemini-2.5-pro", tokens: 1_000_000, actualSpend: 0), 3.5, "gemini pro retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gemini-2.5-flash", tokens: 1_000_000, actualSpend: 0), 0.30, "gemini flash retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-hydrogen-tiered-high", tokens: 1_000_000, actualSpend: 0), 2.0, "gemini-4-hydrogen retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-hydrogen", tokens: 1_000_000, actualSpend: 0), 2.0, "gemini-4-hydrogen bare name retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-neon", tokens: 1_000_000, actualSpend: 0), 1.5, "gemini-4-neon retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "glm-4.6", tokens: 1_000_000, actualSpend: 0), 2.5, "glm retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "x-ai/grok-4", tokens: 1_000_000, actualSpend: 0), 3.0, "grok retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4.1-mini", tokens: 1_000_000, actualSpend: 0), 4.0, "gpt-4.1 retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "o4-mini", tokens: 1_000_000, actualSpend: 0), 8.0, "o4 retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "qwen/qwen3-max", tokens: 1_000_000, actualSpend: 0), 1.0, "qwen retail $/1M (estimate)")
    near(DashboardServer.estimateDirectPrice(model: "deepseek-chat", tokens: 1_000_000, actualSpend: 0), 0.80, "deepseek retail $/1M")
    near(DashboardServer.estimateDirectPrice(model: "totally-custom-model", tokens: 1_000_000, actualSpend: 0), 3.0, "blended fallback $/1M")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o-mini", tokens: 1_000, actualSpend: 2.0), 2.0, "actual spend floors the estimate")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o-mini", tokens: 1_000, actualSpend: -0.5), 0.3 * 0.001, "non-positive spend never inflates the estimate")
}
print("PASS: dashboard direct-provider estimator — deterministic rates, spend-floored")

// Built-in dashboard snapshot: valid JSON with live / ranges / apps / models / daily
// rollups, and the legacy estimated field (grokTokens) stays out of every surface.
do {
    let day = HistoryStore.dayKey.string(from: Date())
    let url = testDir.appendingPathComponent("dash.json")
    let record = "{\"tokens\":2400000,\"completion\":600000,\"spend\":6.0,\"requests\":40,\"grokTokens\":9000000," +
        "\"bySource\":{\"Cursor\":{\"t\":1800000,\"s\":4.5},\"terminal\":{\"t\":600000,\"s\":1.5}}," +
        "\"models\":[[\"claude-sonnet-4\",5.0,2000000],[\"gpt-5\",1.0,400000]]}"
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "dash.json") { app in
        let json = app.dashboardStatsJSON()
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            fputs("FAIL: dashboard stats JSON is invalid\n", stderr)
            exit(1)
        }
        check(obj["live"] != nil, "dashboard stats exposes live")
        check(obj["liveApps"] != nil, "dashboard stats exposes liveApps")
        check(obj["ranges"] != nil, "dashboard stats exposes ranges")
        guard let ranges = obj["ranges"] as? [String: Any],
              let week = ranges["1 Week"] as? [String: Any] else {
            fputs("FAIL: dashboard stats missing the 1 Week range\n", stderr)
            exit(1)
        }
        for key in ["tokens", "completion", "spend", "requests", "directListPrice", "savings", "savingsPct", "apps", "models", "daily"] {
            check(week[key] != nil, "1 Week range exposes \(key)")
        }
        near(week["tokens"] as? Double ?? -1, 2_400_000, "1 Week tokens exclude estimates")
        near(week["spend"] as? Double ?? -1, 6.0, "1 Week actual spend")
        near(week["directListPrice"] as? Double ?? -1, 16.0, "direct list price from retail rates")
        near(week["savings"] as? Double ?? -1, 10.0, "savings = direct - attributed")
        near(week["savingsPct"] as? Double ?? -1, 62.5, "savings percentage")
        near(week["coveragePct"] as? Double ?? -1, 100.0, "attribution coverage (fully attributed day)")
        guard let apps = week["apps"] as? [[String: Any]], apps.count == 2,
              let cursor = apps.first(where: { ($0["name"] as? String) == "Cursor" }) else {
            fputs("FAIL: dashboard stats missing the per-app breakdown\n", stderr)
            exit(1)
        }
        near(cursor["tokens"] as? Double ?? -1, 1_800_000, "per-app tokens")
        near(cursor["spend"] as? Double ?? -1, 4.5, "per-app spend")
        near(cursor["sharePct"] as? Double ?? -1, 75.0, "per-app share")
        guard let models = week["models"] as? [[String: Any]], models.count == 2,
              let sonnet = models.first(where: { ($0["name"] as? String)?.contains("sonnet") == true }) else {
            fputs("FAIL: dashboard stats missing the per-model breakdown\n", stderr)
            exit(1)
        }
        near(sonnet["directEstimate"] as? Double ?? -1, 12.0, "per-model direct estimate")
        near(sonnet["savings"] as? Double ?? -1, 7.0, "per-model savings")
        guard let daily = week["daily"] as? [[String: Any]], daily.count == 7 else {
            fputs("FAIL: dashboard stats daily series incomplete\n", stderr)
            exit(1)
        }
        near(daily.last?["tokens"] as? Double ?? -1, 2_400_000, "daily series ends on the current day")
        check(!json.contains("grokTokens"), "dashboard snapshot never leaks the legacy estimate")
    }
}
print("PASS: dashboard snapshot — valid JSON with live/ranges/apps/models/daily, no legacy estimate")
'''


def main():
    source = Path(__file__).resolve().parents[1] / "main.swift"
    declarations, marker, _ = source.read_text().partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate the production declarations from the app launcher")
    if any(symbol in declarations for symbol in ("NetworkActivitySource", "nettop", "bytes_in", "bytes_out")):
        raise RuntimeError("App network sampling must not be part of the app")
    # Append in the same source file to fixture private ingestion paths without adding
    # production API or relying on a second implementation of the display logic.
    with TemporaryDirectory(prefix="tokenburn-headline-") as directory:
        test = Path(directory) / "main.swift"
        binary = Path(directory) / "headline-check"
        test.write_text(declarations + "\n" + FIXTURE)
        subprocess.run(["swiftc", "-swift-version", "5", "-o", str(binary), str(test)], check=True, timeout=60)
        subprocess.run([str(binary), directory, "--once"], check=True, timeout=15)


if __name__ == "__main__":
    main()
