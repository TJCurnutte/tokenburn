#!/usr/bin/env python3
"""Exercise the real AppKit headline and popover without polling the proxy."""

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
    defer { NSStatusBar.system.removeStatusItem(app.item) }
    verify(app)
}

@discardableResult
func tick(_ app: AppDelegate, at now: Date = clock, uptime: Double = 10) -> AppDelegate.LiveRates {
    app.refresh(window: app.windowSpan(now: now), uptime: uptime)
}

func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

/// Open the popover and hand back its content view controller. Headless-safe: the
/// content is built and fed even without a status-bar window to anchor the popover to.
func openPopover(_ app: AppDelegate, _ rates: AppDelegate.LiveRates) -> PopoverViewController {
    app.openPopover(rates)
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content
}

func statusStrip(_ app: AppDelegate) -> StatusStripView {
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content.statusStrip
}

func summaryCard(_ app: AppDelegate) -> SummaryCardView {
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content.summaryCard
}

func modelsCard(_ app: AppDelegate) -> ModelsCardView {
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content.modelsCard
}

func openAppsStrip(_ app: AppDelegate) -> OpenAppsView {
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content.openApps
}

func periodBar(_ app: AppDelegate) -> SegmentedPeriodBar {
    guard let content = app.popoverContent else { fail("popover content missing") }
    return content.periodBar
}

/// (text, foregroundColor) runs of an attributed string — empty when nil/blank. Used to
/// pin the pill styling contract (mock parity) without touching pinned text content.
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
    // Popover: brand + live rate pill header, summary card, models card, status strip,
    // and wired controls. The pill above is untouched by the v2.0 redesign.
    check(app.applicationShouldTerminateAfterLastWindowClosed(NSApp) == false,
          "closing last window (Prefs/Dashboard) must not terminate app")
    check(TBTheme.stored == .litellmLight, "default theme is LiteLLM Light")
    check(fgRuns(app.item.button?.attributedTitle)
        .contains { (text, color) in color == NSColor.systemBlue && text.hasPrefix("\u{26A1}\u{FE0E}") },
          "status bolt run is systemBlue for default LiteLLM Light theme")
    check(app.item.button?.attributedTitle.string == app.item.button?.title,
          "status title and attributed title agree")
    check(app.item.button?.layer != nil, "status pill layer exists")
    // Cache accounting invariants, pinned at the data surface.
    near(rates.totals.all.tokens / rates.window.span, 33_000, "cache stays in All totals")
    near(rates.totals.all.fresh / rates.window.span, 217, "cache must not inflate burn")
    near(rates.five.completion / 300, 43.4, "five-minute average from the same anchor")
    check(rates.totals.groups["fixture"] != nil, "per-source totals survive the condensing")
    let content = openPopover(app, rates)
    check(content.brandLabel.stringValue == "TokenBurn", "popover brand label")
    let bar = periodBar(app)
    check(bar.buttons.count == 4, "four period segments")
    check(bar.buttons.map { $0.title } == ["1D", "1W", "1M", "1Y"], "period segments 1D/1W/1M/1Y")
    check(bar.buttons.allSatisfy { $0.onPress != nil }, "period segments wired")
    let summary = summaryCard(app)
    check(summary.micro.stringValue == "Tokens burned · 1 week", "micro label carries the period")
    check(summary.hero.stringValue == "0 tok", "empty history reads 0 tok")
    check(summary.hero.textColor == (TB.isLiteLLM ? TB.ink : TB.amber), "hero value uses active theme ink/amber")
    check(summary.chart.chartModel.proxy.isEmpty && summary.chart.chartModel.local.isEmpty,
          "empty history renders no chart bars")
    check(modelsCard(app).rows.isEmpty && modelsCard(app).isHidden, "empty period renders no model rows")
    let status = statusStrip(app)
    check(status.label.stringValue.hasSuffix("LiteLLM · polled 0s ago"), "status text carries the poll age")
    let proxyHost = URLComponents(string: Config.baseURL)?.host ?? "localhost"
    check(!status.label.stringValue.contains(proxyHost), "hostname stays out of the status text")
    check(status.toolTip?.contains(Config.baseURL) == true, "full base URL lives in the status tooltip")
    // Controls: primary bar + secondary utility grid, all wired with real button roles.
    for (b, ax) in [(content.dashboardButton!, "Open Dashboard…"), (content.refreshButton!, "Refresh Now"),
                    (content.copyButton!, "Copy Summary"), (content.prefsButton!, "Preferences…"),
                    (content.moreButton!, "More actions")] {
        check(b.onPress != nil, "control \(ax) wired")
        check(b.accessibilityLabel() == ax, "control \(ax) has the right accessibility label")
        check(b.accessibilityRole() == .button, "control \(ax) is a VoiceOver button")
    }
    check(content.dashboardButton.title == "Expand Dashboard",
          "primary Open Dashboard pill")
    check(content.refreshButton.symbolName == "arrow.clockwise", "Refresh is an icon on the status line")
    check(content.copyButton.symbolName == "doc.on.doc" && content.prefsButton.symbolName == "gearshape"
          && content.moreButton.symbolName == "ellipsis", "Copy / Prefs / More are icon buttons")
    let moreTitles = content.makeMoreMenu().items.map { $0.title }
    check(moreTitles.contains("Check for Updates…"), "more menu includes Check for Updates…")
    check(moreTitles == ["Check for Updates…", "Export CSV…", "", "Quit TokenBurn"], "More menu holds Check for Updates…, Export CSV…, and Quit (\(moreTitles))")
    // Flashes acknowledge in place, without closing the popover.
    content.flashRefreshing()
    check(content.refreshButton.symbolName == "hourglass", "refresh flashes in place")
    content.flashCopied()
    check(content.copyButton.symbolName == "checkmark", "copy flashes in place")
    check(rates.summary.contains("217 tok/s out · 217 tok/s burn"), "copy uses the raw window")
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
        color == NSColor.systemBlue && text.hasPrefix("\u{26A1}\u{FE0E}")
    }, "dual pill keeps the blue bolt run")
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
        color == NSColor.systemBlue && text.hasPrefix("\u{26A1}\u{FE0E}")
    }, "hot tier keeps the blue bolt run")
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
    _ = openPopover(app, rates)
    check(statusStrip(app).label.stringValue.hasSuffix("LiteLLM · polled 0s ago"), "poll age is not log age")
    check(rates.summary.hasPrefix("TokenBurn: 100 tok/s out"), "copy shares stretched window")
    for (age, span) in [(0.0, 60.0), (15, 60), (15.5, 60.5), (254.5, 299.5), (255, 300), (599.5, 300)] {
        let window = app.windowSpan(now: end.addingTimeInterval(age))
        check(window.end == end && window.hasRecentLogs, "completion retained at age \(age)")
        near(window.span, span, "window at age \(age)")
    }
    let stale = end.addingTimeInterval(600)
    app.litellm.replay([], at: stale)
    app.popoverOpen = true
    let waiting = tick(app, at: stale, uptime: 11)
    check(app.item.button?.title.hasSuffix("idle") == true && app.headlineEMA == 0, "stale window clears headline to idle once connected")
    check(!waiting.window.hasRecentLogs && waiting.summary.contains("waiting"), "no stale summary rate")
    check(statusStrip(app).label.stringValue.hasSuffix("polled 0s ago"), "HTTP works with an expired log window")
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
    _ = openPopover(app, waking)
    app.popoverOpen = true
    let reconnected = clock.addingTimeInterval(31)
    app.litellm.replay([], at: reconnected)
    tick(app, at: reconnected, uptime: 41)
    check(app.item.button?.title.hasSuffix("idle") == true, "end of grace transitions to idle once reconnected without reviving pre-wake rates")
    check(statusStrip(app).label.stringValue.hasSuffix("polled 0s ago"), "open status transitions from waking")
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
    let rates = tick(app)
    let content = openPopover(app, rates)
    app.popoverOpen = true
    let before = summaryCard(app).hero.stringValue
    let layout = content.structureIDs()
    app.litellm.replay([row("b-more", output: 1_200, spend: 0.2, source: b, model: "beta")], at: clock)
    let rates2 = tick(app, uptime: 11)
    check(app.popoverContent!.structureIDs() == layout, "open popover structure must not change on rank flip")
    check(summaryCard(app).hero.stringValue == before, "live-window churn never rewrites the summary block")
    check(rates2.totals.groups[b]!.fresh > rates2.totals.groups[a]!.fresh, "per-source totals flip with the new data")
    let later = clock.addingTimeInterval(90)
    app.litellm.replay([row("c", end: later, duration: 1, output: 60, source: "third")], at: later)
    let churned = tick(app, at: later, uptime: 101)
    check(churned.totals.groups.keys.contains("third") && churned.totals.groups2.keys.contains("fixture"),
          "new sources/models aggregate in place")
    check(app.popoverContent!.structureIDs() == layout, "open popover structure must not change on source churn")
    let stale = later.addingTimeInterval(600)
    app.litellm.replay([], at: stale)
    let expired = tick(app, at: stale, uptime: 701)
    check(!expired.window.hasRecentLogs && expired.totals.all.fresh == 0, "expired window zeroes live totals")
    check(app.popoverContent!.structureIDs() == layout, "open popover structure must not change on expiry")
}
print("PASS: open popover structure stays frozen across reorder, churn and expiry")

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
    do {
        let content = openPopover(app, tick(app))
        app.popoverOpen = true
        let summary: SummaryCardView = content.summaryCard
        check(summary.hero.stringValue == "850 tok", "summary hero excludes estimates")
        check(!summary.hero.stringValue.contains("1.98B"), "grok estimate stays out of the summary")
        // Right-aligned compact metrics: period spend + requests (no attributed app
        // exists in this legacy file, so the "top:" detail segment is absent).
        let metricText = summary.metricLabels.filter { !$0.isHidden }.map { $0.stringValue }.joined(separator: " | ")
        check(metricText.contains("$1.25 burned") && metricText.contains("2 reqs"),
              "metrics show period spend and requests")
        check(!summary.detailLabel.stringValue.contains("top:"), "detail row omits the top app when none is attributed")
        // In-place stability on an open popover: live per-source attribution (credit)
        // never touches the day aggregate, so the hero must stay put; structure stays
        // frozen (the aggregate only moves via the server daily-refresh path).
        let before = summary.hero.stringValue
        let layout = content.structureIDs()
        app.history.credit(Req(start: Date(), end: Date().addingTimeInterval(1), genStart: Date(),
                               prompt: 0, completion: 4_150, cached: 0, spend: 0.1,
                               source: "fixture", model: "m"), 4_150, 0.1)
        tick(app, uptime: 11)
        check(content.structureIDs() == layout, "open popover structure must not change on history credit")
        check(summary.hero.stringValue == before && summary.hero.stringValue.contains("850 tok"),
              "per-source credit never inflates the summary aggregate")
    }
    let csv = app.history.csvDocument()
    check(csv.components(separatedBy: "\r\n").dropFirst(2).prefix(2) ==
            ["date,tokens,completion,spend,requests", "\(day),850.0,100.0,1.250000,2"], "CSV reports only measured usage")
    app.history.save()
    check((try? Data(contentsOf: legacyURL)) == legacy, "diagnostic must not rewrite valid history")
}
print("PASS: legacy estimates stay on disk but do not appear in history totals, summary or CSV")

