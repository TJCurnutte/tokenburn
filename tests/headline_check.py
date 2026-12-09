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
    // Live rows may live in a submenu (Details) since the menu condensing; search
    // depth-first instead of pinning tests to item positions.
    func find(_ items: [NSMenuItem]) -> NSMenuItem? {
        for i in items {
            if i.representedObject as? String == tag { return i }
            if let sub = i.submenu, let hit = find(sub.items) { return hit }
        }
        return nil
    }
    guard let item = find(app.menu.items) else {
        fputs("FAIL: missing menu row \(tag)\n", stderr)
        exit(1)
    }
    return item
}

/// Top-level items plus every submenu item, depth-first (menu structure guard + the
/// network-symbol sweep must see inside Details).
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
withApp { app in
    app.litellm.replay([row("cache", output: 13_020, prompt: 1_966_980, cached: 1_966_980)], at: clock)
    let rates = tick(app)
    near(rates.output, 217, "logged output")
    near(app.peak, 217, "output-only peak")
    check(app.item.button?.title.hasSuffix("217 tok/s") == true, "headline must show 217")
    app.rebuild(rates: rates)
    // Styling contract (docs/hero.svg): muted labels, orange burn value, green system
    // values, amber bolt on the status item. Text content is pinned by the checks
    // above; only colors/weights may vary with styling.
    let burnRuns = fgRuns(menuRow(app, "live.burn").attributedTitle)
    check(burnRuns.contains { (text, color) in color == NSColor.systemOrange && text.contains("217 tok/s") },
          "burn value run is systemOrange")
    check(burnRuns.contains { (text, color) in color == NSColor.secondaryLabelColor && text.contains("uncached") },
          "burn note run is muted")
    check(menuRow(app, "live.burn").attributedTitle?.string == menuRow(app, "live.burn").title,
          "burn title and attributed title agree")
    check(fgRuns(menuRow(app, "live.system").attributedTitle)
        .contains { (text, color) in color == NSColor.systemGreen && text.contains("CPU") },
          "system value run is systemGreen")
    check((menuRow(app, "live.output").attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        as? NSColor) == NSColor.secondaryLabelColor, "row labels are secondaryLabelColor")
    check(fgRuns(menuRow(app, "live.five").attributedTitle)
        .contains { (text, color) in color == NSColor.labelColor && text.contains("peak 217") },
          "5m peak value stays ink")
    check(fgRuns(menuRow(app, "live.five").attributedTitle)
        .contains { (text, color) in color == NSColor.secondaryLabelColor && text.contains("(just now)") },
          "5m ago note is muted")
    check((menuRow(app, "live.five").attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        as? NSColor) == NSColor.secondaryLabelColor, "5m label is muted")
    check((menuRow(app, "status.proxy").attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        as? NSColor) == NSColor.secondaryLabelColor, "status row is muted")
    check(fgRuns(app.item.button?.attributedTitle)
        .contains { (text, color) in color == NSColor.systemOrange && text.hasPrefix("\u{26A1}\u{FE0E}") },
          "status bolt run is systemOrange")
    check(app.item.button?.attributedTitle.string == app.item.button?.title,
          "status title and attributed title agree")
    check(app.item.button?.layer != nil, "status pill layer exists")
    check(menuRow(app, "live.output").title.contains("217 tok/s  generated"), "menu output")
    check(menuRow(app, "live.burn").title.contains("217 tok/s  uncached"), "cache must not inflate burn")
    check(menuRow(app, "live.all").title.contains("33k tok/s"), "cache stays in All")
    check(menuRow(app, "live.five").title.contains("43 tok/s  ·  peak 217 (just now)"), "merged 5m/peak row")
    check(menuRow(app, "live.system").title.hasPrefix("  System    RAM "), "system row prefix")
    check(menuRow(app, "live.system").title.contains(" GB · CPU "), "system row shape")
    check(menuRow(app, "live.clients").title.contains("clients: fixture 217"), "top-clients row")
    check(app.menu.items.first { $0.title == "Details" } != nil, "Details submenu present")
    check(app.menu.items.count == 20, "condensed top-level menu (17 items + 3 separators, no history data)")
    let details = app.menu.items.first { $0.title == "Details" }?.submenu
    check(details?.items.contains { $0.title.hasPrefix("Platforms ·") } == true, "Details carries platforms")
    check(details?.items.contains { $0.title == "chart range:" } == true, "Details carries range picker")
    check(details?.items.contains { $0.representedObject as? String == "live.all" } == true, "Details carries All row")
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
    check(menuRow(app, "live.header").title == "Live · last 120s · logs lagging 75s", "live heading age")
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
    let output = menuRow(app, "live.output")
    let waiting = tick(app, at: stale, uptime: 11)
    check(app.item.button?.title == "waiting" && app.headlineEMA == 0, "stale window clears headline")
    check(!waiting.window.hasRecentLogs && waiting.summary.contains("waiting"), "no stale summary rate")
    check(output === menuRow(app, "live.output") && !output.title.contains("tok/s"), "stale output unavailable in open menu")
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
    let aItem = menuRow(app, "plat.row." + a), bItem = menuRow(app, "plat.row." + b)
    let model = menuRow(app, "model.row.beta")
    let layout = itemIdentityPath(app.menu.items)
    let titleAtOpen = aItem.title
    app.litellm.replay([row("b-more", output: 1_200, spend: 0.2, source: b, model: "beta")], at: clock)
    tick(app, uptime: 11)
    check(itemIdentityPath(app.menu.items) == layout, "open menu structure must not change on rank flip")
    check(aItem.title == titleAtOpen, "the original A platform did not change")
    check(bItem.title.split(separator: " ").suffix(3).allSatisfy { $0 == "21" }, "full B identity updated")
    check(model.title.contains("$12.60/hr") && model.title.hasSuffix("2.0"), "model rate updates from same sample")
    check(model.attributedTitle?.string == model.title, "AppKit visual and accessibility titles agree")
    let later = clock.addingTimeInterval(90)
    app.litellm.replay([row("c", end: later, duration: 1, output: 60, source: "third")], at: later)
    tick(app, at: later, uptime: 101)
    check(aItem.title.split(separator: " ").suffix(3).allSatisfy { $0 == "0" }, "departed source clears in place")
    check(model.title.contains("$0.00/hr"), "departed model clears in place")
    let stale = later.addingTimeInterval(600)
    app.litellm.replay([], at: stale)
    tick(app, at: stale, uptime: 701)
    check(!model.title.contains("/hr") && bItem.title.hasSuffix("—"), "no old model/source rates in expired window")
}
print("PASS: open menu keeps full source/model identities on reorder, disappearance and expiry")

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
    check(menuRow(app, "hist.header").title.contains("850 tok"), "menu history excludes estimates")
    check(menuRow(app, "hist.header").title.hasPrefix("History ("), "condensed history headline")
    check(app.menu.items.count == 21, "history adds the sparkline row to the condensed menu")
    check(menuRow(app, "hist.chart").attributedTitle?.string.contains("█") == true
            || menuRow(app, "hist.chart").title.contains("█"), "sparkline survives the condensing")
    let csv = app.history.csvDocument()
    check(csv.components(separatedBy: "\r\n").dropFirst(2).prefix(2) ==
            ["date,tokens,completion,spend,requests", "\(day),850.0,100.0,1.250000,2"], "CSV reports only measured usage")
    app.history.save()
    check((try? Data(contentsOf: legacyURL)) == legacy, "diagnostic must not rewrite valid history")
}
print("PASS: legacy estimates stay on disk but do not appear in history totals, chart or CSV")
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
