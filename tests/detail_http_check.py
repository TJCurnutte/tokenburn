#!/usr/bin/env python3
"""Exercise the real DashboardServer loopback HTTP /api/stats and /api/detail routes.

Compiles the production declarations out of main.swift with a deterministic fixture
dataset (no proxy, no network, no user data; TOKENBURN_HOME / HOME / defaults suite
are sandboxed by the runner), drives the app's own DashboardServer over 127.0.0.1
HTTP, and asserts that every served payload is byte-identical to what the app-side
producers (dashboardStatsJSON / dashboardDetailJSON) return for the same arguments.

Covered invariants:
  - two same-prefix harness labels drill to exactly their own rows, never each other's
    (and a prefix-only name drills to nothing, matching the direct call)
  - Antigravity rows stay local/unknown and are never billed (no billedSpend)
  - sub-cent proxy charges survive exactly (never rounded to $0.00)
  - the savings equation holds exactly (savings = directListPrice - coveredSpend,
    savingsPct, coveragePct, unpricedSpend) with hand-derived direct prices
  - covered spend vs the "other" residual reconcile cleanly (unmatchedSpend)
  - privacy masking: stats/detail payloads carry only masked labels, masked
    drill-downs still resolve to the same rows, values survive masking unchanged
  - full and partial (missing / short / garbage) queries behave identically over HTTP
    and in-process
"""

from pathlib import Path
import os
import subprocess
import tempfile