// Cycle contract: the popover's segmented period bar selects the period on click and
// persists each choice on the shared "historyRange" key; the popover stays open and the
// programmatic cycle still advances day → week → month → year → back.
UserDefaults.standard.set("1 Day", forKey: "historyRange")
withApp { app in
    check(app.summarySpan == .day, "stored 1 Day seeds the summary period")
    let rates = tick(app)
    let content = openPopover(app, rates)
    app.popoverOpen = true
    // The programmatic cycle advances day → week → month → year → back to day.
    for raw in ["1 Week", "1 Month", "1 Year", "1 Day"] {
        app.cycleSummarySpan()
        check(UserDefaults.standard.string(forKey: "historyRange") == raw, "cycle persists \(raw)")
        check(content.summaryCard.micro.stringValue == "Tokens burned · \(raw.lowercased())",
              "summary follows \(raw) after the cycle")
    }
    // Segment clicks select the period, persist it, and keep the popover open.
    for (i, raw) in [(0, "1 Day"), (1, "1 Week"), (2, "1 Month"), (3, "1 Year")] {
        content.periodBar.buttons[i].onPress?()
        check(UserDefaults.standard.string(forKey: "historyRange") == raw, "segment click persists \(raw)")
        check(app.summarySpan == HistoryStore.Span(rawValue: raw)!, "summarySpan follows \(raw)")
        check(app.popoverOpen, "period click keeps the popover open")
        check(content.summaryCard.micro.stringValue == "Tokens burned · \(raw.lowercased())",
              "summary follows \(raw) after the click")
    }
    UserDefaults.standard.set("1 Week", forKey: "historyRange")
}
print("PASS: popover period contract — segments select and persist, cycle still works")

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
        let content = openPopover(app, tick(app))
        app.popoverOpen = true
        let view: ModelsCardView = content.modelsCard
        check(!view.isHidden, "models card visible with data")
        check(view.headerLabel.stringValue == (TB.isLiteLLM ? "Model" : "TOP MODELS"), "muted top-models header")
        check(view.columnLabel.stringValue == "TOKENS · SPEND", "tokens · spend column header")
        check(view.rows.count == 5, "popover card renders five compact model rows")
        check(view.rows[0].nameLabel.stringValue == "claude-opus-4-1", "first model row shows the short name")
        check(view.rows[0].tokenLabel.stringValue == "5.0k", "first model row shows tokens")
        check(view.rows[0].spendLabel.stringValue == "$3.00", "first model row shows spend")
        check(view.rows[2].nameLabel.stringValue == "claude-sonnet-tie-hi" && view.rows[2].spendLabel.stringValue == "$9.00",
              "tie row keeps the spend segment")
        check(zip(view.rows, view.rows.dropFirst()).allSatisfy { $0.fillFraction >= $1.fillFraction },
              "model fill bars stay proportional (tokens-descending)")
        check(view.rows[0].fillFraction == 1.0, "top model's fill spans the row")
        check(!view.rows.contains { $0.nameLabel.stringValue.contains("gpt-4o-mini") || $0.nameLabel.stringValue.contains("o3") },
              "popover card drops models past the cap")
        // In-place updates: cycling periods re-feeds the same card and row views.
        let layout = content.structureIDs()
        app.cycleSummarySpan()
        check(content.structureIDs() == layout, "cycling periods never mutates the open popover structure")
        check(content.modelsCard === view, "the models card is updated in place across cycles")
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
    // Cache-aware direct API estimates (default: 5% output, 85% prompt-cache hit)
    let opusEst = DashboardServer.estimateDirectPrice(model: "claude-opus-4-1", tokens: 1_000_000, actualSpend: 0)
    let sonnetEst = DashboardServer.estimateDirectPrice(model: "claude-sonnet-4-5", tokens: 1_000_000, actualSpend: 0)
    let glmFlashEst = DashboardServer.estimateDirectPrice(model: "GLM-5.3-Flash", tokens: 1_000_000, actualSpend: 0)
    check(opusEst > sonnetEst && sonnetEst > glmFlashEst && glmFlashEst > 0, "cache-aware tier ordering opus > sonnet > glm-flash > 0")
    check(opusEst < 10.0 && glmFlashEst < 0.20, "cache-aware rates stay well below uncached retail")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-hydrogen-tiered-high", tokens: 1_000_000, actualSpend: 0), 0.63, "gemini-4-hydrogen retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-hydrogen", tokens: 1_000_000, actualSpend: 0), 0.63, "gemini-4-hydrogen bare name retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "gemini-4-neon", tokens: 1_000_000, actualSpend: 0), 0.1512, "gemini-4-neon retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "glm-4.6", tokens: 1_000_000, actualSpend: 0), 0.2924, "glm retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "x-ai/grok-4", tokens: 1_000_000, actualSpend: 0), 1.08875, "grok retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4.1-mini", tokens: 1_000_000, actualSpend: 0), 1.08875, "gpt-4.1 retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "o4-mini", tokens: 1_000_000, actualSpend: 0), 0.60285, "o4 retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "qwen/qwen3-max", tokens: 1_000_000, actualSpend: 0), 0.1816, "qwen retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "deepseek-chat", tokens: 1_000_000, actualSpend: 0), 0.15, "deepseek retail $/1M (cache-aware)")
    near(DashboardServer.estimateDirectPrice(model: "totally-custom-model", tokens: 1_000_000, actualSpend: 0), 0.0, "unmapped model is not priced with arbitrary fallback")
    near(DashboardServer.estimateDirectPrice(model: "codex", tokens: 1_000_000, actualSpend: 0), 0.0, "unsupported local counter 'codex' is not priced")
    near(DashboardServer.estimateDirectPrice(model: "claude", tokens: 1_000_000, actualSpend: 0), 0.0, "generic local counter 'claude' is not priced")
    near(DashboardServer.estimateDirectPrice(model: "ollama/qwen2.5", tokens: 1_000_000, actualSpend: 0), 0.0, "local ollama runtime model is not priced at cloud rates")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o-mini", tokens: 1_000, actualSpend: 2.0), 0.083675 * 0.001, "retail floor removed — actual spend does not floor direct estimate")
    near(DashboardServer.estimateDirectPrice(model: "gpt-4o-mini", tokens: 1_000, actualSpend: -0.5), 0.083675 * 0.001, "non-positive spend never inflates the estimate")
    // Configurable model rates override unmapped models and built-in rules
    let customRates: [String: DashboardServer.ModelRate] = [
        "totally-custom-model": DashboardServer.ModelRate(inputPerMillion: 4.0, cacheReadPerMillion: 0.4, outputPerMillion: 16.0),
        "claude-sonnet-4-5": DashboardServer.ModelRate(inputPerMillion: 2.0, cacheReadPerMillion: 0.2, outputPerMillion: 10.0),
    ]
    let customEst = DashboardServer.estimateDirectPrice(model: "totally-custom-model", tokens: 1_000_000, actualSpend: 0, outputRatio: 0.10, cacheHit: 0.50, customRates: customRates)
    // 0.90 * (0.5*4.0 + 0.5*0.4) + 0.10 * 16.0 = 0.90 * 2.2 + 1.6 = 3.58
    near(customEst, 3.58, "configurable rate prices custom model accurately")
    let overrideMatch = DashboardServer.resolveModelRate(model: "claude-sonnet-4-5", customRates: customRates)
    check(overrideMatch?.source == .configured && overrideMatch?.rate.inputPerMillion == 2.0, "configured rate overrides built-in rule")
}
print("PASS: dashboard direct-provider estimator — unfloored, configurable rates, unsupported local counters excluded")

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
        near(week["directListPrice"] as? Double ?? -1, 9.73375, "direct list price from cache-aware rates")
        near(week["savings"] as? Double ?? -1, 3.73375, "savings = direct - attributed")
        near(week["savingsPct"] as? Double ?? -1, 3.73375 / 9.73375 * 100, "savings percentage")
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
        near(sonnet["directEstimate"] as? Double ?? -1, 8.5575, "per-model direct estimate")
        near(sonnet["savings"] as? Double ?? -1, 3.5575, "per-model savings")
        guard let daily = week["daily"] as? [[String: Any]], daily.count == 7 else {
            fputs("FAIL: dashboard stats daily series incomplete\n", stderr)
            exit(1)
        }
        near(daily.last?["tokens"] as? Double ?? -1, 2_400_000, "daily series ends on the current day")
        check(!json.contains("grokTokens"), "dashboard snapshot never leaks the legacy estimate")
        // Savings detail endpoint exposes coveredSpend, unpricedSpend, coveragePct, and pricingAssumptions
        let detailText = app.dashboardDetailJSON(kind: "savings", name: "1 Week")
        if let detailObj = (try? JSONSerialization.jsonObject(with: Data(detailText.utf8))) as? [String: Any] {
            near(detailObj["coveredSpend"] as? Double ?? -1, 6.0, "savings detail exposes coveredSpend")
            near(detailObj["unpricedSpend"] as? Double ?? -1, 0.0, "savings detail exposes unpricedSpend")
            near(detailObj["coveragePct"] as? Double ?? -1, 100.0, "savings detail exposes coveragePct")
            check(detailObj["pricingAssumptions"] != nil, "savings detail discloses pricingAssumptions")
        } else {
            fail("savings detail JSON invalid")
        }
    }
}
print("PASS: dashboard snapshot — valid JSON with live/ranges/apps/models/daily, no legacy estimate")

