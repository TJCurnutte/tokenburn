#!/usr/bin/env python3
"""Offline backend regression tests for TokenBurn unified usage ledger,
proxy spend corrections, conservative cross-source dedup, fail-closed mine scope,
historical reconciliation with explicit residuals, model detail, and gateway isolation."""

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

func near(_ value: Double, _ expected: Double, _ message: String, tolerance: Double = 1e-6) {
    check(abs(value - expected) <= tolerance, "\(message): got \(value), expected \(expected)")
}

func parseJSON(_ s: String) -> [String: Any] {
    guard let obj = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else {
        fputs("FAIL: invalid JSON: \(s.prefix(200))\n", stderr)
        exit(1)
    }
    return obj
}

let testDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let now = Date()
var utcCal = Calendar(identifier: .gregorian)
utcCal.timeZone = TimeZone(identifier: "UTC")!
let todayStart = utcCal.startOfDay(for: now)
let todayKey = HistoryStore.dayKey.string(from: todayStart)
let yesterdayDate = utcCal.date(byAdding: .day, value: -1, to: todayStart)!
let yesterdayKey = HistoryStore.dayKey.string(from: yesterdayDate)
let oldDate = utcCal.date(byAdding: .day, value: -45, to: todayStart)!
let oldKey = HistoryStore.dayKey.string(from: oldDate)

func proxyRow(_ id: String, start: Date, end: Date? = nil,
              prompt: Double = 1000, completion: Double = 500, cached: Double = 200,
              spend: Any? = 0.25, source: String = "Factory Droid", model: String = "claude-sonnet-4",
              user: String? = nil) -> [String: Any] {
    var row: [String: Any] = [
        "request_id": id,
        "startTime": start.timeIntervalSince1970,
        "endTime": (end ?? start.addingTimeInterval(5)).timeIntervalSince1970,
        "model_group": model,
        "prompt_tokens": prompt,
        "completion_tokens": completion,
        "metadata": [
            "user_api_key_alias": source,
            "usage_object": ["prompt_tokens_details": ["cached_tokens": cached]]
        ]
    ]
    if let spend { row["spend"] = spend }
    if let user { row["user"] = user }
    return row
}

// -----------------------------------------------------------------------------
// 1. Durable privacy-safe unified usage ledger with stable IDs & 0600 perms
// -----------------------------------------------------------------------------
do {
    let dbURL = testDir.appendingPathComponent("durable-ledger.sqlite")
    do {
        let ledger = UsageLedger(fileURL: dbURL, allowPersist: true)
        let ev1 = LedgerEvent(
            id: "proxy:primary:req-1", channel: "proxy", gateway: "primary", scopeKey: "all",
            source: "Bearer sk-secret123456 Factory", model: "claude-sonnet-4",
            start: now.addingTimeInterval(-60), end: now.addingTimeInterval(-55), genStart: now.addingTimeInterval(-58),
            prompt: 1000, completion: 500, cached: 300, spend: 0.42, costSource: .billed,
            sourceRequestId: "req-1"
        )
        let ev2 = LedgerEvent(
            id: "antigravity:abcd1234:7", channel: "antigravity", gateway: "local", scopeKey: "all",
            source: "Antigravity", model: "gemini-4-neon",
            start: now.addingTimeInterval(-40), end: now.addingTimeInterval(-35), genStart: now.addingTimeInterval(-40),
            prompt: 2000, completion: 1000, cached: 500, spend: nil, costSource: .local,
            sourceRequestId: nil
        )
        if case .inserted = ledger.upsert(ev1) {} else { check(false, "ev1 should insert") }
        if case .inserted = ledger.upsert(ev2) {} else { check(false, "ev2 should insert") }
        // Idempotent re-upsert with same stable ID -> unchanged
        if case .unchanged = ledger.upsert(ev1) {} else { check(false, "duplicate ev1 should be unchanged") }
        check(ledger.eventCount() == 2, "ledger has exactly 2 events")
    }
    // Reopen from disk to verify durability & privacy sanitization & 0600 perms
    let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    check((perms & 0o777) == 0o600, "ledger sqlite permissions are 0600 (got \(String(perms, radix: 8)))")

    let reopened = UsageLedger(fileURL: dbURL, allowPersist: true)
    check(reopened.eventCount() == 2, "reopened ledger preserves 2 events across restart")
    let loaded1 = reopened.event(byId: "proxy:primary:req-1")
    check(loaded1 != nil, "ev1 loaded by stable ID")
    check(!(loaded1?.source.contains("sk-secret123456") ?? true), "secret redacted in persisted ledger label")
    check(!(loaded1?.source.contains("Bearer") ?? true), "Bearer redacted in persisted ledger label")
    near(loaded1?.spend ?? -1, 0.42, "ev1 billed spend persisted")
    let loaded2 = reopened.event(byId: "antigravity:abcd1234:7")
    check(loaded2?.spend == nil && loaded2?.costSource == .local, "local event persists nil spend and local costSource")
}
print("PASS: 1. Durable privacy-safe unified usage ledger with stable IDs & 0600 perms")

