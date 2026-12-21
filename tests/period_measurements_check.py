#!/usr/bin/env python3
"""Offline regression checks for period measurement enrichment and savings
eligibility in the drill-down payloads:

  1. dashboardDetailJSON periods gain directEstimate / coveragePct /
     unattributedTokens / estimatedTokens / estimateCoveragePct measured ONLY
     from the observed request sample (matched recent + live requests) — no
     estimate is fabricated for history the sample does not carry.
  2. Gateway detail liveRPM/liveTPM count proxy traffic only (direct/local
     collectors must not be billed as proxy burn).
  3. routedApps list only sources actually observed through the proxy, not every
     open app whose tracking mode implies nonlocal usage.
  4. dashboardRangeStats savings exclude mixed/unknown/local rows so a model
     that blends local and proxy tokens is never priced against a proxy-only
     bill, while verified proxy-billed rows stay included.
"""

import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

FIXTURE = r'''
extension LiteLLMSource {
    func replay(_ rows: [[String: Any]], at now: Date, polledAt: Date? = nil) {
        ingest(rows, now: now)
        lastSuccess = polledAt ?? now
    }
}

extension AntigravitySource {
    func replay(_ rows: [Req]) {
        for r in rows {
            reqs.append(r)
            stepCount += 1
            if r.end > (newestEnd ?? .distantPast) { newestEnd = r.end }
            onCredit?(r, r.total, 0, false)
            onLedgerEvent?(LedgerEvent(id: r.id, channel: "antigravity", gateway: "local", scopeKey: "all",
                                       source: r.source, model: r.model, start: r.start, end: r.end, genStart: r.genStart,
                                       prompt: r.prompt, completion: r.completion, cached: r.cached,
                                       spend: nil, costSource: .local, sourceRequestId: r.sourceRequestId))
        }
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

func nearRel(_ value: Double, _ expected: Double, _ message: String, relTolerance: Double = 0.005) {
    check(abs(value - expected) <= abs(expected) * relTolerance, "\(message): got \(value), expected ~\(expected)")
}

let clock = Date(timeIntervalSince1970: __CLOCK_EPOCH__)

func row(_ id: String, output: Double, prompt: Double, cached: Double = 0,
         spend: Double? = nil, source: String, model: String,
         end: Date = clock.addingTimeInterval(-5)) -> [String: Any] {
    var out: [String: Any] = [
        "request_id": id,
        "startTime": end.addingTimeInterval(-10).timeIntervalSince1970,
        "endTime": end.timeIntervalSince1970,
        "model_group": model, "prompt_tokens": prompt, "completion_tokens": output,
        "metadata": ["user_api_key_alias": source,
                     "usage_object": ["prompt_tokens_details": ["cached_tokens": cached]]]
    ]
    if let spend { out["spend"] = spend }
    return out
}

func withApp(_ verify: (AppDelegate) -> Void) {
    let app = AppDelegate(history: HistoryStore(fileURL: testDir.appendingPathComponent("empty.json")))
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }
    verify(app)
}

let testDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

extension AppDelegate {
    func detailPayload(_ kind: String, _ name: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(dashboardDetailJSON(kind: kind, name: name).utf8)) as? [String: Any]) ?? [:]
    }

    func routedNames(_ detail: [String: Any]) -> [String] {
        (detail["routedApps"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.sorted()
    }
}

var utcCal = Calendar(identifier: .gregorian)
utcCal.timeZone = TimeZone(identifier: "UTC")!
let sameUTCDay = utcCal.isDate(clock, inSameDayAs: Date())

withApp { app in
    app.litellm.replay([
        row("r1", output: 100, prompt: 900, cached: 200, spend: 0.5, source: "agent", model: "anthropic/claude-opus"),
        row("r2", output: 100, prompt: 100, spend: 0.25, source: "agent", model: "openai/gpt-4o"),
        row("r3", output: 50, prompt: 100, source: "webapp", model: "ollama/llama3"),
        row("r4", output: 40, prompt: 60, source: "agent", model: "xai/grok-4"),
    ], at: clock)

    // --- gateway detail: proxy-only live rates and observed routed sources ---
    let gw = app.detailPayload("gateway", "Primary LiteLLM")
    let win = app.windowSpan()
    let proxy = app.litellm.totalsLive(from: win.end.addingTimeInterval(-win.span), to: win.end, completedBy: win.end).all
    nearRel(gw["liveRPM"] as! Double, proxy.requests / win.span * 60, "gateway liveRPM is proxy-only")
    nearRel(gw["liveTPM"] as! Double, proxy.tokens / win.span * 60, "gateway liveTPM is proxy-only")
    check(app.routedNames(gw) == ["agent", "webapp"], "routedApps list observed proxy sources (got \(app.routedNames(gw)))")

    // Inject direct/local traffic: live rates and routedApps must not move.
    app.antigravity.replay([Req(start: clock.addingTimeInterval(-15), end: clock.addingTimeInterval(-5),
                                genStart: clock.addingTimeInterval(-15),
                                prompt: 300, completion: 100, cached: 0, spend: 0,
                                source: "Antigravity", model: "anthropic/claude-opus",
                                id: "antigravity-step-1")])
    let gw2 = app.detailPayload("gateway", "Primary LiteLLM")
    let win2 = app.windowSpan()
    let proxy2 = app.litellm.totalsLive(from: win2.end.addingTimeInterval(-win2.span), to: win2.end, completedBy: win2.end).all
    let merged2 = app.liveRates(window: win2).totals.all
    check(merged2.tokens > proxy2.tokens, "local traffic is visible in merged live rates")
    nearRel(gw2["liveRPM"] as! Double, proxy2.requests / win2.span * 60, "liveRPM stays proxy-only with local traffic")
    nearRel(gw2["liveTPM"] as! Double, proxy2.tokens / win2.span * 60, "liveTPM stays proxy-only with local traffic")
    check((gw2["liveTPM"] as! Double) < merged2.tokens / win2.span * 60 * 0.999,
          "liveTPM stays below the merged direct+proxy rate after local injection")
    check(app.routedNames(gw2) == ["agent", "webapp"], "routedApps stay on observed proxy sources (got \(app.routedNames(gw2)))")

    // --- period enrichment for the "agent" app drill-down (proxy-only sample) ---
    let detail = app.detailPayload("app", "agent")
    let periods = detail["periods"] as! [[String: Any]]
    let byLabel = Dictionary(uniqueKeysWithValues: periods.map { ($0["label"] as! String, $0) })
    let allPeriod = byLabel["All Time"]!
    near(allPeriod["tokens"] as! Double, 1300, "All Time period tokens intact")
    let observedTokens = 1300.0, billedTokens = 1200.0
    near(allPeriod["coveragePct"] as! Double, billedTokens / observedTokens * 100, "All Time coveragePct")
    near(allPeriod["unattributedTokens"] as! Double, observedTokens - billedTokens, "All Time unattributedTokens")
    near(allPeriod["estimatedTokens"] as! Double, 1300, "All Time estimatedTokens")
    near(allPeriod["estimateCoveragePct"] as! Double, 100, "All Time estimateCoveragePct")
    near(allPeriod["directEstimate"] as! Double, 0.01999, "All Time directEstimate from measured mix")
    if sameUTCDay, let dayPeriod = byLabel["1 Day"] {
        near(dayPeriod["coveragePct"] as! Double, billedTokens / observedTokens * 100, "1 Day coveragePct")
        near(dayPeriod["unattributedTokens"] as! Double, observedTokens - billedTokens, "1 Day unattributedTokens")
        near(dayPeriod["estimatedTokens"] as! Double, 1300, "1 Day estimatedTokens")
        near(dayPeriod["estimateCoveragePct"] as! Double, 100, "1 Day estimateCoveragePct")
        near(dayPeriod["directEstimate"] as! Double, 0.01999, "1 Day directEstimate")
    }

    // Unpriced observed sample: unattributed measured, no fabricated estimate.
    let webDetail = app.detailPayload("app", "webapp")
    let webAll = (webDetail["periods"] as! [[String: Any]]).first { ($0["label"] as! String) == "All Time" }!
    near(webAll["coveragePct"] as! Double, 0, "unpriced sample coveragePct")
    near(webAll["unattributedTokens"] as! Double, 150, "unpriced sample unattributedTokens")
    near(webAll["estimatedTokens"] as! Double, 0, "unpriced sample estimatedTokens")
    near(webAll["estimateCoveragePct"] as! Double, 0, "unpriced sample estimateCoveragePct")
    check(webAll["directEstimate"] == nil, "unpriced sample gains no directEstimate")

    // No observed sample at all: periods carry no measurement or estimate.
    let ghostDetail = app.detailPayload("app", "ghost")
    for period in ghostDetail["periods"] as! [[String: Any]] {
        check(period["coveragePct"] == nil, "empty sample carries no coveragePct")
        check(period["unattributedTokens"] == nil, "empty sample carries no unattributedTokens")
        check(period["estimatedTokens"] == nil, "empty sample carries no estimatedTokens")
        check(period["estimateCoveragePct"] == nil, "empty sample carries no estimateCoveragePct")
        check(period["directEstimate"] == nil, "empty sample carries no directEstimate")
    }

    // --- savings eligibility: mixed/unknown rows priced but excluded from savings ---
    let rng = app.dashboardRangeStats(.all)
    let models = rng["models"] as! [[String: Any]]
    let mixed = models.first { ($0["name"] as? String)?.contains("claude-opus") == true }!
    check(mixed["costSource"] as? String == "mixed", "claude-opus row mixes the proxy bill with local tokens")
    check(mixed["priced"] as? Bool == true, "mixed row is still priced")
    check(mixed["includedInSavings"] as? Bool == false, "mixed row is priced but excluded from proxy savings")
    let gpt = models.first { ($0["name"] as? String)?.contains("gpt-4o") == true }!
    check(gpt["includedInSavings"] as? Bool == true, "verified proxy-billed row stays in savings")
    near(rng["coveredSpend"] as! Double, 0.25, "coveredSpend excludes mixed/unknown/local rows")
    near(rng["directListPrice"] as! Double, 0.00125, "directListPrice only covers savings-eligible rows")
    near(rng["savings"] as! Double, -0.24875, "savings = directListPrice - coveredSpend")
    near(rng["allDirectEstimate"] as! Double, 0.03199, "allDirectEstimate still prices every supported row")
    let assumptions = rng["pricingAssumptions"] as! [String: Any]
    check(assumptions["savingsRequiresVerifiedBill"] as? Bool == true, "assumptions disclose the verified-bill savings rule")
}

// Local-only state: a fresh app must show zero proxy live rates and no routed
// harnesses even though a direct/local stream is actively burning.
withApp { app in
    app.antigravity.replay([Req(start: clock.addingTimeInterval(-15), end: clock.addingTimeInterval(-5),
                                genStart: clock.addingTimeInterval(-15),
                                prompt: 500, completion: 200, cached: 0, spend: 0,
                                source: "Antigravity", model: "anthropic/claude-opus",
                                id: "antigravity-step-2")])
    let gw = app.detailPayload("gateway", "Primary LiteLLM")
    check((gw["liveRPM"] as! Double) == 0, "local-only burn yields zero liveRPM (got \(gw["liveRPM"] as! Double))")
    check((gw["liveTPM"] as! Double) == 0, "local-only burn yields zero liveTPM (got \(gw["liveTPM"] as! Double))")
    check(app.routedNames(gw).isEmpty, "local-only state routes no harnesses through the proxy")
}

print("PASS: period measurement + savings eligibility offline checks (period directEstimate/coverage, proxy-only live rates, observed routed sources, mixed/unknown/local savings exclusion)")
'''

def main():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        support = root / "Library/Application Support/TokenBurn"
        support.mkdir(parents=True)
        (support / "empty.json").write_text("{}")
        src = (ROOT / "main.swift").read_text().split("// --export-csv <path>:")[0]
        fixture = (FIXTURE
                   .replace("__CLOCK_EPOCH__", str(int(__import__("time").time()) - 60)))
        (root / "main.swift").write_text(src + fixture)
        subprocess.run(["swiftc", "-swift-version", "5", "main.swift", "-o", "test"],
                       cwd=root, check=True, timeout=600)
        subprocess.run(["./test", str(root), "--once"], cwd=root, check=True, timeout=120,
                       env=dict(os.environ, TOKENBURN_HOME=tmp,
                                TOKENBURN_DEFAULTS_SUITE="tb.period_measurements." + str(os.getpid())))


if __name__ == "__main__":
    main()