// Pricing math invariants: signed premiums (no retail floor / no 99.9% clamp),
// same covered spend for direct estimate & savings, unsupported local counters excluded,
// measured mix from in-memory requests, configurable rates, and 1 Day UTC hourly with residual.
do {
    let day = HistoryStore.dayKey.string(from: Date())

    // 1. Signed proxy premium (actualSpend > directEstimate => negative savings & negative savingsPct)
    //    plus partial coverage (unmapped model + unattributed spend excluded from coveredSpend).
    let premURL = testDir.appendingPathComponent("pricing_premium.json")
    // total spend = 10.0; sonnet spend = 6.0 (covered), custom-unmapped spend = 2.0 (unpriced), unattributed spend = 2.0
    // localTokens = 1_500_000: 500k on codex (unsupported local counter) + 1M unattributed local tokens
    let premRecord = "{\"tokens\":1000000,\"localTokens\":1500000,\"completion\":50000,\"spend\":10.0,\"requests\":10," +
        "\"models\":[[\"claude-sonnet-4\",6.0,500000],[\"totally-custom-model\",2.0,500000],[\"codex\",0.0,500000]]}"
    try Data("{\"\(day)\":\(premRecord)}".utf8).write(to: premURL)
    withApp(history: "pricing_premium.json") { app in
        let rng = app.dashboardRangeStats(.week)
        // sonnet: 500k tok, outRatio=50k/1M=0.05, avgTokPerReq=100k>=20k => cacheHit=0.85
        // blended = 0.95*(0.15*3.0 + 0.85*0.30) + 0.05*15.0 = 0.95*0.705 + 0.75 = 1.41975 $/1M
        // direct = 0.5 * 1.41975 = 0.709875
        let expectedDirect = 0.709875
        near(rng["directListPrice"] as? Double ?? -1, expectedDirect, "directListPrice covers only priced proxy-billed models")
        near(rng["coveredSpend"] as? Double ?? -1, 6.0, "coveredSpend matches exact priced proxy-billed spend")
        near(rng["unpricedSpend"] as? Double ?? -1, 4.0, "unpricedSpend = unmapped ($2) + unattributed ($2)")
        near(rng["coveragePct"] as? Double ?? -1, 60.0, "coveragePct = coveredSpend / spend * 100")
        near(rng["savings"] as? Double ?? 0, expectedDirect - 6.0, "signed premium yields negative savings")
        check((rng["savings"] as? Double ?? 0) < 0, "savings is negative when actual spend exceeds direct estimate")
        near(rng["savingsPct"] as? Double ?? 0, (expectedDirect - 6.0) / expectedDirect * 100, "signed negative savingsPct")
        // Unsupported local counter 'codex' and unattributed localTokens are NOT priced
        near(rng["allDirectEstimate"] as? Double ?? -1, expectedDirect, "allDirectEstimate excludes unsupported local counters and unattributed tokens")
        near(rng["unpricedLocalTokens"] as? Double ?? -1, 1_500_000, "unpricedLocalTokens accounts for all unpriced local tokens")
        guard let assumptions = rng["pricingAssumptions"] as? [String: Any] else { fail("missing pricingAssumptions") }
        check(assumptions["retailFloorApplied"] as? Bool == false, "assumptions disclose no retail floor")
        check(assumptions["savingsPctClamped"] as? Bool == false, "assumptions disclose no 99.9 clamp")
        check(assumptions["excludesUnsupportedLocal"] as? Bool == true, "assumptions disclose unsupported local exclusion")
        check(assumptions["excludesUnattributedTokens"] as? Bool == true, "assumptions disclose unattributed exclusion")
        check(assumptions["pricedModelsCount"] as? Int == 1 && assumptions["unpricedModelsCount"] as? Int == 2, "assumptions report priced vs unpriced model counts")

        // Configuring a rate for totally-custom-model lifts it into coveredSpend & pricedModelsCount
        DashboardServer.customModelRates = [
            "totally-custom-model": DashboardServer.ModelRate(inputPerMillion: 4.0, cacheReadPerMillion: 0.4, outputPerMillion: 16.0)
        ]
        defer { DashboardServer.customModelRates = nil }
        let rngCfg = app.dashboardRangeStats(.week)
        near(rngCfg["coveredSpend"] as? Double ?? -1, 8.0, "configured custom model rate brings its $2 spend into coveredSpend")
        near(rngCfg["coveragePct"] as? Double ?? -1, 80.0, "coveragePct rises to 80% once custom model is configured")
        let cfgAssumptions = rngCfg["pricingAssumptions"] as? [String: Any]
        check(cfgAssumptions?["configuredRatesCount"] as? Int == 1, "assumptions disclose configuredRatesCount")
    }

    // 2. No 99.9% clamp on high savingsPct (e.g. direct = ~$14.1975, spend = $0.001 => ~99.993%)
    let highURL = testDir.appendingPathComponent("pricing_highpct.json")
    let highRecord = "{\"tokens\":10000000,\"completion\":500000,\"spend\":0.001,\"requests\":100," +
        "\"models\":[[\"claude-sonnet-4\",0.001,10000000]]}"
    try Data("{\"\(day)\":\(highRecord)}".utf8).write(to: highURL)
    withApp(history: "pricing_highpct.json") { app in
        let rng = app.dashboardRangeStats(.week)
        let pct = rng["savingsPct"] as? Double ?? 0
        check(pct > 99.95 && pct < 100.0, "savingsPct above 99.9% is no longer clamped (\(pct))")
    }

    // 3. Measured mix from in-memory requests overrides heuristic defaults, and supported local model
    //    contributes to allDirectEstimate without distorting proxy-billed savings.
    let mixURL = testDir.appendingPathComponent("pricing_mix.json")
    let mixRecord = "{\"tokens\":1000000,\"localTokens\":1000000,\"completion\":50000,\"spend\":1.0,\"requests\":100," +
        "\"models\":[[\"claude-sonnet-4\",1.0,1000000],[\"gemini-4-hydrogen\",0.0,1000000]]}"
    try Data("{\"\(day)\":\(mixRecord)}".utf8).write(to: mixURL)
    withApp(history: "pricing_mix.json") { app in
        // Replay a request today with 50% output (500k prompt, 500k completion, 0 cached)
        let now = Date()
        app.litellm.replay([row("mix-1", end: now.addingTimeInterval(-10), duration: 10,
                                output: 500_000, prompt: 500_000, cached: 0, spend: 1.0,
                                source: "Factory", model: "claude-sonnet-4")], at: now)
        let rng = app.dashboardRangeStats(.day, now: now)
        guard let models = rng["models"] as? [[String: Any]],
              let sonnet = models.first(where: { ($0["name"] as? String) == "claude-sonnet-4" }),
              let hydro = models.first(where: { ($0["name"] as? String) == "gemini-4-hydrogen" }) else {
            fail("missing expected models in measured mix test")
        }
        check(sonnet["mixSource"] as? String == "measured", "sonnet uses measured request mix")
        near(sonnet["outputRatio"] as? Double ?? -1, 0.5, "measured outputRatio = 0.5")
        near(sonnet["cacheHit"] as? Double ?? -1, 0.0, "measured cacheHit = 0.0")
        // 0.5 * 3.0 + 0.5 * 15.0 = 9.0 $/1M for 1M tokens = $9.00
        near(sonnet["directEstimate"] as? Double ?? -1, 9.0, "measured mix computes exact $9.00 direct estimate")
        near(rng["directListPrice"] as? Double ?? -1, 9.0, "directListPrice excludes $0 local gemini-4-hydrogen")
        near(rng["coveredSpend"] as? Double ?? -1, 1.0, "coveredSpend = $1.00")
        near(rng["savings"] as? Double ?? -1, 8.0, "savings = $8.00")
        check((hydro["directEstimate"] as? Double ?? 0) > 0 && hydro["includedInSavings"] as? Bool == false,
              "supported local model priced for allDirectEstimate but excluded from proxy savings")
        check((rng["allDirectEstimate"] as? Double ?? 0) > 9.0, "allDirectEstimate includes supported local model")
        near(rng["unpricedLocalTokens"] as? Double ?? -1, 0.0, "all local tokens were priced on supported model")
    }

    // 4. 1 Day UTC today: daily contract preserved (1 UTC day, dayCount == 1), 24 UTC hourly buckets,
    //    explicit unallocated residual when persisted history exceeds in-memory reqs (never fake hourly spend).
    var utcCal = Calendar(identifier: .gregorian)
    utcCal.timeZone = TimeZone(identifier: "UTC")!
    let fixedNow = utcCal.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 15, minute: 30))!
    let fixedTodayStart = utcCal.startOfDay(for: fixedNow)
    let fixedDayKey = HistoryStore.dayKey.string(from: fixedNow)
    let hourlyURL = testDir.appendingPathComponent("pricing_hourly.json")
    // Persisted UTC today has 1,000,000 proxy tokens, 200,000 local tokens, $5.00 spend, 10 requests.
    let hourlyRecord = "{\"tokens\":1000000,\"localTokens\":200000,\"completion\":100000,\"spend\":5.0,\"requests\":10}"
    try Data("{\"\(fixedDayKey)\":\(hourlyRecord)}".utf8).write(to: hourlyURL)
    withApp(history: "pricing_hourly.json") { app in
        // In-memory requests only cover 2 requests in UTC hour 14 ($1.25, 300k proxy tokens) and 1 yesterday UTC (must be excluded).
        let h14 = fixedTodayStart.addingTimeInterval(14 * 3600 + 600)
        let yesterday = fixedTodayStart.addingTimeInterval(-3600)
        app.litellm.replay([
            row("h14-a", end: h14, duration: 10, output: 50_000, prompt: 150_000, spend: 0.75, model: "claude-sonnet-4"),
            row("h14-b", end: h14.addingTimeInterval(30), duration: 10, output: 20_000, prompt: 80_000, spend: 0.50, model: "claude-sonnet-4"),
            row("yday", end: yesterday, duration: 10, output: 99_000, prompt: 100_000, spend: 9.99, model: "claude-sonnet-4"),
        ], at: fixedNow)
        let rng = app.dashboardRangeStats(.day, now: fixedNow)
        guard let daily = rng["daily"] as? [[String: Any]] else { fail("1 Day missing daily") }
        check(daily.count == 1 && (rng["dayCount"] as? Int) == 1, "1 Day preserves daily contract (1 UTC day, dayCount == 1)")
        check(daily[0]["date"] as? String == fixedDayKey, "daily[0] is UTC today")
        guard let hourly = rng["hourly"] as? [[String: Any]], hourly.count == 24 else { fail("1 Day missing 24 UTC hourly buckets") }
        check(hourly[0]["date"] as? String == "00:00" && hourly[23]["date"] as? String == "23:00", "hourly spans 00:00..23:00 UTC")
        near(hourly[14]["proxyTokens"] as? Double ?? -1, 300_000, "UTC hour 14 holds observed proxy tokens")
        near(hourly[14]["spend"] as? Double ?? -1, 1.25, "UTC hour 14 holds observed spend")
        near(hourly[14]["requests"] as? Double ?? -1, 2.0, "UTC hour 14 holds observed request count")
        let totalHourlySpend = hourly.reduce(0.0) { $0 + ($1["spend"] as? Double ?? 0) }
        near(totalHourlySpend, 1.25, "hourly buckets never fake/prorate persisted spend or include yesterday UTC")
        guard let unalloc = rng["hourlyUnallocated"] as? [String: Any] else { fail("1 Day missing hourlyUnallocated") }
        near(unalloc["spend"] as? Double ?? -1, 3.75, "hourlyUnallocated spend = $5.00 - $1.25 = $3.75")
        near(unalloc["allocatedSpend"] as? Double ?? -1, 1.25, "hourlyUnallocated reports allocatedSpend")
        near(unalloc["proxyTokens"] as? Double ?? -1, 700_000, "hourlyUnallocated proxyTokens = 700k")
        near(unalloc["localTokens"] as? Double ?? -1, 200_000, "hourlyUnallocated localTokens = 200k")
        near(unalloc["tokens"] as? Double ?? -1, 900_000, "hourlyUnallocated total tokens = 900k")
        near(unalloc["requests"] as? Double ?? -1, 8.0, "hourlyUnallocated requests = 8")
        check(unalloc["timezone"] as? String == "UTC" && unalloc["day"] as? String == fixedDayKey, "hourlyUnallocated discloses UTC day")
    }
}
print("PASS: pricing math (signed premiums, coverage, measured mix, configurable rates) & 1 Day UTC hourly with residual")
// v1.10: AntigravitySource model resolution — verified enums seed the resolver and a
// gen_metadata row with an empty model id (f1.f19) falls back to the normalized
// display label (f1.f21).
do {
    check(AntigravitySource.normalizeModelLabel("Gemini 4 Hydrogen (High)") == "gemini-4-hydrogen", "normalize high")
    check(AntigravitySource.normalizeModelLabel("Gemini 4 Neon (Low)") == "gemini-4-neon", "normalize low")
    check(AntigravitySource.normalizeModelLabel("Gemini 3.5 Flash Lite") == "gemini-3.5-flash-lite", "normalize keeps version dots")
    check(AntigravitySource.normalizeModelLabel("Claude Sonnet 5.5 (Low)") == "claude-sonnet-5-5-low", "normalize dashes claude versions")
    check(AntigravitySource.normalizeModelLabel("Gemini 4 Carbon (Medium)") == "gemini-4-carbon", "normalize medium")
    check(AntigravitySource.normalizeModelLabel("gemini-4-carbon") == "gemini-4-carbon", "normalize is idempotent")
    let source = AntigravitySource()
    check(source.enumModels[1534] == "gemini-4-neon", "seeded enum 1534")
    check(source.enumModels[1198] == "gemini-3.5-flash-lite", "seeded enum 1198")
    check(source.enumModels[1403] == "claude-sonnet-5-5-low", "seeded enum 1403")
    check(source.enumModels[1437] == "gemini-4-carbon" && source.enumModels[1438] == "gemini-4-carbon", "seeded enums 1437/1438")
    check(source.enumModels[1526] == "gemini-4-hydrogen" && source.enumModels[1527] == "gemini-4-hydrogen", "seeded enums 1526/1527")
    check(source.enumModels[1530] == "gemini-4-hydrogen-tiered-high" && source.enumModels[1531] == "gemini-4-hydrogen-tiered-xhigh", "seeded tiered enums")
    func emit(_ v: UInt64, into out: inout [UInt8]) {
        var x = v
        while true {
            var b = UInt8(x & 0x7F)
            x >>= 7
            if x != 0 { b |= 0x80 }
            out.append(b)
            if x == 0 { break }
        }
    }
    func pbVarint(_ field: Int, _ value: UInt64) -> Data {
        var out: [UInt8] = []
        emit(UInt64(field) << 3, into: &out)
        emit(value, into: &out)
        return Data(out)
    }
    func pbLen(_ field: Int, _ bytes: [UInt8]) -> Data {
        var out: [UInt8] = []
        emit(UInt64(field) << 3 | 2, into: &out)
        emit(UInt64(bytes.count), into: &out)
        out.append(contentsOf: bytes)
        return Data(out)
    }
    func genMeta(enumValue: UInt64?, id: String?, label: String?) -> Data {
        var f1: [UInt8] = []
        if let enumValue { f1.append(contentsOf: pbVarint(3, enumValue)) }
        if let id { f1.append(contentsOf: pbLen(19, Array(id.utf8))) }
        if let label { f1.append(contentsOf: pbLen(21, Array(label.utf8))) }
        return pbLen(1, f1)
    }
    check(AntigravitySource.genModelName(genMeta(enumValue: 1526, id: "gemini-4-hydrogen", label: nil)) == "gemini-4-hydrogen", "gen_metadata model id wins")
    check(AntigravitySource.genModelName(genMeta(enumValue: 1526, id: nil, label: "Gemini 4 Hydrogen (High)")) == "gemini-4-hydrogen", "field 21 display label falls back normalized")
    check(AntigravitySource.genModelName(genMeta(enumValue: 1467, id: nil, label: "Claude Sonnet 5.5 (Low)")) == "claude-sonnet-5-5-low", "claude display label normalized")
    let info = AntigravitySource.genModelInfo(genMeta(enumValue: 1534, id: nil, label: "Gemini 4 Neon (Low)"))
    check(info.modelEnum == 1534, "gen_metadata enum surfaces")
    check(info.name == "gemini-4-neon", "gen_metadata name surfaces alongside enum")
}
print("PASS: Antigravity model resolution — seed enums, id/label fallback normalization")