// -----------------------------------------------------------------------------
// 2. Proxy spend corrections (upward, downward, unknown->billed, signed negative)
// -----------------------------------------------------------------------------
do {
    let histURL = testDir.appendingPathComponent("spend-corr-history.json")
    let dbURL = testDir.appendingPathComponent("spend-corr.sqlite")
    let history = HistoryStore(fileURL: histURL)
    let ledger = UsageLedger(fileURL: dbURL, allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }
    app.litellm.onCredit = { [weak history] req, tok, sp, resnap in
        history?.credit(req, tok, sp, resnapshot: resnap)
    }

    let t0 = now.addingTimeInterval(-30)
    let t1 = now.addingTimeInterval(-25)
    // Initial row with missing/null spend -> unknown
    app.litellm.replay([proxyRow("corr-1", start: t0, end: t1, prompt: 1000, completion: 500, spend: NSNull())], at: now)
    check(ledger.event(byId: "proxy:primary:corr-1")?.costSource == .unknown, "null spend ingested as unknown")
    check(ledger.event(byId: "proxy:primary:corr-1")?.spend == nil, "null spend stored as nil")

    // Upward spend correction with SAME endTime and SAME tokens ($null -> $1.50)
    app.litellm.replay([proxyRow("corr-1", start: t0, end: t1, prompt: 1000, completion: 500, spend: 1.50)], at: now)
    near(ledger.event(byId: "proxy:primary:corr-1")?.spend ?? -1, 1.50, "upward spend correction applied")
    check(ledger.event(byId: "proxy:primary:corr-1")?.costSource == .billed, "costSource upgraded to billed")

    // Downward spend correction with SAME endTime and SAME tokens ($1.50 -> $0.35)
    app.litellm.replay([proxyRow("corr-1", start: t0, end: t1, prompt: 1000, completion: 500, spend: 0.35)], at: now)
    near(ledger.event(byId: "proxy:primary:corr-1")?.spend ?? -1, 0.35, "downward spend correction applied")
    near(app.litellm.reqs["corr-1"]?.spend ?? -1, 0.35, "in-memory req updated on downward correction")
    check(ledger.eventCount() == 1, "spend corrections never duplicate rows")

    // Stale older snapshot with smaller endTime AND smaller tokens must NOT overwrite
    app.litellm.replay([proxyRow("corr-1", start: t0, end: t1.addingTimeInterval(-2), prompt: 200, completion: 100, spend: 9.99)], at: now)
    near(ledger.event(byId: "proxy:primary:corr-1")?.spend ?? -1, 0.35, "stale snapshot rejected")
    near(ledger.event(byId: "proxy:primary:corr-1")?.total ?? -1, 1500, "stale snapshot did not regress tokens")

    // Check /api/stats reflects exact corrected spend ($0.35)
    let rng = app.dashboardRangeStats(.day, now: now)
    near(rng["spend"] as? Double ?? -1, 0.35, "range spend reflects downward proxy spend correction")
    near(rng["billedSpend"] as? Double ?? -1, 0.35, "range billedSpend reflects downward proxy spend correction")
}
print("PASS: 2. Proxy spend corrections (unknown->billed, upward, downward, stale rejection)")

// -----------------------------------------------------------------------------
// 3. Conservative cross-source dedup (exact sourceRequestId only; NO heuristic merging)
// -----------------------------------------------------------------------------
do {
    let dbURL = testDir.appendingPathComponent("dedup.sqlite")
    let ledger = UsageLedger(fileURL: dbURL, allowPersist: true)
    let ts = now.addingTimeInterval(-120)

    // Case A1: Local first, then proxy with EXACT same sourceRequestId -> local superseded
    let localA = LedgerEvent(
        id: "claude:msg:req_exact_1", channel: "claude_code", gateway: "local", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 1000, completion: 400, cached: 0, spend: nil, costSource: .local,
        sourceRequestId: "req_exact_1"
    )
    let proxyA = LedgerEvent(
        id: "proxy:primary:req_exact_1", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 1000, completion: 400, cached: 0, spend: 0.18, costSource: .billed,
        sourceRequestId: "req_exact_1"
    )
    _ = ledger.upsert(localA)
    _ = ledger.upsert(proxyA)
    check(ledger.eventCount() == 1, "local-then-proxy exact sourceRequestId deduplicates to 1 active event")

    // Case A2: Proxy first, then local with EXACT same sourceRequestId -> local inserted as superseded
    let proxyB = LedgerEvent(
        id: "proxy:primary:req_exact_2", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 500, completion: 200, cached: 0, spend: 0.09, costSource: .billed,
        sourceRequestId: "req_exact_2"
    )
    let localB = LedgerEvent(
        id: "claude:msg:req_exact_2", channel: "claude_code", gateway: "local", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 500, completion: 200, cached: 0, spend: nil, costSource: .local,
        sourceRequestId: "req_exact_2"
    )
    _ = ledger.upsert(proxyB)
    let resB = ledger.upsert(localB)
    if case .superseded(let by) = resB {
        check(by == "proxy:primary:req_exact_2", "localB superseded by proxyB")
    } else {
        check(false, "proxy-then-local exact sourceRequestId must return .superseded")
    }
    check(ledger.eventCount() == 2, "still exactly 2 active events after A1 + A2")

    // Case B: NO heuristic merging — identical timestamp, tokens, model, source, but NO shared sourceRequestId -> BOTH kept!
    let proxyC = LedgerEvent(
        id: "proxy:primary:req_other_3", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 800, completion: 200, cached: 0, spend: 0.12, costSource: .billed,
        sourceRequestId: "req_other_3"
    )
    let localC = LedgerEvent(
        id: "antigravity:hash99:42", channel: "antigravity", gateway: "local", scopeKey: "all",
        source: "Claude Code", model: "claude-sonnet-4",
        start: ts, end: ts.addingTimeInterval(2), genStart: ts,
        prompt: 800, completion: 200, cached: 0, spend: nil, costSource: .local,
        sourceRequestId: nil
    )
    _ = ledger.upsert(proxyC)
    _ = ledger.upsert(localC)
    check(ledger.eventCount() == 4, "no heuristic merging: identical timestamp/tokens without matching ID keep both events")
}
print("PASS: 3. Conservative cross-source dedup (exact ID only; no heuristic merging)")

