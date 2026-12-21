#!/usr/bin/env python3
"""Offline checks for the request-analytics extension: opaque session/task id capture,
the data.operations rollups, and the P1 detail analytics payload."""

import hashlib
import json
import os
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def digest(raw: str) -> str:
    return hashlib.sha256(raw.encode()).hexdigest()[:16]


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

let clock = Date(timeIntervalSince1970: __CLOCK_EPOCH__)

func row(_ id: String, output: Double, prompt: Double = 0, cached: Double = 0, spend: Double = 0,
         source: String = "fixture", model: String = "fixture",
         metadata: [String: Any] = [:], tags: [Any] = []) -> [String: Any] {
    var meta = metadata
    meta["user_api_key_alias"] = source
    meta["usage_object"] = ["prompt_tokens_details": ["cached_tokens": cached]]
    var out: [String: Any] = [
        "request_id": id, "startTime": clock.addingTimeInterval(-65).timeIntervalSince1970,
        "endTime": clock.addingTimeInterval(-5).timeIntervalSince1970, "model_group": model,
        "prompt_tokens": prompt, "completion_tokens": output, "spend": spend,
        "metadata": meta
    ]
    if !tags.isEmpty { out["request_tags"] = tags }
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
    func runAnalyticsChecks() {
        insights.load()
    let rows: [[String: Any]] = [
        row("r1", output: 100, prompt: 900, cached: 200, spend: 0.5,
            source: "agent", model: "anthropic/claude-opus", metadata: ["session_id": "sess-abc-1"]),
        row("r2", output: 100, prompt: 100, spend: 0.25,
            source: "agent", model: "openai/gpt-x", metadata: ["session_id": "sess-abc-1"]),
        row("r3", output: 10, prompt: 10, source: "otherapp", model: "openai/gpt-x",
            metadata: ["headers": ["X-Session-Id": "hdr-sess-2"]]),
        row("r4", output: 10, prompt: 10, source: "subapp", model: "openai/gpt-x",
            tags: ["session_id:tag-sess-3"]),
        row("r5", output: 10, prompt: 10, source: "misc", model: "meta-llama/Llama",
            metadata: ["session_id": "sk-raw-secret-value"]),
        row("r6", output: 10, prompt: 10, source: "misc", model: "meta-llama/Llama",
            metadata: ["session_id": "bad value with spaces"]),
        row("r7", output: 10, prompt: 10, source: "misc", model: "meta-llama/Llama",
            tags: ["task_id=tid-1"])
    ]
    litellm.replay(rows, at: clock)

    // --- opaque session/task capture ---
    check(litellm.reqs["r1"]!.session == "__MD_SESSION__", "metadata session id hashed deterministically")
    check(litellm.reqs["r2"]!.session == litellm.reqs["r1"]!.session, "identical ids hash identically")
    check(litellm.reqs["r3"]!.session == "__MD_HEADER__", "header session id captured")
    check(litellm.reqs["r4"]!.session == "__MD_TAG__", "tag session id captured")
    check(litellm.reqs["r5"]!.session == "__MD_SECRET__", "secret-looking id stored as digest")
    check(!litellm.reqs["r5"]!.session.contains("sk-"), "no raw secret material in session field")
    check(litellm.reqs["r6"]!.session.isEmpty, "unsafe id rejected")
    check(litellm.reqs["r7"]!.session == "__MD_TASK__", "task id via tag captured")

    // --- data.operations rollups (recent scoped proxy only) ---
    let ops = operationsStats(window: windowSpan(now: clock))
    let sessions = ops["sessions"] as! [[String: Any]]
    check(sessions.count == 5, "five distinct sessions tracked (got \(sessions.count))")
    let byName = Dictionary(uniqueKeysWithValues: sessions.map { ($0["name"] as! String, $0) })
    let s1 = byName["__MD_SESSION__"]
    check(s1 != nil, "merged session present")
    check((s1!["tokens"] as! Double) == 1200, "session tokens merged (got \(s1?["tokens"] ?? 0))")
    check((s1!["spend"] as! Double) == 0.75, "session spend merged")
    check((s1!["requests"] as! Int) == 2, "session request count merged")
    check((ops["lastSuccessEpoch"] as! Double) == clock.timeIntervalSince1970, "lastSuccessEpoch exported")

    let opModels = ops["models"] as! [[String: Any]]
    check(opModels.count == 3, "three models tracked (got \(opModels.count))")
    let mByName = Dictionary(uniqueKeysWithValues: opModels.map { ($0["name"] as! String, $0) })
    let cm = mByName["anthropic/claude-opus"]!
    check((cm["requests"] as! Int) == 1, "model request count")
    check((cm["avgLatency"] as! Double) == 60, "model avg latency")
    check((cm["p95Latency"] as! Double) == 60, "model p95 latency")
    near(cm["tokPerSec"] as! Double, 100.0 / 60.0, "model tokPerSec")
    near(cm["cachePct"] as! Double, 200.0 / 900.0 * 100.0, "model cachePct")

    // stats payload integration
    let statsPayload = try! JSONSerialization.jsonObject(with: Data(dashboardStatsJSON().utf8)) as! [String: Any]
    let integrated = statsPayload["operations"] as! [String: Any]
    check((integrated["sessions"] as! [[String: Any]]).count == 5, "data.operations.sessions wired")
    check((integrated["models"] as! [[String: Any]]).count == 3, "data.operations.models wired")
    check((integrated["lastSuccessEpoch"] as! Double) == clock.timeIntervalSince1970, "data.operations.lastSuccessEpoch wired")

    // --- P1 detail analytics ---
    func detailPayload(_ kind: String, _ name: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(dashboardDetailJSON(kind: kind, name: name).utf8)) as! [String: Any]
    }
    let a = detailPayload("app", "agent")["analytics"] as! [String: Any]
    near(a["input"] as! Double, 1000, "input tokens")
    near(a["output"] as! Double, 200, "output tokens")
    near(a["cached"] as! Double, 200, "cached tokens")
    near(a["uncached"] as! Double, 800, "uncached tokens")
    near(a["avgLatency"] as! Double, 60, "avg latency")
    near(a["p95Latency"] as! Double, 60, "p95 latency")
    near(a["costPerMillion"] as! Double, 625, "cost per million tokens")
    check((a["provider"] as! String) == "anthropic", "provider from top model namespace")
    check((a["gateway"] as! String) == "LiteLLM", "app detail rides the proxy")
    check((a["lastSuccessEpoch"] as! Double) == clock.timeIntervalSince1970, "lastSuccessEpoch in analytics")
    check((a["hourly"] as! [[String: Any]]).count == 24, "24 hourly buckets")
    check(a["subscriptionCost"] == nil, "subscription cost requires exact explicit mapping")

    // direct call pins the hourly window math at the fixture clock
    let matchedAgent = litellm.reqs.values.filter { $0.source == "agent" }.sorted { $0.end > $1.end }
    let pinned = detailAnalytics(kind: "app", name: "agent", matchedReqs: matchedAgent, isGateway: false, now: clock)
    let hourly = pinned["hourly"] as! [[String: Any]]
    near(hourly.reduce(0.0) { $0 + ($1["tokens"] as! Double) }, 1200, "hourly tokens in window")
    near(hourly.reduce(0.0) { $0 + ($1["spend"] as! Double) }, 0.75, "hourly spend in window")
    check(!(hourly.last!["date"] as! String).isEmpty, "hourly labels present")

    // gateway detail
    let ga = detailPayload("gateway", "Primary LiteLLM")["analytics"] as! [String: Any]
    check((ga["gateway"] as! String) == "Primary LiteLLM", "gateway detail names itself")
    near(ga["input"] as! Double, 1050, "gateway input totals")
    near(ga["output"] as! Double, 250, "gateway output totals")
    check((ga["provider"] as! String) == "anthropic", "gateway provider from top model")

    // exact explicit subscription mapping only (plan source == detail name verbatim,
    // active ledger entry named after the plan key verbatim, monthly, unprorated)
    let ledger = SubscriptionLedger.shared
    ledger.setEnabled(true)
    _ = ledger.addCustomSubscription(name: "Fix Suite", monthlyUSD: 42)
    let subAnalytics = detailPayload("app", "subapp")["analytics"] as! [String: Any]
    near(subAnalytics["subscriptionCost"] as! Double, 42, "explicit monthly subscription cost")
    func subCost(_ kind: String, _ name: String) -> Double? {
        (detailPayload(kind, name)["analytics"] as! [String: Any])["subscriptionCost"] as? Double
    }
    check(subCost("app", "agent") == nil, "ambiguous plan mapping yields no subscription cost")
    check(subCost("app", "agent3") == nil, "plan without an active entry yields no subscription cost")
    check(subCost("app", "otherapp") == nil, "unmapped detail yields no subscription cost")
    }
}