// v1.10: local credits fold the model into DayRec.models exactly once; accrueModels
// no longer re-folds local sources (every local stream credits at ingest through
// creditLocalNow); save() caps persisted models at 64 ranked tokens-first.
do {
    let url = testDir.appendingPathComponent("foldmodel.json")
    let day = HistoryStore.dayKey.string(from: clock)
    let store = HistoryStore(fileURL: url)
    store.creditLocal(Req(start: clock, end: clock.addingTimeInterval(2), genStart: clock.addingTimeInterval(1),
                          prompt: 100, completion: 400, cached: 0, spend: 0,
                          source: AntigravitySource.sourceName, model: "gemini-4-hydrogen"), 500)
    check(store.days[day]?.models.first?.name == "gemini-4-hydrogen", "creditLocal folds the model")
    check(store.days[day]?.models.first?.tokens == 500, "model tokens folded once")
    check(store.days[day]?.models.first?.spend == 0, "local model spend stays 0")
    // With an empty proxy cache the fold window runs but adds nothing: local usage is
    // never folded again by accrueModels.
    store.accrueModels(from: LiteLLMSource(), now: clock.addingTimeInterval(20), allowOnce: true)
    check(store.days[day]?.models.count == 1, "accrueModels leaves local models alone")
    // Persist cap: >64 models keep the top 64 ranked by (tokens, spend) descending, so
    // a high-token zero-spend local model survives alongside paid proxy rows.
    var models: [DayRec.ModelRec] = []
    for i in 0..<70 {
        models.append(DayRec.ModelRec(name: "m\(i)", spend: Double(i % 7), tokens: Double(2000 - i)))
    }
    let capped = HistoryStore.cappedModels(models)
    check(capped.count == 64, "on-disk model cap is 64")
    check(capped.first?.name == "m0" && capped.first?.spend == 0 && capped.first?.tokens == 2000, "tokens-first ranking keeps zero-spend locals")
    check(!capped.contains { $0.name == "m69" }, "lowest-token model dropped past the cap")
    check(zip(capped, capped.dropFirst()).allSatisfy { ($0.tokens, $0.spend) >= ($1.tokens, $1.spend) }, "persisted models sorted tokens-first")
    check(HistoryStore.cappedModels(Array(repeatElement(DayRec.ModelRec(name: "x", spend: 0, tokens: 1), count: 64))).count == 64, "cap is inclusive at 64")
}
print("PASS: model retention — creditLocal folds models once; save() caps at 64 tokens-first")