// -----------------------------------------------------------------------------
// 4. Fail-closed .mine scope + bounded safe backfill + preserve history + explicit residuals
// -----------------------------------------------------------------------------
do {
    // 4a. Fail-closed .mine guards
    check(!LiteLLMSource.canPollProxyLogs(scope: .mine, keyInfoResolved: false, scopedUserID: nil, scopedKeyAlias: nil),
          "mine fails closed before /key/info resolves")
    check(!LiteLLMSource.canPollProxyLogs(scope: .mine, keyInfoResolved: true, scopedUserID: nil, scopedKeyAlias: nil),
          "mine fails closed when /key/info has neither user_id nor key_alias")
    check(LiteLLMSource.canPollProxyLogs(scope: .mine, keyInfoResolved: true, scopedUserID: "alice", scopedKeyAlias: nil),
          "mine allows proxy logs when user_id resolved")
    check(LiteLLMSource.canPollProxyLogs(scope: .mine, keyInfoResolved: true, scopedUserID: nil, scopedKeyAlias: "alice-key"),
          "mine allows proxy logs when key_alias resolved")
    check(!LiteLLMSource.canPollDailyActivity(scope: .mine, keyInfoResolved: true, scopedUserID: nil),
          "mine fails closed for /user/daily/activity when user_id is nil (even if key_alias exists)")
    check(LiteLLMSource.canPollDailyActivity(scope: .mine, keyInfoResolved: true, scopedUserID: "alice"),
          "mine allows /user/daily/activity when user_id resolved")

    let aliceRow = proxyRow("m-1", start: yesterdayDate.addingTimeInterval(3600), user: "alice")
    let bobRow = proxyRow("m-2", start: yesterdayDate.addingTimeInterval(3700), user: "bob")
    check(!LiteLLMSource.rowAllowedInScope(aliceRow, scope: .mine, scopedUserID: nil, scopedKeyAlias: nil),
          "rowAllowedInScope fails closed when mine has no resolved identity")
    check(LiteLLMSource.rowAllowedInScope(aliceRow, scope: .mine, scopedUserID: "alice", scopedKeyAlias: nil),
          "rowAllowedInScope accepts matching user_id")
    check(!LiteLLMSource.rowAllowedInScope(bobRow, scope: .mine, scopedUserID: "alice", scopedKeyAlias: nil),
          "rowAllowedInScope rejects other user_id")

    // 4b. Bounded safe backfill + preserve history + no double credits + explicit residuals
    let histURL = testDir.appendingPathComponent("backfill-history.json")
    let histPayload = """
    {
      "\(yesterdayKey)": {"tokens": 10000, "completion": 2000, "spend": 10.0, "requests": 10},
      "\(oldKey)": {"tokens": 5000, "completion": 1000, "spend": 5.0, "requests": 5}
    }
    """
    try Data(histPayload.utf8).write(to: histURL)
    let history = HistoryStore(fileURL: histURL)
    let ledger = UsageLedger(fileURL: testDir.appendingPathComponent("backfill.sqlite"), allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }

    // Fail-closed backfill in .mine with unresolved identity -> 0 rows applied
    let blockedCount = app.litellm.reconcileBackfillRows(
        [aliceRow, bobRow], dayUTC: yesterdayKey, totalPages: 1, maxPages: 10,
        ledger: ledger, scope: .mine, keyInfoResolved: true, scopedUserID: nil, scopedKeyAlias: nil, now: now
    )
    check(blockedCount == 0 && ledger.eventCount() == 0, "backfill fails closed in mine without identity")

    // Permitted backfill for yesterday: 2 rows totaling 6000 tokens & $6.00 spend, totalPages=15 > maxPages=10 (bounded)
    let bf1 = proxyRow("bf-1", start: yesterdayDate.addingTimeInterval(3600), prompt: 2000, completion: 1000, spend: 3.50, source: "Cursor", model: "claude-sonnet-4")
    let bf2 = proxyRow("bf-2", start: yesterdayDate.addingTimeInterval(7200), prompt: 2000, completion: 1000, spend: 2.50, source: "Factory Droid", model: "gpt-5")
    let applied1 = app.litellm.reconcileBackfillRows(
        [bf1, bf2], dayUTC: yesterdayKey, totalPages: 15, maxPages: 10,
        ledger: ledger, scope: .all, keyInfoResolved: true, now: now
    )
    check(applied1 == 2, "backfill applied 2 rows")
    check(!ledger.isDayBackfillComplete(dayUTC: yesterdayKey, gateway: "primary", scopeKey: "all"),
          "bounded backfill exceeding maxPages stays marked incomplete")

    // Re-run backfill with same rows -> no double credits!
    let applied2 = app.litellm.reconcileBackfillRows(
        [bf1, bf2], dayUTC: yesterdayKey, totalPages: 15, maxPages: 10,
        ledger: ledger, scope: .all, keyInfoResolved: true, now: now
    )
    check(applied2 == 0 && ledger.eventCount() == 2, "re-running backfill produces zero double credits")

    // Check reconciled 1 Week range: spend = $10.00, unmatchedSpend = $4.00 explicit residual!
    let week = app.dashboardRangeStats(.week, now: now)
    near(week["spend"] as? Double ?? -1, 10.0, "1 Week reconciled spend preserves authoritative $10.00")
    near(week["unmatchedSpend"] as? Double ?? -1, 4.0, "1 Week surfaces explicit $4.00 unmatchedSpend residual")
    near(week["tokens"] as? Double ?? -1, 10000.0, "1 Week reconciled tokens preserve authoritative 10000")
    let weekApps = week["apps"] as? [[String: Any]] ?? []
    let otherApp = weekApps.first { ($0["name"] as? String) == "other" }
    near(otherApp?["spend"] as? Double ?? -1, 4.0, "other residual app line carries $4.00 unmatched spend")
    near(otherApp?["billedSpend"] as? Double ?? -1, 4.0, "other residual app line exposes numeric billedSpend")
    check((otherApp?["costSource"] as? String) == "billed", "other residual with billed spend has costSource=billed")

    // Check All Time preserves the 45-day-old pre-retention history day!
    let allTime = app.dashboardRangeStats(.all, now: now)
    near(allTime["spend"] as? Double ?? -1, 15.0, "All Time preserves pre-retention history ($10 + $5 = $15)")
    near(allTime["unmatchedSpend"] as? Double ?? -1, 9.0, "All Time unmatchedSpend includes $4 + $5 = $9")
}
print("PASS: 4. Fail-closed mine + bounded safe backfill + preserve history + explicit residuals")