withApp { $0.runAnalyticsChecks() }

print("PASS: analytics extension offline checks (session capture, operations rollups, P1 analytics)")
'''

INSIGHTS = {
    "plans": {
        "Fix Suite": {"source": "subapp", "equivalentPerMillion": 4},
        "Ambiguous A": {"source": "agent", "equivalentPerMillion": 3},
        "Ambiguous B": {"source": "agent", "equivalentPerMillion": 3},
        "NoSub": {"source": "agent3", "equivalentPerMillion": 2},
    }
}


def main():
    fixture = (FIXTURE
               .replace("__MD_SESSION__", digest("sess-abc-1"))
               .replace("__MD_HEADER__", digest("hdr-sess-2"))
               .replace("__MD_TAG__", digest("tag-sess-3"))
               .replace("__MD_SECRET__", digest("sk-raw-secret-value"))
               .replace("__MD_TASK__", digest("tid-1"))
               .replace("__CLOCK_EPOCH__", str(int(time.time()) - 60)))
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        support = root / "Library/Application Support/TokenBurn"
        support.mkdir(parents=True)
        (support / "insights.json").write_text(json.dumps(INSIGHTS))
        (support / "empty.json").write_text("{}")
        src = (ROOT / "main.swift").read_text().split("// --export-csv <path>:")[0]
        (root / "main.swift").write_text(src + fixture)
        subprocess.run(["swiftc", "-swift-version", "5", "main.swift", "-o", "test"],
                       cwd=root, check=True, timeout=300)
        subprocess.run(["./test", str(root), "--once"], cwd=root, check=True, timeout=60,
                       env=dict(os.environ, TOKENBURN_HOME=tmp,
                                TOKENBURN_DEFAULTS_SUITE="tb.analytics." + str(os.getpid())))


if __name__ == "__main__":
    main()