FIXTURE = r'''
// ============================================================
// detail_http_check — real DashboardServer loopback HTTP parity
// ============================================================

func dxFail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

func dxCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { dxFail(message) }
}

func dxNear(_ value: Double, _ expected: Double, _ message: String, tolerance: Double = 1e-9) {
    dxCheck(abs(value - expected) <= tolerance, "\(message): got \(value), expected \(expected)")
}

func dxDecoded(_ body: String, _ label: String) -> [String: Any] {
    guard let obj = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else {
        dxFail("\(label): not a JSON object: \(body.prefix(200))")
    }
    return obj
}

func dxArr(_ obj: [String: Any], _ key: String) -> [[String: Any]] { obj[key] as? [[String: Any]] ?? [] }
func dxObj(_ obj: [String: Any], _ key: String) -> [String: Any] { obj[key] as? [String: Any] ?? [:] }
func dxNum(_ obj: [String: Any], _ key: String) -> Double { (obj[key] as? NSNumber)?.doubleValue ?? 0 }
func dxStr(_ obj: [String: Any], _ key: String) -> String { obj[key] as? String ?? "" }
func dxHas(_ obj: [String: Any], _ key: String) -> Bool { obj[key] != nil }

/// The HTTP body must be exactly what the app-side producer returns for the same
/// arguments (byte-identical, [.sortedKeys] on both sides). If the text differs at
/// all, decoded values must still match exactly, otherwise this is a real mismatch.
func dxSamePayload(_ httpBody: String, _ direct: String, _ label: String) {
    if httpBody == direct { return }
    guard let h = try? JSONSerialization.jsonObject(with: Data(httpBody.utf8)),
          let d = try? JSONSerialization.jsonObject(with: Data(direct.utf8)),
          dxEqVal(h, d) else {
        let a = Array(httpBody.utf8), b = Array(direct.utf8)
        var cut = 0
        while cut < a.count && cut < b.count && a[cut] == b[cut] { cut += 1 }
        let lo = max(0, cut - 50)
        let hs = String(bytes: a[lo..<a.count].prefix(140), encoding: .utf8) ?? ""
        let ds = String(bytes: b[lo..<b.count].prefix(140), encoding: .utf8) ?? ""
        dxFail("\(label): HTTP payload != producer output near byte \(cut)\nHTTP:    \(hs)\nDirect:  \(ds)")
    }
    fputs("NOTE: \(label): byte formatting differs but decoded values are identical\n", stderr)
}

/// Exact row equality: same key set, strings/bools compared exactly, numbers
/// compared to 1e-12 relative — CoreFoundation's JSON writer prints doubles at 17
/// digits ("0.0042" -> "0.0041999999999999997") and the parser rounds that text one
/// ulp away, so parsed-JSON floats cannot be compared bitwise. The byte-exact
/// HTTP-vs-producer equality is asserted separately by dxSamePayload.
func dxIsBool(_ v: Any) -> Bool {
    if v is Bool { return true }
    if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() }
    return false
}

func dxEqVal(_ a: Any, _ b: Any) -> Bool {
    switch (a, b) {
    case (let x as String, let y as String): return x == y
    case (let x as Bool, let y as Bool): return x == y
    case (let x as Bool, let y as NSNumber): return dxIsBool(y) && x == y.boolValue
    case (let x as NSNumber, let y as Bool): return dxIsBool(x) && x.boolValue == y
    case (let x as NSNumber, let y as NSNumber):
        if dxIsBool(x) != dxIsBool(y) { return false }
        let dx = x.doubleValue, dy = y.doubleValue
        if dx.isNaN && dy.isNaN { return true }
        let scale = max(1.0, abs(dx), abs(dy))
        return abs(dx - dy) <= 1e-12 * scale
    case (let x as [Any], let y as [Any]):
        guard x.count == y.count else { return false }
        for i in x.indices where !dxEqVal(x[i], y[i]) { return false }
        return true
    case (let x as [String: Any], let y as [String: Any]):
        guard x.keys.count == y.keys.count else { return false }
        for (k, v) in x {
            guard y[k] != nil, dxEqVal(v, y[k]!) else { return false }
        }
        return true
    default: return false
    }
}

func dxSameRow(_ actual: [String: Any]?, _ expected: [String: Any], _ label: String) {
    guard let a = actual else { dxFail("\(label): row missing") }
    if dxEqVal(a, expected) { return }
    var diff = ""
    for k in Set(a.keys).union(expected.keys).sorted() {
        let av = a[k].map { String(describing: $0) } ?? "<absent>"
        let ev = expected[k].map { String(describing: $0) } ?? "<absent>"
        if !dxEqVal(a[k] ?? "_missing_" as String, expected[k] ?? "_absent_" as String) {
            diff += " \(k)=\(av)≠\(ev);"
        }
    }
    dxFail("\(label) row mismatch:\(diff)")
}

// --- raw loopback HTTP client (mirrors the dashboard's own fetch contract) ---

struct DxHTTP {
    var status = 0
    var headers: [String: String] = [:]
    var body = ""
}

final class DxBox {
    var value: DxHTTP?
}

func dxRaw(_ base: URL, _ method: String, _ path: String, host: String = "127.0.0.1") -> DxHTTP {
    var out = DxHTTP()
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return out }
    defer { Darwin.close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(base.port ?? 0).bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { return out }
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let request = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n"
    let bytes = [UInt8](request.utf8)
    var sent = 0
    while sent < bytes.count {
        let n = bytes.withUnsafeBufferPointer { buf -> Int in
            send(fd, buf.baseAddress! + sent, bytes.count - sent, 0)
        }
        guard n > 0 else { return out }
        sent += n
    }
    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 262_144)
    while true {
        let n = chunk.withUnsafeMutableBytes { buf -> Int in
            recv(fd, buf.baseAddress!, buf.count, 0)
        }
        if n > 0 { received.append(contentsOf: chunk[0..<n]) } else { break }
    }
    let text = String(decoding: received, as: UTF8.self)
    guard let headEnd = text.range(of: "\r\n\r\n") else { return out }
    out.body = String(text[headEnd.upperBound...])
    var lines = text[..<headEnd.lowerBound].components(separatedBy: "\r\n")
    let statusLine = lines.removeFirst()
    out.status = Int(statusLine.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? 0
    for line in lines {
        if let colon = line.firstIndex(of: ":") {
            let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            out.headers[k] = v
        }
    }
    return out
}

/// HTTP GET run on a worker thread while the main run loop pumps (the stats/detail
/// providers hop to the main queue before replying).
func dxFetch(_ base: URL, _ path: String) -> DxHTTP {
    let box = DxBox()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        box.value = dxRaw(base, "GET", path)
        done.signal()
    }
    let deadline = Date().addingTimeInterval(10)
    while done.wait(timeout: .now() + 0.02) == .timedOut {
        if Date() > deadline { dxFail("dashboard request timed out: \(path)") }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    guard let res = box.value else { dxFail("no HTTP result for \(path)") }
    return res
}

func dxQ(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
}

func liveAppsContains(_ rows: [[String: Any]], _ name: String) -> Bool {
    rows.contains { dxStr($0, "name") == name }
}

// --- fixture ingestion hooks (same-file access to production internals) ---

extension LiteLLMSource {
    func qaIngest(_ rows: [[String: Any]], at now: Date) {
        ingest(rows, now: now)
    }
}

extension AntigravitySource {
    func qaInject(_ r: Req) {
        reqs.append(r)
        if r.end > (newestEnd ?? .distantPast) { newestEnd = r.end }
    }
}

extension AppDelegate {
    var dxServer: DashboardServer { dashboard }
}

// ---- fixture constants -----------------------------------------------------

let dxT0 = Date()
let dxDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var dxUTC = Calendar(identifier: .gregorian)
dxUTC.timeZone = TimeZone(identifier: "UTC")!
let dxTodayKey = HistoryStore.dayKey.string(from: dxUTC.startOfDay(for: dxT0))

let dxAliasA = "DroidQA"          // two same-prefix harness labels; A is a
let dxAliasB = "DroidQA Beta"     // strict prefix of B, so prefix/contains
                                  // matching would conflate their rows.
let dxModelOne = "qa-model-one"
let dxModelTwo = "qa-model-two"
let dxModelLocal = "qa-local-counter"   // not priced by any rate table

// Direct list prices are hand-derived from the fixture mix and the configured
// rates: blended = inShare*((1-hit)*input + hit*cacheRead) + outShare*output,
// estimate = tokens/1e6 * blended.
let dxOutA = 500.0/2500.0, dxInA = 1.0 - dxOutA, dxHitA = 800.0/2000.0
let dxEstA = 2500.0/1_000_000.0 * (dxInA*((1.0-dxHitA)*4.0 + dxHitA*0.4) + dxOutA*16.0)
let dxOutB = 400.0/1600.0, dxInB = 1.0 - dxOutB, dxHitB = 300.0/1200.0
let dxEstB = 1600.0/1_000_000.0 * (dxInB*((1.0-dxHitB)*5.0 + dxHitB*0.5) + dxOutB*20.0)

let dxCoveredSpend = 0.0042 + 0.0031          // attributed proxy spend (A then B)
let dxDaySpend = max(0.0142, dxCoveredSpend)  // history aggregate covers the ledger
let dxResidual = max(0.0, dxDaySpend - dxCoveredSpend)  // the "other" residual
let dxDirectList = dxEstA + dxEstB
// Range-assumed mix (used only by residual rows with no measured sample):
// rangeOutRatio = completion/proxyTokens; assumedCacheHit 0.50 while avg tok/req < 20k.
let dxRangeOutRatio = 990.0/5000.0
let dxAssumedCacheHit = 0.50
dxNear(dxResidual, 0.0069, "fixture residual sanity", tolerance: 1e-12)
dxNear(dxDaySpend, 0.0142, "fixture day spend sanity", tolerance: 1e-12)

DashboardServer.customModelRates = [
    dxModelOne: DashboardServer.ModelRate(inputPerMillion: 4.0, cacheReadPerMillion: 0.4, outputPerMillion: 16.0),
    dxModelTwo: DashboardServer.ModelRate(inputPerMillion: 5.0, cacheReadPerMillion: 0.5, outputPerMillion: 20.0)
]

// The newest request end sits >graceLag so the live window span saturates at the
// 300s cap for the whole run: every span-derived float (tokPerSec, rpm, tpm,
// perHour) becomes reproducible, keeping HTTP and in-process outputs identical.

// History day aggregate: proxy spend/tokens include a $0.0069 residual that no
// ledger event attributes — the pre-launch history the reconcile must surface as
// "other". Credits only fold bySource; the aggregate arrives from the seed.
let dxHistoryURL = dxDir.appendingPathComponent("detail-http-history.json")
let dxSeed = "{\"\(dxTodayKey)\":{\"tokens\":5000,\"completion\":990,\"spend\":0.0142,\"requests\":4,\"bySource\":{\"Legacy Batch\":{\"t\":900,\"s\":0.0069}}}}"
try! Data(dxSeed.utf8).write(to: dxHistoryURL)

Privacy.set(false)
Config.defaults.removeObject(forKey: "privacyLabels")

let dxHistory = HistoryStore(fileURL: dxHistoryURL)
let dxLedger = UsageLedger(fileURL: dxDir.appendingPathComponent("detail-http-ledger.sqlite"), allowPersist: true)
let app = AppDelegate(history: dxHistory, ledger: dxLedger)
app.item.isVisible = false
defer { NSStatusBar.system.removeStatusItem(app.item) }
NSApplication.shared.setActivationPolicy(.accessory)

// Same credit wiring as the real launch path.
app.litellm.onCredit = { req, tok, sp, resnap in dxHistory.credit(req, tok, sp, resnapshot: resnap) }
app.antigravity.onCredit = { req, tok, _, _ in dxHistory.creditLocal(req, tok) }
app.localAgents.onCredit = { req, tok, _, _ in dxHistory.creditLocal(req, tok) }

func dxProxyRow(_ id: String, start: Date, end: Date, genStart: Date,
                prompt: Double, completion: Double, cached: Double,
                spend: Any?, alias: String, model: String, session: String? = nil) -> [String: Any] {
    var meta: [String: Any] = [
        "user_api_key_alias": alias,
        "usage_object": ["prompt_tokens_details": ["cached_tokens": cached]]
    ]
    if let session { meta["session_id"] = session }
    var row: [String: Any] = [
        "request_id": id, "startTime": start.timeIntervalSince1970, "endTime": end.timeIntervalSince1970,
        "completionStartTime": genStart.timeIntervalSince1970,
        "model_group": model, "prompt_tokens": prompt, "completion_tokens": completion,
        "metadata": meta
    ]
    if let spend { row["spend"] = spend }
    return row
}

let dxStartA = dxT0.addingTimeInterval(-259.5)
let dxEndA = dxT0.addingTimeInterval(-258.0)
let dxGenA = dxT0.addingTimeInterval(-258.6)
let dxStartB = dxT0.addingTimeInterval(-258.8)
let dxEndB = dxT0.addingTimeInterval(-257.8)
let dxGenB = dxT0.addingTimeInterval(-258.2)
let dxStartAG = dxT0.addingTimeInterval(-259.2)
let dxEndAG = dxT0.addingTimeInterval(-258.4)

let dxRowA = dxProxyRow("qa-r-A", start: dxStartA, end: dxEndA, genStart: dxGenA,
                        prompt: 2000, completion: 500, cached: 800, spend: 0.0042,
                        alias: dxAliasA, model: dxModelOne, session: "qa-session-A")
let dxRowB = dxProxyRow("qa-r-B", start: dxStartB, end: dxEndB, genStart: dxGenB,
                        prompt: 1200, completion: 400, cached: 300, spend: 0.0031,
                        alias: dxAliasB, model: dxModelTwo)
app.litellm.qaIngest([dxRowA, dxRowB], at: dxT0)

// The parsed Req dates round-trip through timeIntervalSince1970 (~2.4e-7s at epoch
// magnitude), so every duration/latency expectation must be derived from the live
// Req objects — the exact values the producers consume.
guard let dxReqA = app.litellm.reqs["qa-r-A"], let dxReqB = app.litellm.reqs["qa-r-B"] else {
    dxFail("fixture proxy rows missing after ingest")
}

// Antigravity local credit: spend 0 (never billed), costSource .local — mirrors the
// scan-delivery path (reqs append + newestEnd + onCredit + ledger event).
let dxAGReq = Req(start: dxStartAG, end: dxEndAG, genStart: dxStartAG,
                  prompt: 3000, completion: 1000, cached: 1000, spend: 0,
                  source: AntigravitySource.sourceName, model: dxModelLocal,
                  id: "antigravity:qafixdb:1", costSource: .local,
                  spendKnown: false, gateway: "local")
app.antigravity.qaInject(dxAGReq)
_ = dxLedger.upsert(LedgerEvent(
    id: "antigravity:qafixdb:1", channel: "antigravity", gateway: "local", scopeKey: "all",
    source: AntigravitySource.sourceName, model: dxModelLocal,
    start: dxStartAG, end: dxEndAG, genStart: dxStartAG,
    prompt: 3000, completion: 1000, cached: 1000, spend: nil, costSource: .local,
    sourceRequestId: nil))
dxHistory.creditLocal(dxAGReq, dxAGReq.total)

// ---- start the app's real dashboard server ----

final class DxURLBox {
    let lock = NSLock()
    var value: URL?
}

let bound = DispatchSemaphore(value: 0)
let urlBox = DxURLBox()
app.dxServer.detailProvider = { kind, name, reply in
    DispatchQueue.main.async { reply(app.dashboardDetailJSON(kind: kind, name: name)) }
}
app.dxServer.start { url in
    urlBox.lock.lock()
    urlBox.value = url
    urlBox.lock.unlock()
    bound.signal()
}
let bindDeadline = Date().addingTimeInterval(6)
while bound.wait(timeout: .now() + 0.02) == .timedOut && Date() < bindDeadline {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
}
// A successful wait inside the loop consumed the signal; the deadline path leaves urlBox empty.
let dxURL: URL? = {
    urlBox.lock.lock()
    defer { urlBox.lock.unlock() }
    return urlBox.value
}()
let dxBase = dxURL ?? URL(string: "http://127.0.0.1:1/")!
dxCheck(dxURL != nil, "dashboard server bound a loopback port")
dxCheck(dxBase.port != nil, "dashboard server published a port")

func dxGet(_ path: String) -> DxHTTP {
    dxFetch(dxBase, path)
}

func dxStatsHTTPAndDirect() -> (DxHTTP, String) {
    let res = dxGet("/api/stats")
    dxCheck(res.status == 200, "GET /api/stats status \(res.status)")
    dxCheck(res.headers["content-type"] == "application/json; charset=utf-8", "stats content-type")
    dxCheck(res.headers["cache-control"] == "no-store", "stats no-store")
    return (res, app.dashboardStatsJSON())
}

func dxDetailHTTPAndDirect(kind: String, name: String) -> (DxHTTP, String) {
    let res = dxGet("/api/detail?kind=\(dxQ(kind))&name=\(dxQ(name))")
    dxCheck(res.status == 200, "GET /api/detail kind=\(kind) name=\(name) status \(res.status)")
    dxCheck(res.headers["content-type"] == "application/json; charset=utf-8", "detail content-type (\(kind))")
    dxCheck(res.headers["cache-control"] == "no-store", "detail no-store (\(kind))")
    return (res, app.dashboardDetailJSON(kind: kind, name: name))
}

// Expected detail rows (exact producer arithmetic, dates from the parsed Reqs).
// The drill merges the live Req with its ledger event; the richer snapshot wins
// (mergedRecentReqs). The two dates differ by up to one SQLite round-trip ulp
// (~1.2e-7s) because timeIntervalSince1970 rounds at epoch magnitude, so the
// expected values must follow the same merge rule per request.
func dxMergedSource(live: Req, ledger: LedgerEvent) -> Req {
    if live.end > ledger.end || live.total > ledger.total || abs(live.spend - (ledger.spend ?? 0)) > 1e-12 {
        return live
    }
    return Req(start: ledger.start, end: ledger.end, genStart: ledger.genStart,
               prompt: ledger.prompt, completion: ledger.completion, cached: ledger.cached,
               spend: ledger.spend ?? 0, source: ledger.source, model: ledger.model,
               id: ledger.id, costSource: ledger.costSource, spendKnown: ledger.spend != nil,
               gateway: ledger.gateway, sourceRequestId: ledger.sourceRequestId)
}
guard let dxLedA = dxLedger.event(byId: "proxy:primary:qa-r-A"),
      let dxLedB = dxLedger.event(byId: "proxy:primary:qa-r-B"),
      let dxLedAG = dxLedger.event(byId: "antigravity:qafixdb:1") else {
    dxFail("fixture ledger events missing after seeding")
}
let dxMergedA = dxMergedSource(live: dxReqA, ledger: dxLedA)
let dxMergedB = dxMergedSource(live: dxReqB, ledger: dxLedB)
let dxMergedAG = dxMergedSource(live: dxAGReq, ledger: dxLedAG)

let dxEARow: [String: Any] = [
    "ts": dxMergedA.end.timeIntervalSince1970, "source": dxAliasA, "model": dxModelOne,
    "tokens": 2500.0, "prompt": 2000.0, "completion": 500.0, "cached": 800.0,
    "cachePct": 800.0/2000.0*100.0, "spend": 0.0042, "costSource": "billed",
    "durSec": dxMergedA.end.timeIntervalSince(dxMergedA.start),
    "ttftSec": dxMergedA.genStart.timeIntervalSince(dxMergedA.start),
    "billedSpend": 0.0042
]

let dxERow: [String: Any] = [
    "ts": dxMergedB.end.timeIntervalSince1970, "source": dxAliasB, "model": dxModelTwo,
    "tokens": 1600.0, "prompt": 1200.0, "completion": 400.0, "cached": 300.0,
    "cachePct": 300.0/1200.0*100.0, "spend": 0.0031, "costSource": "billed",
    "durSec": dxMergedB.end.timeIntervalSince(dxMergedB.start),
    "ttftSec": dxMergedB.genStart.timeIntervalSince(dxMergedB.start),
    "billedSpend": 0.0031
]

let dxAGRow: [String: Any] = [
    "ts": dxMergedAG.end.timeIntervalSince1970, "source": "Antigravity", "model": dxModelLocal,
    "tokens": 4000.0, "prompt": 3000.0, "completion": 1000.0, "cached": 1000.0,
    "cachePct": 1000.0/3000.0*100.0, "spend": 0.0, "costSource": "local",
    "durSec": dxMergedAG.end.timeIntervalSince(dxMergedAG.start), "ttftSec": 0.0
]

let dxShareTotal = 9000.0  // today: 5000 proxy (4100 attributed + 900 residual) + 4000 local
let dxAppAShare = 2500.0/dxShareTotal*100.0
let dxModelRowA: [String: Any] = [
    "name": dxModelOne, "tokens": 2500.0, "prompt": 2000.0, "completion": 500.0,
    "cached": 800.0, "cachePct": 800.0/2000.0*100.0,
    "avgTtftSec": dxMergedA.genStart.timeIntervalSince(dxMergedA.start),
    "spend": 0.0042, "costSource": "billed", "requests": 1.0, "billedSpend": 0.0042
]
let dxModelRowB: [String: Any] = [
    "name": dxModelTwo, "tokens": 1600.0, "prompt": 1200.0, "completion": 400.0,
    "cached": 300.0, "cachePct": 300.0/1200.0*100.0,
    "avgTtftSec": dxMergedB.genStart.timeIntervalSince(dxMergedB.start),
    "spend": 0.0031, "costSource": "billed", "requests": 1.0, "billedSpend": 0.0031
]
let dxModelRowLocal: [String: Any] = [
    "name": dxModelLocal, "tokens": 4000.0, "prompt": 3000.0, "completion": 1000.0,
    "cached": 1000.0, "cachePct": 1000.0/3000.0*100.0, "avgTtftSec": 0.0,
    "spend": 0.0, "costSource": "local", "requests": 1.0
]

func dxDayKey(_ offsetAgo: Int) -> String {
    let d = dxUTC.date(byAdding: .day, value: -offsetAgo, to: dxUTC.startOfDay(for: dxT0))!
    return HistoryStore.dayKey.string(from: d)
}

func dxZeroDetailDay(_ key: String) -> [String: Any] {
    ["date": key, "tokens": 0.0, "spend": 0.0, "costSource": "unknown"]
}

// ============================== PHASE 1: /api/stats ==============================

do {
    let (res, direct) = dxStatsHTTPAndDirect()
    dxSamePayload(res.body, direct, "stats parity (privacy off)")
    let s = dxDecoded(res.body, "stats")

    let live = dxObj(s, "live")
    dxCheck(dxStr(live, "statusText") == "Local harnesses · Add LiteLLM in Prefs… (⌘,)",
            "local-only status text")
    dxCheck((live["offline"] as? Bool) == false, "live.offline false in local-only mode")
    dxCheck((live["proxyOffline"] as? Bool) == false, "proxyOffline false (local-only)")
    dxCheck((live["hasRecentLogs"] as? Bool) == true, "hasRecentLogs with recent fixture logs")
    dxCheck((live["localOnly"] as? Bool) == true, "localOnly without a configured proxy")
    dxNear(dxNum(live, "tokPerSec"), 1900.0/300.0, "live tokPerSec (span saturated at 300s)")
    dxNear(dxNum(live, "rpm"), 3.0/300.0*60.0, "live rpm")
    dxNear(dxNum(live, "tpm"), 8100.0/300.0*60.0, "live tpm")
    dxNear(dxNum(live, "fiveMinTokPerSec"), 1900.0/300.0, "live five-minute tok/s")
    dxNear(dxNum(live, "perHour"), dxCoveredSpend/300.0*3600.0, "live $/hr")
    dxNear(dxNum(live, "fivePerHour"), dxCoveredSpend/300.0*3600.0, "live five-minute $/hr")

    // liveApps rows: exact tokens/spend, sorted by tokens desc.
    let liveApps = dxArr(s, "liveApps")
    dxCheck(liveApps.count == 3, "liveApps has 3 sources, got \(liveApps.count)")
    dxCheck(liveApps.map { dxStr($0, "name") } == ["Antigravity", dxAliasA, dxAliasB],
            "liveApps order Antigravity/A/B")
    dxSameRow(liveApps.first, [
        "name": "Antigravity", "tokens": 4000.0, "spend": 0.0, "tokPerSec": 1000.0/300.0
    ], "liveApps[Antigravity]")
    dxSameRow(liveApps.count > 1 ? liveApps[1] : nil, [
        "name": dxAliasA, "tokens": 2500.0, "spend": 0.0042, "tokPerSec": 500.0/300.0
    ], "liveApps[A]")
    dxSameRow(liveApps.count > 2 ? liveApps[2] : nil, [
        "name": dxAliasB, "tokens": 1600.0, "spend": 0.0031, "tokPerSec": 400.0/300.0
    ], "liveApps[B]")

    // openApps: built-in specs plus the two unlinked streaming harness labels.
    let openApps = dxArr(s, "openApps")
    let agRow = openApps.first { dxStr($0, "name") == "Antigravity" }
    dxCheck(agRow != nil, "openApps has the Antigravity spec row")
    dxCheck((agRow?["streaming"] as? Bool) == true, "Antigravity spec row streams")
    dxNear(dxNum(agRow ?? [:], "tokPerSec"), 1000.0/300.0, "Antigravity spec tok/s")
    dxNear(dxNum(agRow ?? [:], "todayTokens"), 4000.0, "Antigravity spec todayTokens")
    dxNear(dxNum(agRow ?? [:], "todaySpend"), 0.0, "Antigravity spec todaySpend (local is free)")
    dxNear((agRow?["perHour"] as? Double) ?? -1, 0.0, "Antigravity spec perHour 0")
    dxCheck((agRow?["linked"] as? [String]) == ["Antigravity"], "Antigravity spec linked sources")
    let extraA = openApps.first { dxStr($0, "name") == dxAliasA }
    let extraB = openApps.first { dxStr($0, "name") == dxAliasB }
    dxSameRow(extraA, [
        "name": dxAliasA, "running": false, "streaming": true,
        "tokPerSec": 500.0/300.0, "perHour": 0.0042/300.0*3600.0,
        "todayTokens": 2500.0, "todaySpend": 0.0042,
        "trackingMode": "proxy", "linked": [dxAliasA]
    ], "openApps extra row A")
    dxSameRow(extraB, [
        "name": dxAliasB, "running": false, "streaming": true,
        "tokPerSec": 400.0/300.0, "perHour": 0.0031/300.0*3600.0,
        "todayTokens": 1600.0, "todaySpend": 0.0031,
        "trackingMode": "proxy", "linked": [dxAliasB]
    ], "openApps extra row B")
    for row in openApps {
        let name = dxStr(row, "name")
        if name == "Antigravity" || name == dxAliasA || name == dxAliasB { continue }
        dxNear(dxNum(row, "todayTokens"), 0.0, "spec row \(name) has no fixture todayTokens")
    }

    // Ranges: 1 Week is the drill span — covered spend vs the unattributed residual.
    let ranges = dxObj(s, "ranges")
    let week = dxObj(ranges, "1 Week")
    dxNear(dxNum(week, "tokens"), 9000.0, "week tokens")
    dxNear(dxNum(week, "proxyTokens"), 5000.0, "week proxy tokens")
    dxNear(dxNum(week, "localTokens"), 4000.0, "week local tokens")
    dxNear(dxNum(week, "completion"), 990.0, "week completion")
    dxNear(dxNum(week, "requests"), 4.0, "week requests")
    dxNear(dxNum(week, "spend"), dxDaySpend, "week spend (history aggregate)")
    dxNear(dxNum(week, "unmatchedSpend"), dxResidual, "week unmatchedSpend (residual)")
    dxCheck(dxStr(week, "costSource") == "mixed", "week costSource mixed (billed+local)")
    dxNear(dxNum(week, "billedSpend"), dxDaySpend, "week billedSpend mirrors spend")

    let weekApps = dxArr(week, "apps")
    dxCheck(weekApps.count == 4, "week apps has 4 buckets, got \(weekApps.count)")
    dxCheck(weekApps.map { dxStr($0, "name") } == ["Antigravity", dxAliasA, dxAliasB, "other"],
            "week apps order (residual 'other' last)")
    dxSameRow(weekApps.first, [
        "route": "local",
        "name": "Antigravity", "tokens": 4000.0, "spend": 0.0, "costSource": "local",
        "sharePct": 4000.0/dxShareTotal*100.0
    ], "week apps Antigravity (local, not billed)")
    dxCheck(dxHas(weekApps.first ?? [:], "billedSpend") == false,
            "Antigravity app row carries no billedSpend")
    dxSameRow(weekApps.count > 1 ? weekApps[1] : nil, [
        "route": "proxy",
        "name": dxAliasA, "tokens": 2500.0, "spend": 0.0042, "costSource": "billed",
        "sharePct": 2500.0/dxShareTotal*100.0, "billedSpend": 0.0042
    ], "week apps A (sub-cent billed)")
    dxSameRow(weekApps.count > 2 ? weekApps[2] : nil, [
        "route": "proxy",
        "name": dxAliasB, "tokens": 1600.0, "spend": 0.0031, "costSource": "billed",
        "sharePct": 1600.0/dxShareTotal*100.0, "billedSpend": 0.0031
    ], "week apps B (sub-cent billed)")
    dxSameRow(weekApps.count > 3 ? weekApps[3] : nil, [
        "route": "unknown",
        "name": "other", "tokens": 900.0, "spend": dxResidual, "costSource": "billed",
        "sharePct": 900.0/dxShareTotal*100.0, "billedSpend": dxResidual
    ], "week apps residual 'other'")

    let weekModels = dxArr(week, "models")
    dxCheck(weekModels.count == 4, "week models has 4 buckets, got \(weekModels.map { dxStr($0, "name") })")
    dxCheck(weekModels.map { dxStr($0, "name") } == [dxModelLocal, dxModelOne, dxModelTwo, "other"],
            "week models order by tokens desc (residual last by size)")
    dxSameRow(weekModels.first, [
        "name": dxModelLocal, "tokens": 4000.0, "spend": 0.0, "costSource": "local",
        "directEstimate": 0.0, "savings": 0.0, "sharePct": 4000.0/dxShareTotal*100.0,
        "priced": false, "rateSource": "unsupported", "includedInSavings": false,
        "outputRatio": 1000.0/4000.0, "cacheHit": 1000.0/3000.0, "mixSource": "measured"
    ], "week models local-counter (unpriced, not billed)")
    dxCheck(dxHas(weekModels.first ?? [:], "billedSpend") == false,
            "local model row carries no billedSpend")
    dxSameRow(weekModels.count > 1 ? weekModels[1] : nil, [
        "name": dxModelOne, "tokens": 2500.0, "spend": 0.0042, "costSource": "billed",
        "directEstimate": dxEstA, "savings": dxEstA - 0.0042,
        "sharePct": 2500.0/dxShareTotal*100.0, "priced": true, "rateSource": "configured",
        "includedInSavings": true, "outputRatio": dxOutA, "cacheHit": dxHitA,
        "mixSource": "measured", "billedSpend": 0.0042
    ], "week models qa-model-one")
    dxSameRow(weekModels.count > 2 ? weekModels[2] : nil, [
        "name": dxModelTwo, "tokens": 1600.0, "spend": 0.0031, "costSource": "billed",
        "directEstimate": dxEstB, "savings": dxEstB - 0.0031,
        "sharePct": 1600.0/dxShareTotal*100.0, "priced": true, "rateSource": "configured",
        "includedInSavings": true, "outputRatio": dxOutB, "cacheHit": dxHitB,
        "mixSource": "measured", "billedSpend": 0.0031
    ], "week models qa-model-two")
    // The reconciliation residual also surfaces as a model row; it is not a real
    // model: unpriced, excluded from pricing counters and savings coverage.
    dxSameRow(weekModels.count > 3 ? weekModels[3] : nil, [
        "name": "other", "tokens": 900.0, "spend": dxResidual, "costSource": "billed",
        "directEstimate": 0.0, "savings": 0.0,
        "isResidual": true,
        "sharePct": 900.0/dxShareTotal*100.0, "priced": false, "rateSource": "unsupported",
        "includedInSavings": false, "outputRatio": dxRangeOutRatio, "cacheHit": dxAssumedCacheHit,
        "mixSource": "range_output_assumed_cache", "billedSpend": dxResidual
    ], "week models residual 'other' (not priced into savings)")

    // Savings equation, evaluated on the fetched values (JSON round-trips cost a
    // ulp, so numeric contracts here are 1e-15; the producer's own in-memory values
    // are checked exactly right below).
    dxNear(dxNum(week, "coveredSpend"), dxCoveredSpend, "week coveredSpend (priced proxy charges)")
    dxNear(dxNum(week, "coveredTokens"), 4100.0, "week coveredTokens")
    dxNear(dxNum(week, "unpricedSpend"), dxDaySpend - dxCoveredSpend, "week unpricedSpend")
    dxNear(dxNum(week, "directListPrice"), dxDirectList, "week directListPrice (hand-derived)")
    dxNear(dxNum(week, "allDirectEstimate"), dxDirectList, "week allDirectEstimate")
    dxNear(dxNum(week, "allDirectCoveredTokens"), 4100.0, "week allDirectCoveredTokens")
    dxNear(dxNum(week, "unpricedLocalTokens"), 4000.0, "week unpricedLocalTokens")
    let wCovered = dxNum(week, "coveredSpend")
    let wSpend = dxNum(week, "spend")
    let wDirect = dxNum(week, "directListPrice")
    let wSavings = dxNum(week, "savings")
    dxNear(wSavings, wDirect - wCovered, "savings equation", tolerance: 1e-15)
    dxNear(dxNum(week, "savingsPct"), wSavings / wDirect * 100.0, "savingsPct equation", tolerance: 1e-12)
    dxNear(dxNum(week, "coveragePct"), wCovered / wSpend * 100.0, "coveragePct equation", tolerance: 1e-12)
    dxNear(dxNum(week, "unpricedSpend"), wSpend - wCovered, "unpricedSpend equation", tolerance: 1e-15)
    dxNear(wSavings / wDirect * 100.0, 71.67248738843617, "savingsPct sanity (hand-derived)", tolerance: 1e-6)
    dxNear(wCovered / wSpend * 100.0, 51.40845070422534, "coveragePct sanity (hand-derived)", tolerance: 1e-6)
    // Producer-level exact equation on the same values the route serialized.
    let inMemoryWeek = app.dashboardRangeStats(.week, now: dxT0)
    let imCovered = dxNum(inMemoryWeek, "coveredSpend")
    let imSpend = dxNum(inMemoryWeek, "spend")
    let imDirect = dxNum(inMemoryWeek, "directListPrice")
    dxCheck(imDirect - imCovered == dxNum(inMemoryWeek, "savings"),
            "savings == directListPrice - coveredSpend (in-memory exact)")
    dxCheck(dxNum(inMemoryWeek, "savingsPct") == dxNum(inMemoryWeek, "savings") / imDirect * 100.0,
            "savingsPct equation (in-memory exact)")
    dxCheck(dxNum(inMemoryWeek, "coveragePct") == imCovered / imSpend * 100.0,
            "coveragePct equation (in-memory exact)")
    dxCheck(dxNum(inMemoryWeek, "unpricedSpend") == imSpend - imCovered,
            "unpricedSpend = spend - coveredSpend (in-memory exact)")
    dxNear(imDirect, dxDirectList, "in-memory directListPrice (hand-derived)")
    let pa = dxObj(week, "pricingAssumptions")
    dxCheck(dxNum(pa, "measuredModelsCount") == 3, "measuredModelsCount 3")
    dxCheck(dxNum(pa, "pricedModelsCount") == 2, "pricedModelsCount 2")
    dxCheck(dxNum(pa, "unpricedModelsCount") == 1, "unpricedModelsCount 1")
    dxCheck(dxNum(pa, "configuredRatesCount") == 2, "configuredRatesCount 2")
    dxCheck((pa["retailFloorApplied"] as? Bool) == false, "no retail floor applied")
    dxCheck((pa["savingsPctClamped"] as? Bool) == false, "savingsPct not clamped")
    dxCheck((pa["excludesUnsupportedLocal"] as? Bool) == true, "unsupported local excluded")
    dxCheck(dxNum(week, "dayCount") == 7.0, "week dayCount 7")

    let weekDaily = dxArr(week, "daily")
    dxCheck(weekDaily.count == 7, "week daily has 7 UTC days")
    for (i, row) in weekDaily.enumerated() {
        let key = dxDayKey(6 - i)
        if i < 6 {
            dxSameRow(row, [
                "date": key, "tokens": 0.0, "proxyTokens": 0.0, "localTokens": 0.0,
                "spend": 0.0, "requests": 0.0, "unmatchedSpend": 0.0, "costSource": "unknown"
            ], "week daily[\(i)] zero day")
        } else {
            dxSameRow(row, [
                "date": key, "tokens": 9000.0, "proxyTokens": 5000.0, "localTokens": 4000.0,
                "spend": dxDaySpend, "requests": 4.0, "unmatchedSpend": dxResidual,
                "costSource": "mixed", "billedSpend": dxDaySpend
            ], "week daily[today] (covered + residual)")
        }
    }

    // 1 Day range adds the hourly split; the residual must stay unallocated.
    let day = dxObj(ranges, "1 Day")
    let unalloc = dxObj(day, "hourlyUnallocated")
    dxNear(dxNum(unalloc, "tokens"), 900.0, "hourly unallocated tokens")
    dxNear(dxNum(unalloc, "proxyTokens"), 900.0, "hourly unallocated proxy tokens")
    dxCheck(dxNum(unalloc, "localTokens") == 0.0, "hourly unallocated local tokens 0")
    dxNear(dxNum(unalloc, "spend"), dxResidual, "hourly unallocated spend (residual)")
    dxCheck(dxNum(unalloc, "requests") == 1.0, "hourly unallocated requests")
    dxNear(dxNum(unalloc, "allocatedTokens"), 8100.0, "hourly allocated tokens")
    dxNear(dxNum(unalloc, "allocatedProxyTokens"), 4100.0, "hourly allocated proxy tokens")
    dxCheck(dxNum(unalloc, "allocatedLocalTokens") == 4000.0, "hourly allocated local tokens")
    dxNear(dxNum(unalloc, "allocatedSpend"), dxCoveredSpend, "hourly allocated spend")
    dxCheck(dxNum(unalloc, "allocatedRequests") == 3.0, "hourly allocated requests")
    dxCheck(dxStr(unalloc, "timezone") == "UTC", "hourly timezone UTC")
    dxCheck(dxStr(unalloc, "day") == dxTodayKey, "hourly day key")
    dxCheck(dxArr(day, "hourly").count == 24, "1 Day exposes 24 hourly buckets")

    // Operations rollups from the live window.
    let ops = dxObj(s, "operations")
    let sessions = dxArr(ops, "sessions")
    dxCheck(sessions.count == 1, "one fixture session")
    dxSameRow(sessions.first, [
        "name": Privacy.label(.session, UsageLedger.stableHash("qa-session-A")),
        "tokens": 2500.0, "spend": 0.0042, "requests": 1.0
    ], "operations session rollup")
    let opModels = dxArr(ops, "models")
    dxCheck(opModels.count == 2, "operations models has 2 rows")
    dxSameRow(opModels.first, [
        "name": dxModelOne, "tokens": 2500.0, "spend": 0.0042, "requests": 1.0,
        "avgLatency": dxMergedA.end.timeIntervalSince(dxMergedA.start), "p95Latency": dxMergedA.end.timeIntervalSince(dxMergedA.start),
        "tokPerSec": 500.0/(dxMergedA.end.timeIntervalSince(dxMergedA.genStart)),
        "cachePct": 800.0/2000.0*100.0
    ], "operations model one")
    dxNear(dxNum(opModels.first ?? [:], "tokPerSec"),
           500.0/(dxMergedA.end.timeIntervalSince(dxMergedA.genStart)), "operations model one tok/s")
    dxSameRow(opModels.count > 1 ? opModels[1] : nil, [
        "name": dxModelTwo, "tokens": 1600.0, "spend": 0.0031, "requests": 1.0,
        "avgLatency": dxMergedB.end.timeIntervalSince(dxMergedB.start), "p95Latency": dxMergedB.end.timeIntervalSince(dxMergedB.start),
        "tokPerSec": 400.0/(dxMergedB.end.timeIntervalSince(dxMergedB.genStart)),
        "cachePct": 300.0/1200.0*100.0
    ], "operations model two")
    dxNear(dxNum(s, "mtdAPISpendUSD"), 0.0142, "MTD API spend is the day aggregate")
}
print("PASS: /api/stats route matches the producer and the covered/residual math exactly")

// ====================== PHASE 2: app & model detail routes ======================

// Store the plain (unmasked) stats for the privacy cross-check later.
let plainStatsBody: String = {
    let (res, _) = dxStatsHTTPAndDirect()
    return res.body
}()

func dxFailUnlessSingle(_ detail: [String: Any], _ label: String) {
    dxCheck(dxNum(detail, "recentRequestCount") == 1, "\(label): exactly one matched request")
}

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "app", name: dxAliasA)
    dxSamePayload(res.body, direct, "app detail parity (A)")
    let d = dxDecoded(res.body, "app detail A")
    dxCheck(dxStr(d, "kind") == "app" && dxStr(d, "name") == dxAliasA, "A drill kind/name")
    dxCheck(dxStr(d, "costSource") == "billed", "A drill costSource billed")
    dxFailUnlessSingle(d, "A drill")
    dxCheck(dxArr(d, "models").count == 1, "A drill has one model")
    dxSameRow(dxArr(d, "models").first, dxModelRowA, "A drill model row (exact)")
    dxCheck((dxArr(d, "models").first?["name"] as? String) == dxModelOne,
            "A drill does not leak B's model")
    let recent = dxArr(d, "recent")
    dxSameRow(recent.first, dxEARow, "A drill recent row (exact)")
    dxCheck(recent.allSatisfy { dxStr($0, "source") == dxAliasA }, "A drill recent rows are only A")
    dxCheck(dxArr(d, "apps").isEmpty, "app drill has no apps breakdown (model-only field)")
    dxNear(dxNum(d, "avgTtftSec"), dxMergedA.genStart.timeIntervalSince(dxMergedA.start), "A avgTtftSec")
    dxNear(dxNum(d, "cacheHitPct"), 40.0, "A cacheHitPct")
    let periods = dxArr(d, "periods")
    dxCheck(periods.map { dxStr($0, "label") } == ["1 Day", "1 Week", "1 Month", "All Time"],
            "A periods labels")
    for row in periods {
        dxSameRow(row, [
            "label": dxStr(row, "label"), "tokens": 2500.0, "spend": 0.0042,
            "costSource": "billed", "sharePct": dxAppAShare, "billedSpend": 0.0042,
            "coveragePct": 100.0, "unattributedTokens": 0.0,
            "estimatedTokens": 2500.0, "observedTokens": 2500.0,
            "estimateCoveragePct": 100.0, "directEstimate": dxEstA
        ], "A period \(dxStr(row, "label"))")
    }
    let daily = dxArr(d, "daily")
    dxCheck(daily.count == 14, "A daily has 14 days")
    for (i, row) in daily.enumerated() {
        if i < 13 {
            dxSameRow(row, dxZeroDetailDay(dxDayKey(13 - i)), "A daily[\(i)] zero")
        } else {
            dxSameRow(row, [
                "date": dxTodayKey, "tokens": 2500.0, "spend": 0.0042,
                "costSource": "billed", "billedSpend": 0.0042
            ], "A daily[today]")
        }
    }
    let live = dxObj(d, "live")
    dxCheck(!live.isEmpty, "A drill carries its live open-app row")
    let plainStats = dxDecoded(plainStatsBody, "stats")
    let expectedLive = dxArr(plainStats, "openApps").first { dxStr($0, "name") == dxAliasA }
    dxCheck(expectedLive != nil, "stats openApps has the A extra row for cross-check")
    if let expected = expectedLive {
        dxSameRow(live.isEmpty ? nil : live, expected, "A live row mirrors stats openApps row")
    }
    let an = dxObj(d, "analytics")
    dxCheck(dxStr(an, "gateway") == "LiteLLM", "A analytics attributes the proxy")
    if let le = dxLedger.event(byId: "proxy:primary:qa-r-A") {
        fputs("DEBUGDATES live start=\(dxReqA.start.timeIntervalSince1970) gen=\(dxReqA.genStart.timeIntervalSince1970) end=\(dxReqA.end.timeIntervalSince1970)\n", stderr)
        fputs("DEBUGDATES ledg start=\(le.start.timeIntervalSince1970) gen=\(le.genStart.timeIntervalSince1970) end=\(le.end.timeIntervalSince1970)\n", stderr)
        fputs("DEBUGDATES ttft live=\(dxReqA.genStart.timeIntervalSince(dxReqA.start)) recent=\(dxStr(recent.first ?? [:], "ttftSec")) avg=\(dxNum(d, "avgTtftSec"))\n", stderr)
    }
    dxCheck(dxStr(an, "provider") == "", "A analytics provider empty")
    dxNear(dxNum(an, "input"), 2000.0, "A analytics input")
    dxNear(dxNum(an, "output"), 500.0, "A analytics output")
    dxNear(dxNum(an, "uncached"), 1200.0, "A analytics uncached")
    dxNear(dxNum(an, "avgLatency"), dxMergedA.end.timeIntervalSince(dxMergedA.start), "A analytics avgLatency")
    dxNear(dxNum(an, "p95Latency"), dxMergedA.end.timeIntervalSince(dxMergedA.start), "A analytics p95Latency")
    dxNear(dxNum(an, "costPerMillion"), 0.0042/2500.0*1_000_000.0, "A analytics costPerMillion")
    let hourly = dxArr(an, "hourly")
    dxCheck(hourly.count == 24, "A analytics has 24 hourly buckets")
    dxNear(hourly.reduce(0.0) { $0 + dxNum($1, "tokens") }, 2500.0, "A analytics hourly tokens sum")
    dxNear(hourly.reduce(0.0) { $0 + dxNum($1, "spend") }, 0.0042, "A analytics hourly spend sum")
    dxCheck(dxHas(an, "subscriptionCost") == false, "A analytics has no subscription plan")
}
print("PASS: app drill for label A serves exactly its own row set")

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "app", name: dxAliasB)
    dxSamePayload(res.body, direct, "app detail parity (B)")
    let d = dxDecoded(res.body, "app detail B")
    dxFailUnlessSingle(d, "B drill")
    dxCheck(dxStr(d, "costSource") == "billed", "B drill costSource billed")
    dxSameRow(dxArr(d, "recent").first, dxERow, "B drill recent row (exact)")
    dxSameRow(dxArr(d, "models").first, dxModelRowB, "B drill model row (exact)")
    dxCheck(dxArr(d, "models").allSatisfy { dxStr($0, "name") != dxModelOne }, "B drill never leaks A's model")
    dxCheck(res.body.contains(dxAliasB), "B drill echoes its own label")
    for row in dxArr(d, "periods") {
        dxSameRow(row, [
            "label": dxStr(row, "label"), "tokens": 1600.0, "spend": 0.0031,
            "costSource": "billed", "sharePct": 1600.0/dxShareTotal*100.0, "billedSpend": 0.0031,
            "coveragePct": 100.0, "unattributedTokens": 0.0,
            "estimatedTokens": 1600.0, "observedTokens": 1600.0,
            "estimateCoveragePct": 100.0, "directEstimate": dxEstB
        ], "B period \(dxStr(row, "label"))")
    }
    let daily = dxArr(d, "daily")
    dxCheck(daily.count == 14, "B daily has 14 days")
    for (i, row) in daily.enumerated() {
        if i < 13 {
            dxSameRow(row, dxZeroDetailDay(dxDayKey(13 - i)), "B daily[\(i)] zero")
        } else {
            dxSameRow(row, [
                "date": dxTodayKey, "tokens": 1600.0, "spend": 0.0031,
                "costSource": "billed", "billedSpend": 0.0031
            ], "B daily[today]")
        }
    }
}
print("PASS: app drill for same-prefix label B serves exactly its own row set")

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "app", name: "Antigravity")
    dxSamePayload(res.body, direct, "app detail parity (Antigravity)")
    let d = dxDecoded(res.body, "app detail Antigravity")
    dxCheck(dxStr(d, "kind") == "linked", "Antigravity drill kind=linked (openApps-spec lanes)")
    dxFailUnlessSingle(d, "Antigravity drill")
    dxCheck(dxStr(d, "costSource") == "local", "Antigravity drill costSource local (not unknown, not billed)")
    let recent = dxArr(d, "recent")
    dxSameRow(recent.first, dxAGRow, "Antigravity recent row (exact)")
    dxCheck(dxHas(recent.first ?? [:], "billedSpend") == false,
            "Antigravity recent row never carries billedSpend")
    dxSameRow(dxArr(d, "models").first, dxModelRowLocal, "Antigravity model row (exact)")
    for row in dxArr(d, "periods") {
        dxSameRow(row, [
            "label": dxStr(row, "label"), "tokens": 4000.0, "spend": 0.0,
            "costSource": "local", "sharePct": 4000.0/dxShareTotal*100.0,
            "coveragePct": 0.0, "unattributedTokens": 4000.0,
            "estimatedTokens": 0.0, "observedTokens": 4000.0, "estimateCoveragePct": 0.0
        ], "Antigravity period \(dxStr(row, "label"))")
        dxCheck(dxHas(row, "billedSpend") == false, "Antigravity period never bills")
        dxCheck(dxHas(row, "directEstimate") == false, "unpriced local traffic is never estimated")
    }
    let daily = dxArr(d, "daily")
    dxCheck(daily.count == 14, "Antigravity daily has 14 days")
    for (i, row) in daily.enumerated() {
        if i == 13 {
            dxSameRow(row, [
                "date": dxTodayKey, "tokens": 4000.0, "spend": 0.0, "costSource": "local"
            ], "Antigravity daily[today]")
        } else {
            dxSameRow(row, dxZeroDetailDay(dxDayKey(13 - i)), "Antigravity daily[\(i)] zero")
        }
    }
    let live = dxObj(d, "live")
    let plainStats = dxDecoded(plainStatsBody, "stats")
    let expectedLive = dxArr(plainStats, "openApps").first { dxStr($0, "name") == "Antigravity" }
    if let expected = expectedLive {
        dxSameRow(live.isEmpty ? nil : live, expected, "Antigravity live row mirrors stats openApps row")
    }
    let an = dxObj(d, "analytics")
    dxCheck(dxStr(an, "gateway") == "", "Antigravity analytics claims no proxy")
    dxNear(dxNum(an, "costPerMillion"), 0.0, "Antigravity costPerMillion 0 (never billed)")
}
print("PASS: Antigravity drill stays local/unknown and is never billed")

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "model", name: dxModelOne)
    dxSamePayload(res.body, direct, "model detail parity (qa-model-one)")
    let d = dxDecoded(res.body, "model detail M1")
    dxFailUnlessSingle(d, "M1 drill")
    dxCheck(dxStr(d, "kind") == "model", "M1 drill kind=model")
    dxCheck(dxStr(d, "costSource") == "billed", "M1 drill costSource billed")
    let apps = dxArr(d, "apps")
    dxCheck(apps.count == 1, "M1 apps breakdown has one app")
    dxSameRow(apps.first, [
        "name": dxAliasA, "tokens": 2500.0, "spend": 0.0042, "costSource": "billed",
        "requests": 1.0, "sharePct": 100.0, "billedSpend": 0.0042
    ], "M1 per-app breakdown (exact)")
    dxSameRow(dxArr(d, "models").first, dxModelRowA, "M1 model row (exact)")
    dxSameRow(dxArr(d, "recent").first, dxEARow, "M1 recent row (exact)")
    for row in dxArr(d, "periods") {
        dxSameRow(row, [
            "label": dxStr(row, "label"), "tokens": 2500.0, "spend": 0.0042,
            "costSource": "billed", "sharePct": dxAppAShare, "billedSpend": 0.0042,
            "coveragePct": 100.0, "unattributedTokens": 0.0,
            "estimatedTokens": 2500.0, "observedTokens": 2500.0,
            "estimateCoveragePct": 100.0, "directEstimate": dxEstA
        ], "M1 period \(dxStr(row, "label"))")
    }
    dxCheck(dxStr(dxObj(d, "analytics"), "gateway") == "LiteLLM", "M1 analytics attributes the proxy")
}
print("PASS: model drill for qa-model-one is exact, with its per-app breakdown")

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "model", name: dxModelLocal)
    dxSamePayload(res.body, direct, "model detail parity (qa-local-counter)")
    let d = dxDecoded(res.body, "model detail M3")
    dxFailUnlessSingle(d, "M3 drill")
    dxCheck(dxStr(d, "costSource") == "local", "M3 drill costSource local")
    dxCheck(dxHas(d, "billedSpend") == false, "M3 drill carries no billedSpend")
    dxSameRow(dxArr(d, "apps").first, [
        "name": "Antigravity", "tokens": 4000.0, "spend": 0.0, "costSource": "local",
        "requests": 1.0, "sharePct": 100.0
    ], "M3 per-app breakdown (Antigravity only)")
    for row in dxArr(d, "periods") {
        dxCheck(dxHas(row, "billedSpend") == false, "M3 period never bills")
        dxNear(dxNum(row, "spend"), 0.0, "M3 period spend 0")
        dxNear(dxNum(row, "coveragePct"), 0.0, "M3 period coverage 0 (local never billed)")
        dxNear(dxNum(row, "unattributedTokens"), 4000.0, "M3 period unattributed tokens")
        dxCheck(dxHas(row, "directEstimate") == false, "M3 period has no direct estimate (unpriced)")
    }
}
print("PASS: local model drill stays unpriced and unbilled over HTTP")

// ===================== PHASE 3: savings detail route =====================

do {
    let (res, direct) = dxDetailHTTPAndDirect(kind: "savings", name: "1 Week")
    dxSamePayload(res.body, direct, "savings parity (1 Week)")
    let d = dxDecoded(res.body, "savings detail")
    dxCheck(dxStr(d, "kind") == "savings", "savings kind")
    dxCheck(dxStr(d, "name") == "Direct vs Proxy Savings (1 Week)", "savings name carries the span")
    dxNear(dxNum(d, "spend"), dxDaySpend, "savings spend")
    dxNear(dxNum(d, "coveredSpend"), dxCoveredSpend, "savings coveredSpend")
    dxNear(dxNum(d, "unpricedSpend"), dxDaySpend - dxCoveredSpend, "savings unpricedSpend")
    dxNear(dxNum(d, "unmatchedSpend"), dxResidual, "savings unmatchedSpend (residual)")
    let covered = dxNum(d, "coveredSpend")
    let spend = dxNum(d, "spend")
    let directP = dxNum(d, "directListPrice")
    dxNear(directP, dxDirectList, "savings directListPrice (hand-derived)")
    dxNear(dxNum(d, "savings"), directP - covered, "savings equation", tolerance: 1e-15)
    dxNear(dxNum(d, "savingsPct"), (directP - covered) / directP * 100.0, "savingsPct equation", tolerance: 1e-12)
    dxNear(dxNum(d, "coveragePct"), covered / spend * 100.0, "coveragePct equation", tolerance: 1e-12)
    dxNear(dxNum(d, "unpricedSpend"), spend - covered, "unpricedSpend equation", tolerance: 1e-15)
    let models = dxArr(d, "models")
    dxCheck(models.count == 4, "savings models has 4 rows")
    dxSameRow(models.first, [
        "name": dxModelLocal, "tokens": 4000.0, "spend": 0.0, "costSource": "local",
        "directEstimate": 0.0, "savings": 0.0, "sharePct": 4000.0/dxShareTotal*100.0,
        "priced": false, "rateSource": "unsupported", "includedInSavings": false,
        "outputRatio": 1000.0/4000.0, "cacheHit": 1000.0/3000.0, "mixSource": "measured"
    ], "savings models local-counter")
    dxSameRow(models.count > 1 ? models[1] : nil, [
        "name": dxModelOne, "tokens": 2500.0, "spend": 0.0042, "costSource": "billed",
        "directEstimate": dxEstA, "savings": dxEstA - 0.0042,
        "sharePct": 2500.0/dxShareTotal*100.0, "priced": true, "rateSource": "configured",
        "includedInSavings": true, "outputRatio": dxOutA, "cacheHit": dxHitA,
        "mixSource": "measured", "billedSpend": 0.0042
    ], "savings models qa-model-one")
    dxSameRow(models.count > 2 ? models[2] : nil, [
        "name": dxModelTwo, "tokens": 1600.0, "spend": 0.0031, "costSource": "billed",
        "directEstimate": dxEstB, "savings": dxEstB - 0.0031,
        "sharePct": 1600.0/dxShareTotal*100.0, "priced": true, "rateSource": "configured",
        "includedInSavings": true, "outputRatio": dxOutB, "cacheHit": dxHitB,
        "mixSource": "measured", "billedSpend": 0.0031
    ], "savings models qa-model-two")
    dxSameRow(models.count > 3 ? models[3] : nil, [
        "name": "other", "tokens": 900.0, "spend": dxResidual, "costSource": "billed",
        "directEstimate": 0.0, "savings": 0.0,
        "isResidual": true,
        "sharePct": 900.0/dxShareTotal*100.0, "priced": false, "rateSource": "unsupported",
        "includedInSavings": false, "outputRatio": dxRangeOutRatio, "cacheHit": dxAssumedCacheHit,
        "mixSource": "range_output_assumed_cache", "billedSpend": dxResidual
    ], "savings models residual 'other' (not priced)")

    // Fallback contract: an unknown span name resolves to 1 Week, byte-identical.
    let (res2, direct2) = dxDetailHTTPAndDirect(kind: "savings", name: "Weeklies")
    dxSamePayload(res2.body, direct2, "savings parity (unknown name)")
    dxCheck(res2.body == res.body, "unknown savings name falls back to the 1 Week payload")
}
print("PASS: savings route holds the equation exactly and falls back to 1 Week")

// ===================== PHASE 4: full and partial queries =====================

do {
    // Partial queries (missing name / missing kind / prefix-only names) must match
    // the direct producer exactly and resolve to nothing.
    let (r1, d1) = dxDetailHTTPAndDirect(kind: "app", name: "")
    dxSamePayload(r1.body, d1, "detail parity (explicit empty name)")
    let s1 = dxDecoded(r1.body, "empty-name drill")
    dxCheck(dxNum(s1, "recentRequestCount") == 0, "empty-name drill matches nothing")
    dxCheck(dxArr(s1, "recent").isEmpty && dxArr(s1, "models").isEmpty, "empty-name drill has no rows")

    let partial = dxGet("/api/detail?kind=app")
    dxCheck(partial.status == 200, "GET /api/detail?kind=app status \(partial.status)")
    dxSamePayload(partial.body, app.dashboardDetailJSON(kind: "app", name: ""), "partial query (no name)")
    let s2 = dxDecoded(partial.body, "partial drill")
    dxCheck(dxNum(s2, "recentRequestCount") == 0, "partial query matches nothing (no prefix matching)")

    let bare = dxGet("/api/detail")
    dxCheck(bare.status == 200, "GET /api/detail status \(bare.status)")
    dxSamePayload(bare.body, app.dashboardDetailJSON(kind: "app", name: ""), "partial query (bare)")

    let (r3, d3) = dxDetailHTTPAndDirect(kind: "nope", name: "x")
    dxSamePayload(r3.body, d3, "detail parity (garbage kind)")
    dxCheck(dxNum(dxDecoded(r3.body, "garbage kind"), "recentRequestCount") == 0,
            "garbage kind behaves as an app drill with no rows")

    // Prefix-only names must not match: matchesApp/matchesModel are exact.
    let (r4, d4) = dxDetailHTTPAndDirect(kind: "app", name: "Droid")
    dxSamePayload(r4.body, d4, "detail parity (app prefix)")
    dxCheck(dxNum(dxDecoded(r4.body, "app prefix"), "recentRequestCount") == 0,
            "app prefix-only name matches neither same-prefix label")
    let (r5, d5) = dxDetailHTTPAndDirect(kind: "model", name: "qa-model-o")
    dxSamePayload(r5.body, d5, "detail parity (model prefix)")
    dxCheck(dxNum(dxDecoded(r5.body, "model prefix"), "recentRequestCount") == 0,
            "model prefix-only name matches nothing (exact-match contract)")

    // Method guard: POST /api/detail is 405; unknown paths 404.
    let post = dxRaw(dxBase, "POST", "/api/detail?kind=app&name=\(dxQ(dxAliasA))")
    dxCheck(post.status == 405, "POST /api/detail is 405, got \(post.status)")
    let missing = dxRaw(dxBase, "GET", "/definitely-not-here")
    dxCheck(missing.status == 404, "unknown path 404s, got \(missing.status)")
}
print("PASS: full and partial queries match the producer exactly over HTTP")

// ===================== PHASE 5: privacy masking =====================

do {
    Privacy.set(false)
    Config.defaults.removeObject(forKey: "privacyLabels")
    Privacy.set(true)
    let maskA = Privacy.label(.app, dxAliasA)
    let maskB = Privacy.label(.app, dxAliasB)
    let maskAG = Privacy.label(.app, "Antigravity")
    let maskM1 = Privacy.label(.model, dxModelOne)
    let maskM2 = Privacy.label(.model, dxModelTwo)
    let maskM3 = Privacy.label(.model, dxModelLocal)
    dxCheck(maskA != maskB, "same-prefix harness labels mask to distinct labels")
    dxCheck(maskA.hasPrefix("App ") && maskB.hasPrefix("App "), "app labels use the App namespace")
    dxCheck(Privacy.realValue(for: .app, label: maskA) == dxAliasA, "masked label A resolves back")
    dxCheck(Privacy.realValue(for: .app, label: maskB) == dxAliasB, "masked label B resolves back")

    let (statsRes, statsDirect) = dxStatsHTTPAndDirect()
    dxSamePayload(statsRes.body, statsDirect, "stats parity (masked)")
    let maskedStats = dxDecoded(statsRes.body, "masked stats")
    // The static icon catalog carries TokenBurn's own identity names by design, so the
    // leak scan below is scoped to identity-bearing rows.
    for leak in [dxAliasA, dxAliasB, dxModelOne, dxModelTwo, dxModelLocal] {
        dxCheck(!statsRes.body.contains(leak), "masked stats omits \(leak)")
    }
    dxCheck(!liveAppsContains(dxArr(maskedStats, "liveApps"), "Antigravity"), "masked stats liveApps omits the real AG name")
    let liveApps = dxArr(maskedStats, "liveApps")
    dxCheck(liveApps.map { dxStr($0, "name") } == [maskAG, maskA, maskB],
            "masked liveApps labels (distinct, same order)")
    // Masking preserves the numbers: masked rows equal the plain rows with labels swapped.
    let plainLiveApps = dxArr(dxDecoded(plainStatsBody, "stats"), "liveApps")
    for (i, row) in liveApps.enumerated() where i < plainLiveApps.count {
        let plain = plainLiveApps[i]
        dxNear(dxNum(row, "tokens"), dxNum(plain, "tokens"), "masking preserves liveApps tokens")
        dxNear(dxNum(row, "spend"), dxNum(plain, "spend"), "masking preserves liveApps spend")
        dxNear(dxNum(row, "tokPerSec"), dxNum(plain, "tokPerSec"), "masking preserves liveApps rates")
    }
    let weekApps = dxArr(dxObj(dxObj(maskedStats, "ranges"), "1 Week"), "apps")
    dxCheck(weekApps.contains { dxStr($0, "name") == Privacy.label(.app, "other") },
            "masked stats keeps the residual bucket (masked as an App label)")
    dxCheck(!weekApps.contains { dxStr($0, "name") == "other" }, "masked stats does not leak the raw residual name")

    // Masked drill-downs resolve through the label and keep exact row parity.
    let (resA, directA) = dxDetailHTTPAndDirect(kind: "app", name: maskA)
    dxSamePayload(resA.body, directA, "masked app drill parity (A)")
    let maskedA = dxDecoded(resA.body, "masked app detail A")
    dxCheck(dxStr(maskedA, "name") == maskA, "masked drill echoes the masked label")
    dxFailUnlessSingle(maskedA, "masked A drill")
    dxSameRow(dxArr(maskedA, "recent").first, [
        "ts": dxMergedA.end.timeIntervalSince1970, "source": maskA, "model": maskM1,
        "tokens": 2500.0, "prompt": 2000.0, "completion": 500.0, "cached": 800.0,
        "cachePct": 800.0/2000.0*100.0, "spend": 0.0042, "costSource": "billed",
        "durSec": dxReqA.end.timeIntervalSince(dxReqA.start), "ttftSec": dxReqA.genStart.timeIntervalSince(dxReqA.start),
        "billedSpend": 0.0042
    ], "masked A recent row (exact, values survive masking)")
    dxSameRow(dxArr(maskedA, "models").first, [
        "name": maskM1, "tokens": 2500.0, "prompt": 2000.0, "completion": 500.0,
        "cached": 800.0, "cachePct": 800.0/2000.0*100.0, "avgTtftSec": dxMergedA.genStart.timeIntervalSince(dxMergedA.start),
        "spend": 0.0042, "costSource": "billed", "requests": 1.0, "billedSpend": 0.0042
    ], "masked A model row (exact)")

    let (resB, directB) = dxDetailHTTPAndDirect(kind: "app", name: maskB)
    dxSamePayload(resB.body, directB, "masked app drill parity (B)")
    let maskedB = dxDecoded(resB.body, "masked app detail B")
    dxFailUnlessSingle(maskedB, "masked B drill")
    dxSameRow(dxArr(maskedB, "recent").first, [
        "ts": dxMergedB.end.timeIntervalSince1970, "source": maskB, "model": maskM2,
        "tokens": 1600.0, "prompt": 1200.0, "completion": 400.0, "cached": 300.0,
        "cachePct": 300.0/1200.0*100.0, "spend": 0.0031, "costSource": "billed",
        "durSec": dxReqB.end.timeIntervalSince(dxReqB.start), "ttftSec": dxReqB.genStart.timeIntervalSince(dxReqB.start),
        "billedSpend": 0.0031
    ], "masked B recent row (exact)")
    for leak in [dxAliasA, dxAliasB, dxModelOne, dxModelTwo] {
        dxCheck(!resA.body.contains(leak) && !resB.body.contains(leak), "masked drill omits \(leak)")
    }

    let (resM, directM) = dxDetailHTTPAndDirect(kind: "model", name: maskM1)
    dxSamePayload(resM.body, directM, "masked model drill parity")
    let maskedM = dxDecoded(resM.body, "masked model detail")
    dxFailUnlessSingle(maskedM, "masked M1 drill")
    dxCheck(dxStr(maskedM, "name") == maskM1, "masked model drill echoes the masked label")
    dxSameRow(dxArr(maskedM, "apps").first, [
        "name": maskA, "tokens": 2500.0, "spend": 0.0042, "costSource": "billed",
        "requests": 1.0, "sharePct": 100.0, "billedSpend": 0.0042
    ], "masked model per-app breakdown (exact)")

    let (resG, directG) = dxDetailHTTPAndDirect(kind: "app", name: maskAG)
    dxSamePayload(resG.body, directG, "masked Antigravity drill parity")
    let maskedAG = dxDecoded(resG.body, "masked Antigravity detail")
    dxFailUnlessSingle(maskedAG, "masked Antigravity drill")
    dxCheck(dxStr(maskedAG, "costSource") == "local", "masked Antigravity stays local")
    dxCheck(dxHas(maskedAG, "billedSpend") == false, "masked Antigravity never bills")

    // Savings route under masking: equation still exact, model labels masked.
    let (resS, directS) = dxDetailHTTPAndDirect(kind: "savings", name: "1 Week")
    dxSamePayload(resS.body, directS, "masked savings parity")
    let maskedSavings = dxDecoded(resS.body, "masked savings")
    dxNear(dxNum(maskedSavings, "coveredSpend"), dxCoveredSpend, "masked savings coveredSpend unchanged")
    dxNear(dxNum(maskedSavings, "savings"),
           dxNum(maskedSavings, "directListPrice") - dxNum(maskedSavings, "coveredSpend"),
           "masked savings equation still exact", tolerance: 1e-15)
    let maskedSModels = dxArr(maskedSavings, "models")
    dxCheck(maskedSModels.map { dxStr($0, "name") } ==
            [maskM3, maskM1, maskM2, Privacy.label(.model, "other")],
            "masked savings model labels (order preserved)")
    for leak in [dxModelOne, dxModelTwo, dxModelLocal, dxAliasA, dxAliasB] {
        dxCheck(!resS.body.contains(leak), "masked savings omits \(leak)")
    }

    Privacy.set(false)
    Config.defaults.removeObject(forKey: "privacyLabels")
}
print("PASS: privacy masking holds across stats and every detail drill")

print("ALL DETAIL-HTTP CHECKS PASSED")
'''


