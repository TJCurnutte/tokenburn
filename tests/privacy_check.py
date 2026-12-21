#!/usr/bin/env python3
"""Privacy presentation mode: masked aliases/models/gateways across dashboard, popover, island, CSV."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


FIXTURE = r'''
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func near(_ value: Double, _ expected: Double, _ message: String, tolerance: Double = 1e-6) {
    check(abs(value - expected) <= tolerance, "\(message): got \(value), expected \(expected)")
}

let clock = Date()
let testDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func withApp(history: String = "empty.json", _ verify: (AppDelegate) -> Void) {
    let app = AppDelegate(history: HistoryStore(fileURL: testDir.appendingPathComponent(history)))
    app.item.isVisible = false
    defer { NSStatusBar.system.removeStatusItem(app.item) }
    verify(app)
}

func privacyRow(_ id: String, end: Date = clock.addingTimeInterval(-5), duration: Double = 60,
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

extension LiteLLMSource {
    func replay(_ rows: [[String: Any]], at now: Date, polledAt: Date? = nil) {
        ingest(rows, now: now)
        lastSuccess = polledAt ?? now
    }
    func privacyTestKeyInfo() {
        applyKeyInfoJSON([
            "info": [
                "spend": 42.0, "max_budget": 100.0, "team_id": "team-alpha",
                "model_spend": ["internal-model-x": 20.0],
                "model_max_budget": ["internal-model-x": 30.0]
            ]
        ])
    }
    func privacyTestError() {
        lastError = "Connection failed https://gw.example.com:4000/v1/models"
    }
}

extension WorkspaceInsights {
    func privacyTestWarning(_ text: String) {
        warnings = [text]
    }
    func privacyTestGateway() {
        gateways = ["prod-gateway": "Checking…"]
        gatewaySnapshots["prod-gateway"] = GatewaySnapshot(name: "prod-gateway", url: "https://gw.example.com:4000/v1", status: "Unavailable · check URL and key variable", spend: nil, maxBudget: nil, ok: false)
    }
}

extension AppDelegate {
    var privacyTestInsights: WorkspaceInsights { insights }
}

func clearPrivacyState() {
    Privacy.set(false)
    UserDefaults.standard.removeObject(forKey: "privacyLabels")
}

// Labels: deterministic per real value, kind-namespaced, reversible, persisted.
clearPrivacyState()
Privacy.set(true)
let secretAlias = "travis-branch-alias"
let modelAlias = "internal-model-x"
let appLabel = Privacy.label(.app, secretAlias)
check(appLabel == Privacy.label(.app, secretAlias), "label is stable per real value")
check(appLabel.hasPrefix("App "), "app labels use the App namespace")
check(Privacy.label(.model, modelAlias).hasPrefix("Model "), "model labels use the Model namespace")
check(Privacy.label(.app, "other-alias") != appLabel, "distinct reals mask distinctly")
check(Privacy.realValue(for: .app, label: appLabel) == secretAlias, "masked label resolves back to the real alias")
check(Privacy.realValue(for: .app, label: "unmasked-name") == nil, "unregistered labels do not resolve")
check((Config.defaults.dictionary(forKey: "privacyLabels") as? [String: String])?.values.contains(appLabel) == true,
      "labels persist to defaults so they survive relaunch")
// Re-derivation after wiping persisted state lands on the same hash-derived label.
UserDefaults.standard.removeObject(forKey: "privacyLabels")
check(Privacy.label(.app, secretAlias) == appLabel, "labels are hash-derived, not order-dependent")

// Stats/export payloads mask every identity while privacy mode is on.
clearPrivacyState()
withApp { app in
    let now = Date()
    app.litellm.replay([
        privacyRow("r1", end: now.addingTimeInterval(-2), duration: 5, output: 5000, spend: 0.02, source: secretAlias, model: modelAlias),
        privacyRow("r2", end: now.addingTimeInterval(-30), duration: 5, output: 2000, spend: 0.01, source: "gateway-only", model: "openai/other-model")
    ], at: now)
    app.litellm.privacyTestKeyInfo()
    app.litellm.privacyTestError()
    app.privacyTestInsights.privacyTestGateway()

    // Privacy off: real identities flow (documented existing behavior).
    let plain = app.dashboardStatsJSON()
    check(plain.contains(secretAlias), "privacy off keeps the real alias in stats")
    check(plain.contains(modelAlias), "privacy off keeps the real model in stats")

    Privacy.set(true)
    let stats = app.dashboardStatsJSON()
    check(!stats.contains(secretAlias), "stats JSON omits the real alias")
    check(!stats.contains(modelAlias), "stats JSON omits the real model name")
    check(!stats.contains("team-alpha"), "stats JSON omits the real team id")
    check(!stats.contains("gw.example.com"), "stats JSON omits the gateway host")
    check(!stats.contains("prod-gateway"), "stats JSON omits the gateway name")
    check(stats.contains(appLabel), "masked app label present in stats")
    check(stats.contains("Error hidden (privacy mode)"), "error text withheld in stats")
    check(stats.contains("Gateway "), "gateway label present in stats")

    guard let statsObj = (try? JSONSerialization.jsonObject(with: Data(stats.utf8))) as? [String: Any],
          let liveApps = statsObj["liveApps"] as? [[String: Any]], !liveApps.isEmpty,
          let maskedName = liveApps.first?["name"] as? String else {
        fputs("FAIL: stats liveApps missing\n", stderr)
        exit(1)
    }
    check(maskedName == appLabel, "drill-down label matches the masked stats label")

    // Drill-down by the masked label still matches the underlying alias and stays masked.
    let detail = app.dashboardDetailJSON(kind: "app", name: maskedName)
    check(!detail.contains(secretAlias) && !detail.contains(modelAlias), "detail JSON omits real identities")
    check(detail.contains(appLabel), "detail echoes the masked label")
    guard let detailObj = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any],
          (detailObj["recentRequestCount"] as? Int ?? 0) > 0 else {
        fputs("FAIL: masked drill-down did not resolve to the underlying alias\n", stderr)
        exit(1)
    }

    // Native deep links still pass real names; the response is masked but resolved.
    let realLinkDetail = app.dashboardDetailJSON(kind: "app", name: secretAlias)
    check((try? JSONSerialization.jsonObject(with: Data(realLinkDetail.utf8))) != nil, "real-name drill-down still decodes")
    check(!realLinkDetail.contains(modelAlias), "real-name drill-down response stays masked")

    // Gateway drill-down masks endpoint host and error text; real gateway names resolve.
    app.litellm.privacyTestError()   // re-arm: nothing mid-suite may clear the fixture error
    let gwLabel = Privacy.label(.gateway, "prod-gateway")
    let gwDetail = app.dashboardDetailJSON(kind: "gateway", name: gwLabel)
    check(!gwDetail.contains("gw.example.com") && !gwDetail.contains("prod-gateway"), "gateway detail omits host and name")
    check(!gwDetail.contains("Unavailable · check URL and key variable"), "gateway detail masks the raw gateway status error")
    guard let gwObj = (try? JSONSerialization.jsonObject(with: Data(gwDetail.utf8))) as? [String: Any],
          let gwEndpoint = gwObj["endpoint"] as? String,
          let gwLastError = gwObj["lastError"] as? String else {
        fputs("FAIL: gateway detail missing endpoint/error\n", stderr)
        exit(1)
    }
    check(gwEndpoint.hasPrefix("https://•••") && gwEndpoint.hasSuffix("/v1"), "gateway detail keeps scheme and path, masks host")
    check(gwLastError == "Error hidden (privacy mode)", "gateway detail withholds error text")
    let primary = app.dashboardDetailJSON(kind: "gateway", name: "Primary LiteLLM")
    guard let primaryObj = (try? JSONSerialization.jsonObject(with: Data(primary.utf8))) as? [String: Any],
          let primaryEndpoint = primaryObj["endpoint"] as? String,
          let primaryError = primaryObj["lastError"] as? String else {
        fputs("FAIL: primary gateway detail missing endpoint/error\n", stderr)
        exit(1)
    }
    check(primaryEndpoint.contains("•••"), "primary gateway drill-down masks its host too")
    check(primaryError == "Error hidden (privacy mode)", "primary gateway detail withholds litellm error text")

    clearPrivacyState()
}

// CSV export masks per-model column labels, keeps the numbers aligned.
clearPrivacyState()
do {
    let day = HistoryStore.dayKey.string(from: Date())
    let record = "{\"tokens\":100,\"spend\":1.0,\"requests\":2," +
        "\"bySource\":{\"\(secretAlias)\":{\"t\":100,\"s\":1.0}}," +
        "\"models\":[[\"\(modelAlias)\",1.0,100]]}"
    let url = testDir.appendingPathComponent("models.json")
    try Data("{\"\(day)\":\(record)}".utf8).write(to: url)
    withApp(history: "models.json") { app in
        let plain = app.history.csvDocument()
        check(plain.contains(modelAlias + " spend"), "privacy off keeps real model columns in CSV")
        Privacy.set(true)
        let csv = app.history.csvDocument()
        check(!csv.contains(modelAlias), "CSV omits real model names")
        check(csv.contains("Model "), "CSV uses masked model columns")
        check(csv.components(separatedBy: "\r\n").dropFirst(2).first?.components(separatedBy: ",").count == 6,
              "masked CSV keeps the same column count")
        check(csv.contains(",1.000000"), "masked CSV preserves the per-model value")
        clearPrivacyState()
    }
}

// Popover, Dynamic Island and tooltip surfaces mask through the same engine.
clearPrivacyState()
withApp(history: "models.json") { app in
    let now = Date()
    app.litellm.replay([
        privacyRow("r1", end: now.addingTimeInterval(-2), duration: 5, output: 5000, spend: 0.02, source: secretAlias, model: modelAlias)
    ], at: now)
    app.litellm.privacyTestKeyInfo()
    Privacy.set(true)
    let rates = app.refresh(window: app.windowSpan(now: now), uptime: 10)
    let display = app.popoverDisplay(rates)
    check(!display.models.contains { $0.name.contains(modelAlias) }, "popover model rows are masked")
    check(!display.detailText.contains(secretAlias), "popover detail line masks the top alias")
    check(!display.models.isEmpty, "popover still ranks models")
    let tooltip = display.statusTooltip
    check(!tooltip.contains("gw.example.com"), "status tooltip masks the proxy host")
    check(!tooltip.contains("Connection failed"), "status tooltip withholds error text")
    let island = NotchIslandController.state(from: display)
    for row in island.apps {
        check(!row.name.contains(secretAlias), "island rows mask aliases")
    }
    if let islandApp = island.app {
        check(!islandApp.contains(secretAlias), "island primary app is masked")
    }

    clearPrivacyState()
}

// Served page bakes the privacy state so a refresh never flashes real labels.
clearPrivacyState()
check(DashboardServer.page(for: TBTheme.stored).contains("data-tb-privacy=\"0\""), "page defaults to unmasked")
Privacy.set(true)
check(DashboardServer.page(for: TBTheme.stored).contains("data-tb-privacy=\"1\""), "page serves pre-masked while on")
check(DashboardServer.page(for: .litellmLight).contains("data-tb-privacy=\"1\""), "every theme variant carries the attribute")
clearPrivacyState()

check(Privacy.redact("plain text") == "plain text", "redact leaves unregistered text alone")

print("PASS: privacy mode masks dashboard payloads, exports, popover and island while preserving drill-down")
'''

if __name__ == "__main__":
    source = Path(__file__).resolve().parents[1] / "main.swift"
    declarations, marker, _ = source.read_text().partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate the production declarations from the app launcher")
    with TemporaryDirectory(prefix="tokenburn-privacy-") as directory:
        test = Path(directory) / "main.swift"
        binary = Path(directory) / "privacy-check"
        test.write_text(declarations + "\n" + FIXTURE)
        subprocess.run(["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", str(binary), str(test)], check=True, timeout=600)
        subprocess.run([str(binary), directory, "--once"], check=True, timeout=60)