// -----------------------------------------------------------------------------
// 5. Reconciled /api/stats & /api/detail contract (costSource, billedSpend, kind=model)
// -----------------------------------------------------------------------------
do {
    let history = HistoryStore(fileURL: testDir.appendingPathComponent("contract-history.json"))
    let ledger = UsageLedger(fileURL: testDir.appendingPathComponent("contract.sqlite"), allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }

    // Billed proxy event for Factory + claude-sonnet-4
    ledger.upsert(LedgerEvent(
        id: "proxy:primary:c-1", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Factory", model: "claude-sonnet-4",
        start: now.addingTimeInterval(-300), end: now.addingTimeInterval(-295), genStart: now.addingTimeInterval(-298),
        prompt: 1000, completion: 500, cached: 400, spend: 0.50, costSource: .billed, sourceRequestId: "c-1"
    ))
    // Local direct event for Factory + claude-sonnet-4 -> makes Factory & claude-sonnet-4 "mixed"!
    ledger.upsert(LedgerEvent(
        id: "factory:h1:m1:0:2000", channel: "factory_direct", gateway: "local", scopeKey: "all",
        source: "Factory", model: "claude-sonnet-4",
        start: now.addingTimeInterval(-200), end: now.addingTimeInterval(-198), genStart: now.addingTimeInterval(-200),
        prompt: 1500, completion: 500, cached: 0, spend: nil, costSource: .local, sourceRequestId: nil
    ))
    // Pure local event for Antigravity + gemini-4-neon (NOT in in-memory antigravity.reqs -> tests durable restart!)
    ledger.upsert(LedgerEvent(
        id: "antigravity:h2:1", channel: "antigravity", gateway: "local", scopeKey: "all",
        source: "Antigravity", model: "gemini-4-neon",
        start: now.addingTimeInterval(-100), end: now.addingTimeInterval(-95), genStart: now.addingTimeInterval(-100),
        prompt: 3000, completion: 1000, cached: 1000, spend: nil, costSource: .local, sourceRequestId: nil
    ))

    let stats = parseJSON(app.dashboardStatsJSON())
    let ranges = stats["ranges"] as? [String: Any] ?? [:]
    let week = ranges["1 Week"] as? [String: Any] ?? [:]
    check(week["unmatchedSpend"] as? Double != nil, "range includes unmatchedSpend")
    let apps = week["apps"] as? [[String: Any]] ?? []
    let models = week["models"] as? [[String: Any]] ?? []

    let nextDay = now.addingTimeInterval(86400)
    let monthly = app.dashboardRangeStats(.month, now: nextDay)
    let days = monthly["daily"] as? [[String:Any]] ?? []
    check(days.last?["usage"] == nil, "today is excluded from week-over-week history")
    let rows = days.flatMap { $0["usage"] as? [[String:Any]] ?? [] }
    let factory = rows.filter { ($0["name"] as? String) == "Factory" }
    near(factory.reduce(0.0) { $0 + ($1["tokens"] as? Double ?? 0) }, 3500, "daily attribution combines proxy and local once")
    near(factory.reduce(0.0) { $0 + ($1["spend"] as? Double ?? 0) }, 0.50, "daily attribution counts only billed spend")
    let priorMask = Privacy.enabled
    Privacy.set(true)
    let protectedRange = app.dashboardRangeStats(.month, now: nextDay)
    let protectedDays = protectedRange["daily"] as? [[String:Any]] ?? []
    let protectedRows = protectedDays.flatMap { $0["usage"] as? [[String:Any]] ?? [] }
    check(protectedRows.count == rows.count && !protectedRows.contains { ($0["name"] as? String) == "Factory" }, "daily identities follow Mask")
    Privacy.set(priorMask)
    let facApp = apps.first { ($0["name"] as? String) == "Factory" }
    check((facApp?["costSource"] as? String) == "mixed", "Factory app with proxy+local has costSource=mixed")
    near(facApp?["billedSpend"] as? Double ?? -1, 0.50, "Factory app includes numeric billedSpend=0.50")

    let agApp = apps.first { ($0["name"] as? String) == "Antigravity" }
    check((agApp?["costSource"] as? String) == "local", "Antigravity app has costSource=local")
    check(agApp?["billedSpend"] == nil, "local-only Antigravity omits billedSpend")

    let sonnetMod = models.first { ($0["name"] as? String) == "claude-sonnet-4" }
    check((sonnetMod?["costSource"] as? String) == "mixed", "claude-sonnet-4 model has costSource=mixed")
    near(sonnetMod?["billedSpend"] as? Double ?? -1, 0.50, "claude-sonnet-4 model has numeric billedSpend=0.50")

    let neonMod = models.first { ($0["name"] as? String) == "gemini-4-neon" }
    check((neonMod?["costSource"] as? String) == "local", "gemini-4-neon model has costSource=local")
    check(neonMod?["billedSpend"] == nil, "local-only gemini-4-neon omits billedSpend")

    // App detail for Antigravity (even though antigravity.reqs is empty, ledger populates recent!)
    let agDetail = parseJSON(app.dashboardDetailJSON(kind: "app", name: "Antigravity"))
    let agRecent = agDetail["recent"] as? [[String: Any]] ?? []
    let agPeriods = agDetail["periods"] as? [[String: Any]] ?? []
    check(agRecent.count == 1, "Antigravity detail surfaces durable ledger recent request even with empty in-memory reqs")
    check((agRecent.first?["costSource"] as? String) == "local", "Antigravity recent row carries costSource=local")
    check(agRecent.first?["billedSpend"] == nil, "Antigravity recent row omits billedSpend")
    check(agPeriods.allSatisfy { ($0["costSource"] as? String) != nil }, "all detail periods carry costSource")
    check((agPeriods.first?["costSource"] as? String) == "local", "Antigravity 1 Day period has costSource=local")

    // Model detail kind=model!
    let modelDetail = parseJSON(app.dashboardDetailJSON(kind: "model", name: "claude-sonnet-4"))
    check((modelDetail["kind"] as? String) == "model", "model detail returns kind=model")
    check((modelDetail["name"] as? String) == "claude-sonnet-4", "model detail returns model name")
    check((modelDetail["costSource"] as? String) == "mixed", "model detail returns costSource=mixed")
    near(modelDetail["billedSpend"] as? Double ?? -1, 0.50, "model detail returns numeric billedSpend")
    let mdApps = modelDetail["apps"] as? [[String: Any]] ?? []
    check(mdApps.count == 1 && (mdApps.first?["name"] as? String) == "Factory", "model detail includes per-app breakdown")
    let mdRecent = modelDetail["recent"] as? [[String: Any]] ?? []
    check(mdRecent.count == 2, "model detail recent contains both billed and local requests")
    check(mdRecent.allSatisfy { ($0["costSource"] as? String) != nil }, "model detail recent rows include costSource")
    let mdPeriods = modelDetail["periods"] as? [[String: Any]] ?? []
    check(mdPeriods.count == 4 && mdPeriods.allSatisfy { ($0["costSource"] as? String) != nil },
          "model detail periods include 4 spans with costSource")
    near(mdPeriods.first?["tokens"] as? Double ?? -1, 3500.0, "model detail 1 Day tokens = 1500 + 2000")
    near(mdPeriods.first?["billedSpend"] as? Double ?? -1, 0.50, "model detail 1 Day billedSpend = 0.50")
}
print("PASS: 5. Reconciled /api/stats & /api/detail contract (costSource, billedSpend, kind=model)")