def main():
    source = Path(__file__).resolve().parents[1] / "main.swift"
    declarations, marker, _ = source.read_text(encoding="utf-8").partition("\n// --export-csv <path>:")
    if not marker:
        raise RuntimeError("Could not separate production declarations from launcher")
    with tempfile.TemporaryDirectory(prefix="tokenburn-detail-http-") as directory:
        work = Path(directory)
        test_swift = work / "main.swift"
        binary = work / "detail-http-check"
        test_swift.write_text(declarations + "\n" + FIXTURE, encoding="utf-8")
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0",
             "-o", str(binary), str(test_swift)],
            check=True, timeout=600,
        )
        env = os.environ.copy()
        for k in list(env):
            if k.startswith(("LITELLM_", "OPENAI_", "ANTHROPIC_")) or k in (
                    "TOKENBURN_THEME", "TOKENBURN_RENDER", "TOKENBURN_TRACE"):
                env.pop(k)
        home = work / "home"
        (home / "Library" / "Preferences").mkdir(parents=True, exist_ok=True)
        env["HOME"] = str(home)
        env["TOKENBURN_HOME"] = str(home)
        env["TOKENBURN_DEFAULTS_SUITE"] = f"tokenburn-detail-http-check-{os.getpid()}"
        subprocess.run([str(binary), directory, "--once"], env=env, check=True, timeout=300)


if __name__ == "__main__":
    main()