// v1.10: sourceLines gains a limit — the dashboard pulls every attributed app, the
// menu keeps the compact top-5.
do {
    let day = HistoryStore.dayKey.string(from: Date())
    var by: [String] = []
    for i in 0..<7 { by.append("\"app\(6 - i)\":{\"t\":100,\"s\":0.1}") }
    let record = "{\"\(day)\":{\"tokens\":700,\"bySource\":{\(by.joined(separator: ","))}}}"
    let url = testDir.appendingPathComponent("manyapps.json")
    try! Data(record.utf8).write(to: url)
    withApp(history: "manyapps.json") { app in
        let all = app.history.sourceLines(.all, limit: Int.max)
        check(all.count == 7, "dashboard sourceLines keep every attributed app")
        check(Set(all.map { $0.name }) == Set((0...6).map { "app\($0)" }), "all attributed names present")
        let five = app.history.sourceLines(.all)
        check(five.count == 5, "menu sourceLines keep the compact top-5")
        check(zip(five, five.dropFirst()).allSatisfy { $0.tokens >= $1.tokens }, "top-5 sorted by tokens")
    }
}
print("PASS: sourceLines limit — dashboard keeps every app, menu keeps the top-5")

// v1.10: topModels(.all) spans every stored day (incl. future-dated buckets) and the
// dashboard snapshot exposes "All Time", openApps, and the local/proxy token split.
do {
    let todayKey = HistoryStore.dayKey.string(from: Date())
    guard let today = HistoryStore.dayKey.date(from: todayKey) else {
        fputs("FAIL: cannot parse today key\n", stderr)
        exit(1)
    }
    let futureKey = HistoryStore.dayKey.string(from: today.addingTimeInterval(2 * 86400))
    let obj = "{\"\(todayKey)\":{\"tokens\":5000,\"models\":[[\"alpha\",1.0,3000],[\"gamma\",2.0,1000]]}," +
        "\"\(futureKey)\":{\"tokens\":2000,\"models\":[[\"beta\",0.5,2000],[\"alpha\",2.0,1000]]}}"
    let url = testDir.appendingPathComponent("allmodels.json")
    try! Data(obj.utf8).write(to: url)
    withApp(history: "allmodels.json") { app in
        let top = app.history.topModels(.all)
        check(top.count == 3, "topModels(.all) covers every stored day")
        check(top.first?.name == "alpha" && top.first?.tokens == 4000, "all-time fold sums across days")
        check(top.map { $0.tokens } == [4000, 2000, 1000], "all-time ranking by tokens descending")
        guard let stats = (try? JSONSerialization.jsonObject(with: Data(app.dashboardStatsJSON().utf8))) as? [String: Any],
              let ranges = stats["ranges"] as? [String: Any],
              let allTime = ranges["All Time"] as? [String: Any] else {
            fputs("FAIL: dashboard stats missing the All Time range\n", stderr)
            exit(1)
        }
        check(allTime["localTokens"] != nil && allTime["proxyTokens"] != nil, "range exposes local/proxy split")
        near(allTime["tokens"] as? Double ?? -1, 7000, "All Time tokens include local tokens")
        guard let openApps = stats["openApps"] as? [[String: Any]] else {
            fputs("FAIL: dashboard stats missing openApps\n", stderr)
            exit(1)
        }
        check(openApps.contains { ($0["name"] as? String) == "Antigravity" }, "Antigravity app row present")
        check(openApps.contains { ($0["name"] as? String) == "Factory" }, "Factory app row present")
        for row in openApps {
            check(row["running"] != nil && row["streaming"] != nil && row["tokPerSec"] != nil
                && row["todayTokens"] != nil && row["todaySpend"] != nil && row["trackingMode"] != nil,
                  "openApps row carries every field")
        }
        check(openApps.contains { ($0["trackingMode"] as? String) == "cloud-only" }, "cloud-only mode reported")
    }
}
print("PASS: All Time rollup — topModels(.all), ranges, openApps, local/proxy split")