// -----------------------------------------------------------------------------
// 6. Gateway isolation (detail & secondary gateway credentials)
// -----------------------------------------------------------------------------
do {
    let histURL = testDir.appendingPathComponent("gw-history.json")
    try Data("{\"\(todayKey)\":{\"tokens\":99000,\"completion\":10000,\"spend\":77.0,\"requests\":50}}".utf8).write(to: histURL)
    let history = HistoryStore(fileURL: histURL)
    let ledger = UsageLedger(fileURL: testDir.appendingPathComponent("gw.sqlite"), allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }

    // Primary gateway data
    app.litellm.replay([proxyRow("prim-1", start: now.addingTimeInterval(-30), prompt: 5000, completion: 1000, spend: 12.0, source: "Cursor", model: "gpt-5")], at: now)
    // Secondary gateway event in ledger (name intentionally includes "LiteLLM" to test misclassification bug!)
    let secName = "Work LiteLLM"
    ledger.upsert(LedgerEvent(
        id: "proxy:\(secName):sec-1", channel: "proxy", gateway: secName, scopeKey: "all",
        source: "WorkApp", model: "claude-opus-4-1",
        start: now.addingTimeInterval(-20), end: now.addingTimeInterval(-15), genStart: now.addingTimeInterval(-18),
        prompt: 400, completion: 100, cached: 0, spend: 0.22, costSource: .billed, sourceRequestId: "sec-1"
    ))

    // Configure secondary gateway in insights without network calls
    let insightsDir = SubscriptionLedger.supportDirURL
    try? FileManager.default.createDirectory(at: insightsDir, withIntermediateDirectories: true)
    let mirror = Mirror(reflecting: app)
    if let wi = mirror.children.first(where: { $0.label == "insights" })?.value as? WorkspaceInsights {
        wi.gateways[secName] = "$0.22 of $50.00"
        wi.gatewaySnapshots[secName] = WorkspaceInsights.GatewaySnapshot(
            name: secName, url: "https://work-gw.example.com", status: "$0.22 of $50.00",
            spend: 0.22, maxBudget: 50.0, ok: true
        )
    }

    let secDetail = parseJSON(app.dashboardDetailJSON(kind: "gateway", name: secName))
    check((secDetail["endpoint"] as? String) == "https://work-gw.example.com",
          "secondary gateway detail returns its own endpoint, not primary Config.baseURL")
    let secRecent = secDetail["recent"] as? [[String: Any]] ?? []
    check(secRecent.count == 1 && (secRecent.first?["model"] as? String) == "claude-opus-4-1",
          "secondary gateway detail contains ONLY its own ledger events (zero primary leakage)")
    let secPeriods = secDetail["periods"] as? [[String: Any]] ?? []
    near(secPeriods.first?["tokens"] as? Double ?? -1, 500.0,
         "secondary gateway 1 Day tokens isolated from primary 99000 tokens")
    near(secPeriods.first?["spend"] as? Double ?? -1, 0.22,
         "secondary gateway 1 Day spend isolated from primary $77.00 spend")
    let secRouted = secDetail["routedApps"] as? [[String: Any]] ?? []
    check(secRouted.isEmpty, "secondary gateway does not leak primary routedApps")
    near(secDetail["liveRPM"] as? Double ?? -1, 0.0, "secondary gateway does not leak primary liveRPM")

    // Verify primary gateway detail does NOT include secondary gateway's event
    let primDetail = parseJSON(app.dashboardDetailJSON(kind: "gateway", name: "Primary LiteLLM"))
    let primRecent = primDetail["recent"] as? [[String: Any]] ?? []
    check(!primRecent.contains { ($0["model"] as? String) == "claude-opus-4-1" },
          "primary gateway detail excludes secondary gateway events")
}
print("PASS: 6. Gateway isolation (secondary gateway detail & primary isolation)")

extension LiteLLMSource {
    // Test shims (same-file access to private ingest/attempt state).
    func ingestAtEpoch(_ rows: [[String: Any]], now: Date, epoch: Int?) {
        ingest(rows, now: now, epoch: epoch)
    }
    func exhaustBackfillAttempts(_ day: String) {
        backfillDayAttempts[day] = Self.maxBackfillAttemptsPerDay
    }
}

// -----------------------------------------------------------------------------
// 7. Stale-fetch epoch guard: pages still in the air under a superseded
//    endpoint/identity (ingestEpoch bumped by resetForConfigChange) never land in
//    the new gateway's cache, history, or ledger.
// -----------------------------------------------------------------------------
do {
    let history = HistoryStore(fileURL: testDir.appendingPathComponent("epoch-history.json"))
    let ledger = UsageLedger(fileURL: testDir.appendingPathComponent("epoch.sqlite"), allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }

    app.litellm.resetForConfigChange()
    let staleEpoch = app.litellm.ingestEpoch - 1
    let ts = now.addingTimeInterval(-45)

    app.litellm.ingestAtEpoch([proxyRow("stale-1", start: ts)], now: now, epoch: staleEpoch)
    check(app.litellm.reqs["stale-1"] == nil, "stale-epoch row never ingests into the request cache")
    check(ledger.eventCount() == 0, "stale-epoch row never reaches the ledger")

    app.litellm.ingestAtEpoch([proxyRow("stale-1", start: ts)], now: now, epoch: nil)
    check(app.litellm.reqs["stale-1"] != nil, "current-epoch row ingests normally")
    check(ledger.eventCount() == 1, "current-epoch row reaches the ledger exactly once")
}
print("PASS: 7. Stale-fetch epoch guard isolates superseded gateway pages")