// v1.10: LocalAgentsSource — Factory session deltas credit exactly once, custom models
// routed at the proxy host are skipped (zero double-counting), and the watermark
// persists so a relaunch never re-credits.
do {
    let home = testDir.appendingPathComponent("factory-home", isDirectory: true)
    let settingsDir = home.appendingPathComponent(".factory", isDirectory: true)
    let sessionsDir = settingsDir.appendingPathComponent("sessions", isDirectory: true)
    try! FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    let settings: [String: Any] = ["customModels": [
        ["id": "custom:GLM-5.3-0", "model": "glm-5.3", "baseUrl": Config.baseURL + "/v1"],
        ["id": "custom:Grok-4.7-9", "model": "grok-4.7", "baseUrl": "http://api.x.ai/v1"],
        ["id": "custom:Gemini-4-Hydrogen-11", "model": "gemini-4-hydrogen", "baseUrl": "https://generativelanguage.googleapis.com"]
    ]]
    let settingsURL = settingsDir.appendingPathComponent("settings.json")
    try! JSONSerialization.data(withJSONObject: settings).write(to: settingsURL)
    func sessionDict(grok: (Int, Int), hydrogen: (Int, Int)) -> [String: Any] {
        ["tokenUsage": ["byModel": [
            "custom:GLM-5.3-0": ["inputTokens": 500, "outputTokens": 100, "thinkingTokens": 20, "cacheReadTokens": 40, "cacheCreationTokens": 10],
            "custom:Grok-4.7-9": ["inputTokens": grok.0, "outputTokens": grok.1, "thinkingTokens": 0, "cacheReadTokens": 0, "cacheCreationTokens": 0],
            "custom:Gemini-4-Hydrogen-11": ["inputTokens": hydrogen.0, "outputTokens": hydrogen.1, "thinkingTokens": 0, "cacheReadTokens": 0, "cacheCreationTokens": 0]
        ]]]
    }
    let sessionURL = sessionsDir.appendingPathComponent("s1").appendingPathComponent("sessionA.settings.json")
    try! FileManager.default.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! JSONSerialization.data(withJSONObject: sessionDict(grok: (300, 50), hydrogen: (1000, 200))).write(to: sessionURL)
    let wmURL = testDir.appendingPathComponent("local-agents-seen.json")
    try? FileManager.default.removeItem(at: wmURL)
    func makeSource() -> LocalAgentsSource {
        LocalAgentsSource(factorySettingsPath: settingsURL.path, factorySessionsDir: sessionsDir.path,
                          codexDBPath: "/nonexistent/state_5.sqlite",
                          claudeSettingsPath: "/nonexistent/settings.json",
                          claudeProjectsDir: "/nonexistent/projects",
                          watermarkURL: wmURL, allowPersist: true)
    }
    func pumpMain() {
        // Repeated short run-loop passes: a single pass can exit early (status items
        // keep AppKit observers in .default mode) without servicing every pending
        // main-queue block.
        for _ in 0..<24 {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
    let src = makeSource()
    src.scanNow()
    pumpMain()
    check(src.stepCount == 2, "proxy-routed custom model skipped, direct models credited")
    let grok = src.reqs.first { $0.model == "grok-4.7" }
    near(grok?.prompt ?? -1, 300, "grok prompt delta")
    near(grok?.completion ?? -1, 50, "grok completion delta")
    check(grok?.source == LocalAgentsSource.factorySourceName, "Factory (Direct) source label")
    let hydrogen = src.reqs.first { $0.model == "gemini-4-hydrogen" }
    near(hydrogen?.prompt ?? -1, 1000, "hydrogen prompt delta")
    near(hydrogen?.completion ?? -1, 200, "hydrogen completion delta")
    check(!src.reqs.contains { $0.model == "glm-5.3" }, "LiteLLM-routed custom model never credited")
    for r in src.reqs {
        check(r.end.timeIntervalSince(r.start) == 1, "one-second credit window")
    }
    src.scanNow()
    pumpMain()
    check(src.stepCount == 2, "second scan of the same file does not re-credit")
    // Persisted watermark: a fresh source (relaunch) must not re-credit either.
    let relaunched = makeSource()
    relaunched.scanNow()
    pumpMain()
    check(relaunched.reqs.isEmpty && relaunched.stepCount == 0, "persisted watermark prevents relaunch double-counting")
    // Growth credits exactly the delta.
    try! JSONSerialization.data(withJSONObject: sessionDict(grok: (450, 90), hydrogen: (1000, 200))).write(to: sessionURL)
    let grown = makeSource()
    _ = (try? FileManager.default.attributesOfItem(atPath: sessionURL.path)) ?? [:]
    grown.scanNow()
    pumpMain()
    _ = (try? FileManager.default.attributesOfItem(atPath: sessionURL.path)) ?? [:]
    check(grown.stepCount == 1, "only the grown model emits")
    let delta = grown.reqs.first
    near(delta?.prompt ?? -1, 150, "prompt delta = 450 - 300")
    near(delta?.completion ?? -1, 40, "completion delta = 90 - 50")
    check(delta?.model == "grok-4.7", "delta attributed to the grown model")
}
print("PASS: local agents — Factory deltas credit once and survive relaunch")

// v1.10: DashboardServer — Darwin-socket HTTP smoke: /, /api/stats, /api/export.csv
// (BOM + CSV), 404, and a FIN-after-request response.
do {
    let server = DashboardServer(statsProvider: { done in done("{\"ok\":true}") },
                                 csvProvider: { done in
        done("\u{FEFF}date,tokens,completion,spend,requests\r\n2026-11-23,850.0,100.0,1.250000,2\r\n")
    })
    server.start()
    var bound: URL?
    let bindDeadline = Date().addingTimeInterval(5)
    while bound == nil && Date() < bindDeadline {
        bound = server.url
        if bound == nil { Thread.sleep(forTimeInterval: 0.05) }
    }
    guard let base = bound else {
        fputs("FAIL: dashboard server did not bind a port\n", stderr)
        exit(1)
    }
    let port = UInt16(base.port ?? 0)
    func rawGet(_ path: String, fin: Bool, host: String = "127.0.0.1") -> (Int, [String: String], String) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (0, [:], "") }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return (0, [:], "") }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let request = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n"
        let bytes = [UInt8](request.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBufferPointer { buf -> Int in
                send(fd, buf.baseAddress! + sent, bytes.count - sent, 0)
            }
            guard n > 0 else { return (0, [:], "") }
            sent += n
        }
        if fin { shutdown(fd, SHUT_WR) }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                recv(fd, buf.baseAddress!, buf.count, 0)
            }
            if n > 0 { received.append(contentsOf: chunk[0..<n]) } else { break }
        }
        let text = String(decoding: received, as: UTF8.self)
        var status = 0
        var headers: [String: String] = [:]
        var body = ""
        if let headEnd = text.range(of: "\r\n\r\n") {
            body = String(text[headEnd.upperBound...])
            var lines = text[..<headEnd.lowerBound].components(separatedBy: "\r\n")
            let statusLine = lines.removeFirst()
            status = Int(statusLine.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? 0
            for line in lines {
                if let colon = line.firstIndex(of: ":") {
                    let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                    let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
        }
        return (status, headers, body)
    }
    let (s0, _, b0) = rawGet("/", fin: false)
    check(s0 == 200, "GET / returns 200")
    check(b0.contains("TokenBurn"), "GET / serves the dashboard page")
    check(b0.contains("openapps"), "dashboard renders the open-apps row")
    check(b0.contains("export.csv"), "Export CSV button points at /api/export.csv")
    let (s1, h1, b1) = rawGet("/api/stats", fin: false)
    check(s1 == 200, "GET /api/stats returns 200")
    check(b1 == "{\"ok\":true}", "GET /api/stats serves the provider body")
    check(h1["content-type"] == "application/json; charset=utf-8", "stats content type")
    check(h1["cache-control"] == "no-store", "stats response is no-store")
    let (s2, h2, b2) = rawGet("/api/export.csv", fin: false)
    check(s2 == 200, "GET /api/export.csv returns 200")
    check(h2["content-type"] == "text/csv; charset=utf-8", "csv content type")
    check((h2["content-disposition"] ?? "").contains("TokenBurn-history.csv"), "csv attachment disposition")
    check(b2.hasPrefix("\u{FEFF}date,tokens"), "csv body starts with the BOM and the header row")
    let (s3, _, _) = rawGet("/definitely-not-here", fin: false)
    check(s3 == 404, "unknown path 404s")
    let (s4, h4, b4) = rawGet("/api/stats", fin: true, host: "localhost:\(port)")
    check(s4 == 200 && b4 == "{\"ok\":true}", "FIN after request with localhost:port Host still receives the response")
    check(h4["x-content-type-options"] == "nosniff", "dashboard emits X-Content-Type-Options: nosniff")
    check(h4["x-frame-options"] == "DENY", "dashboard emits X-Frame-Options: DENY")
    check((h4["content-security-policy"] ?? "").contains("frame-ancestors 'none'"), "dashboard emits CSP frame-ancestors 'none'")
    let (sBad, _, _) = rawGet("/api/stats", fin: false, host: "attacker.example")
    check(sBad == 403, "DNS-rebinding Host header rejected with 403")
    let (sBadPort, _, _) = rawGet("/api/stats", fin: false, host: "evil.com:\(port)")
    check(sBadPort == 403, "non-loopback Host with port rejected with 403")
    // v2.5.1: CSRF & Sec-Fetch-Site protection on /api/mode and /api/stats
    func rawReq(_ method: String, _ path: String, extraHeaders: [String] = []) -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 0 }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return 0 }
        let hdrs = (["Host: 127.0.0.1"] + extraHeaders).joined(separator: "\r\n")
        let req = "\(method) \(path) HTTP/1.1\r\n\(hdrs)\r\n\r\n"
        _ = req.withCString { send(fd, $0, strlen($0), 0) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return 0 }
        let txt = String(decoding: buf[0..<n], as: UTF8.self)
        let first = txt.components(separatedBy: "\r\n").first ?? ""
        return Int(first.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? 0
    }
    check(rawReq("GET", "/api/mode?set=browser") == 403, "GET /api/mode CSRF rejected with 403")
    check(rawReq("POST", "/api/mode?set=browser") == 403, "POST /api/mode without CSRF token rejected with 403")
    check(rawReq("GET", "/api/stats", extraHeaders: ["Sec-Fetch-Site: cross-site"]) == 403, "cross-site Sec-Fetch-Site rejected with 403")
    if let r = b0.range(of: "var CSRF = '") {
        let after = b0[r.upperBound...]
        if let q = after.firstIndex(of: "'") {
            let tok = String(after[..<q])
            check(tok.count == 32, "embedded 128-bit hex CSRF token")
            check(rawReq("POST", "/api/mode?set=island", extraHeaders: ["X-TokenBurn-Token: \(tok)"]) == 200,
                  "POST /api/mode with valid X-TokenBurn-Token succeeds")
        }
    }
    server.stop()
}
print("PASS: dashboard server HTTP smoke — routes, CSV headers, 404, FIN-after-request")

// v2.0: the popover's CoreGraphics chart consumes the same bucket arrays HistoryStore.Chart
// produces — a real proxy/local split, never the legacy grokTokens estimate.
do {
    let day = HistoryStore.dayKey.string(from: Date())
    let url = testDir.appendingPathComponent("popchart.json")
    let record = "{\"tokens\":1200000,\"localTokens\":300000,\"spend\":1.5,\"requests\":6,\"grokTokens\":99000000}"
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "popchart.json") { app in
        let rates = tick(app)
        let content = openPopover(app, rates)
        let chart = app.history.chart(app.summarySpan)
        let model = content.summaryCard.chart.chartModel
        check(model.proxy == chart.proxyBuckets, "spark chart proxies match HistoryStore.Chart")
        check(model.local == chart.localBuckets, "spark chart locals match HistoryStore.Chart")
        check(model.peakIdx == chart.peakIdx, "spark chart peak index matches HistoryStore.Chart")
        check(model.proxy.reduce(0, +) + model.local.reduce(0, +) == 1_500_000,
              "buckets hold proxy+local only — the legacy estimate is excluded")
        check(!chart.bars.isEmpty, "the 1s/--once bars string is still produced")
        content.summaryCard.chart.display()   // CoreGraphics draw must not trap
    }
}
print("PASS: popover spark chart receives real proxy/local buckets and excludes the legacy estimate")