// -----------------------------------------------------------------------------
// 8. Backfill retry budget: a day whose pagination exceeds the per-day page cap can
//    never complete, so after maxBackfillAttemptsPerDay it must stop being a candidate
//    and free its schedule slot for the older days behind it.
// -----------------------------------------------------------------------------
do {
    func capDay(_ offset: Int) -> String {
        HistoryStore.dayKey.string(from: utcCal.date(byAdding: .day, value: -offset, to: todayStart)!)
    }
    let d1 = capDay(1), d2 = capDay(2), d3 = capDay(3), d4 = capDay(4)
    let capDayJSON: [String] = [d1, d2, d3, d4].map { day in
        "\"\(day)\": {\"tokens\": 1000, \"completion\": 200, \"spend\": 1.0, \"requests\": 2}"
    }
    let capHistoryURL = testDir.appendingPathComponent("cap-history.json")
    try Data(("{\n" + capDayJSON.joined(separator: ",\n") + "\n}").utf8).write(to: capHistoryURL)
    let capLedger = UsageLedger(fileURL: testDir.appendingPathComponent("cap.sqlite"), allowPersist: true)
    let capHistory = HistoryStore(fileURL: capHistoryURL)
    let capApp = AppDelegate(history: capHistory, ledger: capLedger)
    capApp.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(capApp.item) }

    let c1 = capApp.litellm.backfillCandidates(history: capHistory, ledger: capLedger, scopeKey: "all", now: now)
    check(c1 == [d1, d2], "backfill schedules the two newest incomplete history days first")

    // Exhaust the newest day's retry budget (simulates the oversized-day loop):
    capApp.litellm.exhaustBackfillAttempts(d1)
    let c2 = capApp.litellm.backfillCandidates(history: capHistory, ledger: capLedger, scopeKey: "all", now: now)
    check(c2 == [d2, d3], "exhausted day frees its slot for the days behind it (no starvation)")

    // A config switch resets the per-day budgets (new endpoint/identity, fresh tries).
    capApp.litellm.resetForConfigChange()
    check(capApp.litellm.backfillDayAttempts.isEmpty, "config switch clears backfill attempt budgets")
    check(LiteLLMSource.maxBackfillAttemptsPerDay >= 1, "retry budget stays positive")
}
print("PASS: 8. Backfill retry budget ends the oversized-day page loop without starving older days")

// -----------------------------------------------------------------------------
// 9. Exact drill rows & linked aggregates, per-dimension residuals, live/ledger
//    exact-ID dedup (no double counting in drill-down totals).
// -----------------------------------------------------------------------------
do {
    let histURL = testDir.appendingPathComponent("drill-history.json")
    // Yesterday's legacy day is authoritative ($10.00 / 10k proxy tokens + 3k
    // localTokens) with nothing attributed by ledger events: the residuals must
    // stay explicit per dimension (app + local remainder, model remainder).
    let histPayload = "{\"tokens\": 10000, \"completion\": 4000, \"spend\": 10.0, \"requests\": 4, \"localTokens\": 3000, \"bySource\":{\"legacy\":{\"s\":12,\"t\":16000}}, \"models\":[[\"stale\",12,16000]]}"
    try Data("{\"\(yesterdayKey)\":\(histPayload)}".utf8).write(to: histURL)
    let history = HistoryStore(fileURL: histURL)
    let ledger = UsageLedger(fileURL: testDir.appendingPathComponent("drill.sqlite"), allowPersist: true)
    let app = AppDelegate(history: history, ledger: ledger)
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }

    let t0 = todayStart.addingTimeInterval(7200)
    ledger.upsert(LedgerEvent(
        id: "proxy:primary:dr-1", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Factory Droid", model: "claude-sonnet-4",
        start: t0, end: t0.addingTimeInterval(3), genStart: t0.addingTimeInterval(1),
        prompt: 2000, completion: 1000, cached: 0, spend: 3.50, costSource: .billed, sourceRequestId: "dr-1"
    ))
    ledger.upsert(LedgerEvent(
        id: "factory:fa:dr-2", channel: "factory_direct", gateway: "local", scopeKey: "all",
        source: "Factory (Direct)", model: "gpt-5",
        start: t0.addingTimeInterval(10), end: t0.addingTimeInterval(12), genStart: t0.addingTimeInterval(10),
        prompt: 2000, completion: 1000, cached: 0, spend: nil, costSource: .local, sourceRequestId: nil
    ))
    ledger.upsert(LedgerEvent(
        id: "proxy:primary:dr-3", channel: "proxy", gateway: "primary", scopeKey: "all",
        source: "Factory (local)", model: "gpt-5",
        start: t0.addingTimeInterval(20), end: t0.addingTimeInterval(23), genStart: t0.addingTimeInterval(20),
        prompt: 500, completion: 500, cached: 0, spend: 2.00, costSource: .billed, sourceRequestId: "dr-3"
    ))

    // Exact drill: session rows and model rows equal the clicked row only; the
    // legacy normalizer used to sweep unrelated aliases into the same drill.
    let droid = parseJSON(app.dashboardDetailJSON(kind: "app", name: "Factory Droid"))
    check((droid["kind"] as? String) == "app", "exact app drill keeps kind=app")
    let droidRecent = droid["recent"] as? [[String: Any]] ?? []
    check(droidRecent.count == 1 && (droidRecent.first?["source"] as? String) == "Factory Droid",
          "exact drill shows only the clicked source's session rows")
    let droidModels = droid["models"] as? [[String: Any]] ?? []
    check(droidModels.count == 1 && (droidModels.first?["name"] as? String) == "claude-sonnet-4",
          "exact drill model rows come only from the clicked row")

    // Aggregate drill: the openApps spec resolves exactly its linked lanes and
    // surfaces kind=linked; the decoy alias stays out.
    let agg = parseJSON(app.dashboardDetailJSON(kind: "app", name: "Factory"))
    check((agg["kind"] as? String) == "linked", "openApps aggregate drill is explicit kind=linked")
    let aggRecent = agg["recent"] as? [[String: Any]] ?? []
    check(aggRecent.count == 2, "aggregate drill spans exactly its linked lanes")
    check(aggRecent.contains { ($0["source"] as? String) == "Factory Droid" } &&
          aggRecent.contains { ($0["source"] as? String) == "Factory (Direct)" },
          "aggregate drill carries its linked lanes, not collapsed aliases")
    let aggPeriods = agg["periods"] as? [[String: Any]] ?? []
    near(aggPeriods.first?["tokens"] as? Double ?? -1, 6000.0, "aggregate 1 Day tokens cover both linked lanes")
    near(aggPeriods.first?["spend"] as? Double ?? -1, 3.50, "aggregate 1 Day spend counts only the billed lane")

    // A non-lane alias drills exactly its own row, never the aggregate.
    let decoy = parseJSON(app.dashboardDetailJSON(kind: "app", name: "Factory (local)"))
    check(((decoy["recent"] as? [[String: Any]])?.count ?? 0) == 1, "decoy alias drill stays exact")

    // Live + ledger exact-ID dedup: replaying a row already in the ledger merges to
    // one request (no double counting live + ledger).
    app.litellm.replay([proxyRow("dr-1", start: t0, prompt: 2000, completion: 1000, spend: 3.50, source: "Factory Droid", model: "claude-sonnet-4")], at: now)
    let modelDetail = parseJSON(app.dashboardDetailJSON(kind: "model", name: "claude-sonnet-4"))
    let differentCase = parseJSON(app.dashboardDetailJSON(kind: "model", name: "Claude-Sonnet-4"))
    check((differentCase["recentRequestCount"] as? Int) == 0, "model drill preserves case-sensitive identity")
    check((modelDetail["recentRequestCount"] as? Int ?? 0) == 1, "live row and its ledger twin merge to one request")
    let modelRecent = modelDetail["recent"] as? [[String: Any]] ?? []
    near(modelRecent.first?["spend"] as? Double ?? -1, 3.50, "merged row keeps the verified spend")

    // Per-dimension residuals on the week rollup: app residual spans the proxy
    // remainder + unattributed localTokens, model residual the model remainder.
    let week = app.dashboardRangeStats(.week)
    let weekApps = week["apps"] as? [[String: Any]] ?? []
    let otherApp = weekApps.first { ($0["name"] as? String) == "other" }
    near(otherApp?["spend"] as? Double ?? -1, 10.0, "app residual carries the unattributed spend")
    near(otherApp?["tokens"] as? Double ?? -1, 13000.0, "app residual spans proxy remainder + unattributed local tokens")
    check((otherApp?["costSource"] as? String) == "mixed", "app residual discloses billed + local remainders")
    let weekModels = week["models"] as? [[String: Any]] ?? []
    let otherModel = weekModels.first { ($0["name"] as? String) == "other" }
    near(otherModel?["spend"] as? Double ?? -1, 10.0, "model residual carries the unattributed spend")
    near(otherModel?["tokens"] as? Double ?? -1, 13000.0, "model residual equals the model-attribution remainder")
    check((otherModel?["costSource"] as? String) == "mixed", "model residual discloses its provenance")
}
print("PASS: 9. Exact drill rows, linked aggregates, per-dimension residuals, live/ledger dedup")

print("ALL LEDGER & RECONCILIATION CHECKS PASSED")
'''


def main():
    source = Path(__file__).resolve().parents[1] / "main.swift"
    declarations, marker, _ = source.read_text().partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate production declarations from launcher")
    with TemporaryDirectory(prefix="tokenburn-ledger-") as directory:
        test_swift = Path(directory) / "main.swift"
        binary = Path(directory) / "ledger-check"
        test_swift.write_text(declarations + "\n" + FIXTURE)
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", str(binary), str(test_swift)],
            check=True,
            timeout=90,
        )
        subprocess.run([str(binary), directory, "--once"], check=True, timeout=30)


if __name__ == "__main__":
    main()