// v2.0: the models card collapses to zero height with zero dead space when a period has
// no models, and regrows when the period changes back — the popover reflows in place.
do {
    let day = HistoryStore.dayKey.string(from: HistoryStore.dayKey.date(from: HistoryStore.dayKey.string(from: Date()))!.addingTimeInterval(-40 * 86400))
    let url = testDir.appendingPathComponent("oldmodels.json")
    let record = "{\"tokens\":90000,\"spend\":0.4,\"models\":[[\"anthropic/claude-opus-4-1\",0.4,50000],[\"openai/gpt-5\",0.0,40000]]}"
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "oldmodels.json") { app in
        let rates = tick(app)
        let content = openPopover(app, rates)
        app.setSummarySpan(.year)
        check(modelsCard(app).rows.count == 2, "1 Year shows the old-day models")
        check(!modelsCard(app).isHidden, "models card visible with data")
        let tall = content.preferredContentSize.height
        app.setSummarySpan(.week)
        check(modelsCard(app).rows.isEmpty && modelsCard(app).isHidden, "1 Week has no models — card hides")
        let short = content.preferredContentSize.height
        check(short < tall, "popover shrinks with the card hidden (no dead space)")
        app.setSummarySpan(.year)
        check(modelsCard(app).rows.count == 2, "1 Year regrows the rows")
        check(content.preferredContentSize.height == tall, "popover regrows to the exact same height")
    }
}
print("PASS: models card collapses and regrows with zero dead space")

// v2.0: the open-apps strip renders open/streaming apps and any live source,
// streaming-first, with colored dots and full details in the tooltip.
withApp { app in
    app.litellm.replay([row("s1", output: 12_000, source: "Factory Droid", model: "m"),
                        row("s2", output: 6_000, source: "terminal", model: "m")], at: clock)
    let rates = tick(app)
    let content = openPopover(app, rates)
    let chips = content.openApps.chips
    check(chips.count >= 2, "streaming sources render as chips (\(chips.count))")
    let droid = chips.first { $0.nameText == "Factory" }
    let term = chips.first { $0.nameText == "terminal" }
    check(droid?.readoutText == "200/s", "streaming chips show a per-second rate")
    check(term?.readoutText == "100/s", "the second live source shows its own rate")
    check(droid?.dotColor == TB.emerald, "streaming chips carry the green dot")
    check(chips.allSatisfy { $0.toolTip != nil && $0.toolTip!.contains("tracking:") },
          "chips carry full details in the tooltip")
    check(openAppsStrip(app).chips.count == chips.count, "strip accessor matches the view")
}
print("PASS: open-apps strip renders open/streaming apps with live readouts")

// v2.0: burn-spike alerts also trigger on the hourly-cost floor, and the notification
// carries the culprit (top source · model) while omitting a zero $/hr segment.
do {
    check(Config.spikeHourlyDollars == 5.0, "hourly floor is $5.00/hr")
    check(SpikeRules.isSpike(burn: 420, fiveBurn: 100, perHour: 8.4, fivePerHour: 1.0), "rate spike still triggers")
    check(SpikeRules.isSpike(burn: 150, fiveBurn: 149, perHour: 0.4, fivePerHour: 6.0),
          "sustained 5-min $/hr triggers below the tok/s floor")
    check(SpikeRules.isSpike(burn: 150, fiveBurn: 149, perHour: 5.0, fivePerHour: 4.0),
          "live $/hr at the floor triggers")
    check(!SpikeRules.isSpike(burn: 150, fiveBurn: 149, perHour: 4.99, fivePerHour: 4.99),
          "below both floors stays quiet")
    check(SpikeRules.isSpike(burn: 300, fiveBurn: 80, perHour: 0, fivePerHour: 0),
          "rate spike above the 3x multiplier still triggers at zero spend")
    check(SpikeRules.bodyText(burn: 420, perHour: 8.4, culprit: "Factory Droid · claude-opus-5-5")
            == "Factory Droid · claude-opus-5-5 — 420 tok/s uncached · ~$8.40/hr", "culprit formats cleanly")
    check(SpikeRules.bodyText(burn: 120, perHour: 0, culprit: nil) == "120 tok/s uncached", "zero $/hr omitted")
    check(SpikeRules.bodyText(burn: 90, perHour: 6.0, culprit: nil) == "90 tok/s uncached · ~$6.00/hr", "money segment appended")
    check(SpikeRules.bodyText(burn: 90, perHour: -0.1, culprit: "  ") == "90 tok/s uncached", "blank culprit dropped, negative $/hr omitted")
}
print("PASS: spike alerts fire on the $/hr floor; culprit formatting and zero-cost omission verified")

// v2.2: /key/info budget bar, T/P formatting, for-LiteLLM badge AX, theme variants & dashboard CSS integrity.
do {
    check(bigFmt(1_250_000_000_000) == "1.25T", "bigFmt formats trillions")
    check(bigFmt(2_500_000_000_000_000) == "2.50P", "bigFmt formats quadrillions")
    check(compactMoney(125_400) == "$125.4k", "compactMoney formats $10k+ cleanly")
    check(compactMoney(1_450_000) == "$1.45M", "compactMoney formats millions cleanly")

    let badge = LiteLLMBadgeView()
    check(badge.accessibilityRole() == .staticText, "LiteLLMBadgeView exposes staticText AX role")
    check(badge.accessibilityLabel() == "Compatible with LiteLLM", "LiteLLMBadgeView exposes compatibility label")

    check(DashboardServer.dashboardHTMLLiteLLM.contains("--emerald:#34d399"), "LiteLLM Dark dashboard preserves --emerald")
    check(!DashboardServer.dashboardHTMLLiteLLM.contains("for LiteLLM"), "LiteLLM Dark dashboard omits 'for LiteLLM' badge")
    check(!DashboardServer.dashboardHTMLLiteLLM.contains("🚅"), "LiteLLM Dark dashboard drops train emoji")
    check(DashboardServer.dashboardHTMLLiteLLMLight.contains("--bg:#f8fafc"), "LiteLLM Light dashboard renders light slate surface")

    let src = LiteLLMSource()
    src.applyKeyInfoJSON([
        "info": [
            "spend": 184.20,
            "max_budget": 500.0,
            "budget_duration": "7d",
            "budget_reset_at": "2027-01-01T00:00:00Z",
            "rpm_limit": 240,
            "tpm_limit": 2_000_000,
            "user_id": "user_abc",
            "key_alias": "dev-key"
        ]
    ])
    check(src.keyInfo?.maxBudget == 500.0 && src.keyInfo?.rpmLimit == 240, "/key/info parses budget and RPM limit")
    check(Config.resolvedUserID == "user_abc", "/key/info caches user_id for Mine scope")

    let strip = BudgetStripView()
    check(strip.isHidden, "BudgetStripView starts hidden")
    strip.configure(budget: src.keyInfo, liveRPM: 24, liveTPM: 142_000)
    check(!strip.isHidden, "BudgetStripView shows when max_budget is present")
    check(strip.leftLabel.stringValue.contains("$184.20 / $500.00"), "BudgetStripView renders spend / max_budget")
    check(strip.rightLabel.stringValue.contains("24/240 RPM"), "BudgetStripView renders live RPM headroom")
    strip.configure(budget: nil, liveRPM: 0, liveTPM: 0)
    check(strip.isHidden, "BudgetStripView collapses when budget is nil")

    let savedTheme = TB.theme
    for t in TBTheme.allCases {
        TB.theme = t
        let vc = PopoverViewController()
        vc.update(PopoverDisplay(rateText: "idle", heroText: "0 tok"))
        check(vc.preferredContentSize.height >= 120, "PopoverViewController builds cleanly in theme \(t.rawValue)")
    }
    TB.theme = savedTheme

    // v2.3: the Open & live strip is one row; chips that do not fit fold into a "+N" chip.
    let strip23 = OpenAppsView()
    let manyApps: [[String: Any]] = (0..<8).map {
        ["name": "App\($0)", "running": true, "todayTokens": Double(1_000_000 * ($0 + 1)), "trackingMode": "proxy"]
    }
    strip23.update(manyApps)
    strip23.prepare(width: 408)
    check(strip23.chips.count == 8, "open-apps strip keeps every chip in its model")
    check(strip23.rowCount == 1, "open-apps strip never wraps to a second row")
    check((strip23.overflowText ?? "").hasPrefix("+"), "overflow chip folds the chips that do not fit")
    strip23.update(Array(manyApps.prefix(2)))
    strip23.prepare(width: 408)
    check(strip23.overflowText == nil && strip23.rowCount == 1, "no +N chip when everything fits")

    // v2.5.1/v2.5.2: AutoUpdater URL allowlist (including GitHub release-assets redirect), baseURL /v1 stripping, loopback proxy endpoint dedup
    check(AutoUpdater.isAllowedDownloadURL(URL(string: "https://tokenburn.neural-forge.io/downloads/TokenBurn.zip")!), "HTTPS official download allowed")
    check(AutoUpdater.isAllowedDownloadURL(URL(string: "https://github.com/TJCurnutte/tokenburn/releases/download/v2.5.2/TokenBurn.zip")!), "GitHub Release download allowed")
    check(AutoUpdater.isAllowedDownloadURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/123/asset.zip")!), "GitHub release-assets 302 redirect host allowed")
    let busted = AutoUpdater.cacheBustedManifestURL(URL(string: "https://github.com/TJCurnutte/tokenburn/releases/latest/download/version.json")!)
    check(busted.query?.contains("t=") == true && AutoUpdater.isAllowedDownloadURL(busted), "cache-busted manifest URL stays allowlisted")
    check(!AutoUpdater.isAllowedDownloadURL(URL(string: "http://tokenburn.neural-forge.io/downloads/TokenBurn.zip")!), "cleartext HTTP download rejected")
    check(!AutoUpdater.isAllowedDownloadURL(URL(string: "https://evil.example.com/TokenBurn.zip")!), "untrusted download host rejected")
    check(Config.validateBaseURL("http://localhost:4000/v1").url == "http://localhost:4000", "validateBaseURL strips /v1")
    check(Config.isSameProxyEndpoint("http://127.0.0.1:4000/v1", as: "http://localhost:4000"), "127.0.0.1:4000 matches localhost:4000")
    check(!Config.isSameProxyEndpoint("http://localhost:11434/v1", as: "http://localhost:4000"), "Ollama :11434 never matches :4000")

    // v2.5.2: Dynamic Island (NotchIslandView + NotchIslandController) full automated verification
    let islandDisplay = PopoverDisplay(
        rateText: "\u{26A1}\u{FE0E} 412 tok/s · $0.11/hr",
        openApps: [
            ["name": "Antigravity", "streaming": true, "running": true, "tokPerSec": 214.0],
            ["name": "Factory", "streaming": true, "running": true, "tokPerSec": 145.0],
            ["name": "Codex", "streaming": false, "running": true, "tokPerSec": 0.0],
        ]
    )
    let islandState = NotchIslandController.state(from: islandDisplay)
    check(islandState.speed == "\u{26A1}\u{FE0E} 412 tok/s", "IslandState parses speed segment")
    check(islandState.cost == "$0.11/hr", "IslandState parses cost segment")
    check(islandState.streaming == true && islandState.apps.count == 3, "IslandState maps active/running apps")
    check(islandState.apps[0].detail == "214 tok/s" && islandState.apps[2].detail == "idle", "IslandState formats streaming vs idle detail")
    // Per-harness $/hr split in NotchIslandController.state(from:)
    var splitDisplay = islandDisplay
    splitDisplay.openApps = [
        ["name": "Factory Droid", "running": true, "streaming": true, "tokPerSec": 145.0, "perHour": 0.42],
        ["name": "Antigravity", "running": true, "streaming": true, "tokPerSec": 53.0, "perHour": 0.0],
        ["name": "Codex", "running": true, "streaming": false, "tokPerSec": 0.0, "perHour": 0.0],
    ]
    let splitState = NotchIslandController.state(from: splitDisplay)
    check(splitState.apps.count == 3, "split state keeps all 3 active apps")
    check(splitState.apps[0].detail == "145 tok/s · $0.42/hr", "per-harness $/hr shown when live spend >= $0.005/hr")
    check(splitState.apps[1].detail == "53 tok/s", "zero-spend harness omits $/hr")
    check(splitState.apps[2].detail == "idle", "non-streaming harness stays idle")

    for appName in ["Antigravity", "Factory", "Codex", "Claude", "Cursor", "Hermes", "Grok Bot", "Gemini"] {
        check(NotchIslandView.resolvedIcon(for: appName) != nil, "Bundled Dynamic Island icon resolves for \(appName)")
    }

    let prevTheme = TB.theme
    for t in TBTheme.allCases {
        TB.theme = t
        let iv = NotchIslandView()
        iv.state = islandState
        let compactSz = NotchIslandView.size(expanded: false, notchWidth: 0, topInset: 0, appCount: 3)
        check(compactSz.width == 488 && compactSz.height == 66, "Compact Dynamic Island size includes glowPad (\(compactSz))")
        iv.frame = NSRect(origin: .zero, size: compactSz)
        let actions = iv.actionRects()
        check(actions.count == 3, "Dynamic Island exposes 3 quick-action hit rects (Dashboard, Popover, Dock)")
        check(!actions[0].intersects(actions[1]) && !actions[1].intersects(actions[2]), "Dynamic Island action hit rects do not overlap")
        check(iv.drawerActionRects().isEmpty, "Compact Dynamic Island hides drawer action rects")
        iv.setHoveredForRender(true)
        iv.display()

        iv.expanded = true
        let expSz = NotchIslandView.size(expanded: true, notchWidth: 0, topInset: 0, appCount: 3)
        check(expSz.height > compactSz.height, "Expanded Dynamic Island grows vertically for active harness rows")
        iv.frame = NSRect(origin: .zero, size: expSz)
        let drawerActions = iv.drawerActionRects()
        check(drawerActions.map(\.id) == ["alerts", "prefs"], "Expanded Dynamic Island exposes Spike Alerts and Prefs drawer buttons")
        check(!drawerActions[0].rect.intersects(drawerActions[1].rect), "Drawer action buttons do not overlap")
        iv.display()
    }
    TB.theme = prevTheme

    // Dynamic Island <-> Menu Bar Pill mode switch & off-screen monitor unplug clamping
    let savedNotch = Config.defaults.bool(forKey: Config.notchKey)
    defer { Config.defaults.set(savedNotch, forKey: Config.notchKey) }
    Config.defaults.set(false, forKey: Config.notchKey)
    withApp { app in
        app.item.isVisible = true
        // Simulate saved coordinates from an unplugged 4K external monitor far off-screen
        Config.defaults.set(4800.0, forKey: "islandPosX")
        Config.defaults.set(2600.0, forKey: "islandPosTopY")
        defer {
            Config.defaults.removeObject(forKey: "islandPosX")
            Config.defaults.removeObject(forKey: "islandPosTopY")
        }
        app.toggleNotchIsland()
        check(app.island.enabled == true, "toggleNotchIsland enables Dynamic Island")
        if NSScreen.screens.first != nil {
            check(app.item.isVisible == false, "Enabling Dynamic Island hides Menu Bar Pill")
            app.island.handleScreenChange()
            if let f = app.island.currentFrame {
                let onConnectedScreen = NSScreen.screens.contains { $0.frame.intersects(f) }
                check(onConnectedScreen, "Dynamic Island clamps off-screen coordinates onto a connected display (\(f))")
            }
        }
        app.toggleNotchIsland()
        check(app.island.enabled == false && app.item.isVisible == true, "Disabling Dynamic Island restores Menu Bar Pill")
    }

    // v2.6.0: StatusStripView clickability across reconnecting / Local-Only Prefs prompt
    let stripTest = StatusStripView()
    var stripClicks = 0
    stripTest.onAttentionClick = { stripClicks += 1 }
    stripTest.update(text: "Reconnecting to localhost…", state: .reconnecting, tooltip: "LiteLLM")
    check(stripTest.toolTip?.contains("Click to open Preferences") == true, "reconnecting strip advertises Preferences click")
    stripTest.update(text: "Local harnesses · Add LiteLLM in Prefs… (⌘,)", state: .healthy, tooltip: "Local")
    check(stripTest.toolTip?.contains("Click to open Preferences") == true, "Local-Only strip advertises Preferences click")
    _ = stripClicks
}
print("PASS: v2.2/v2.3/v2.5.2 — budget bar, Host+CSRF guard, GitHub redirect pinning, Dynamic Island lifecycle & 3-theme rendering verified")
'''


def main():
    import re
    import shutil

    source = Path(__file__).resolve().parents[1] / "main.swift"
    declarations, marker, _ = source.read_text().partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate the production declarations from the app launcher")
    if any(symbol in declarations for symbol in ("NetworkActivitySource", "nettop", "bytes_in", "bytes_out")):
        raise RuntimeError("App network sampling must not be part of the app")
    # The dashboard's inline script must parse cleanly (node --check) when node exists.
    html_start = source.read_text().find("static let dashboardHTML: String = #\"\"\"")
    if html_start >= 0:
        html = source.read_text()[html_start:]
        script_match = re.search(r"<script>\n(.*)\n *</script>", html, re.S)
        if script_match is None:
            raise RuntimeError("dashboardHTML has no inline <script> block")
        node = shutil.which("node")
        if node:
            with TemporaryDirectory(prefix="tokenburn-dashboard-js-") as jsdir:
                js = Path(jsdir) / "inline.js"
                js.write_text(script_match.group(1))
                subprocess.run([node, "--check", str(js)], check=True, timeout=30)
    # Append in the same source file to fixture private ingestion paths without adding
    # production API or relying on a second implementation of the display logic.
    with TemporaryDirectory(prefix="tokenburn-headline-") as directory:
        test = Path(directory) / "main.swift"
        binary = Path(directory) / "headline-check"
        test.write_text(declarations + "\n" + FIXTURE)
        subprocess.run(["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", str(binary), str(test)], check=True, timeout=60)
        subprocess.run([str(binary), directory, "--once"], check=True, timeout=15)


if __name__ == "__main__":
    main()
